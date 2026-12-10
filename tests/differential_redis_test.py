#!/usr/bin/env python3
"""
Differential RESP2 & RESP3 Behavioral Test: NakedKV (SPARK Engine) vs. Redis (E0 vs E2).
Executes 70+ identical commands covering:
  - Stage 1 & 2 KV (PING, SET, GET, DEL, EXISTS, TYPE, INCR/DECR, SETNX, GETDEL, TTL/PTTL)
  - Cross-Shard Multi-Key Atomicity (MSET, MGET)
  - Structured Data Types (Hashes, Lists, Sets, Sorted Sets + tie-broken ZRANK)
  - Transactions (MULTI, QUEUED, EXEC, DISCARD)
  - RESP3 Protocol Negotiation (HELLO 3 typed maps & '_' RESP3 Null replies)
Asserts byte-for-byte wire equivalence against an ephemeral volatile redis-server!
"""
from __future__ import annotations
import os
import socket
import subprocess
import sys
import time


def encode_resp(args: list[bytes]) -> bytes:
    out = [f"*{len(args)}\r\n".encode("ascii")]
    for a in args:
        out.append(f"${len(a)}\r\n".encode("ascii") + a + b"\r\n")
    return b"".join(out)


def try_consume_frame(buf: bytes, pos: int = 0) -> int | None:
    if pos >= len(buf):
        return None
    idx = buf.find(b"\r\n", pos)
    if idx == -1:
        return None
    prefix = buf[pos : pos + 1]
    if prefix in (b"+", b"-", b":", b"_", b"#"):
        return idx + 2
    if prefix == b"$":
        length = int(buf[pos + 1 : idx].decode("ascii"))
        if length == -1:
            return idx + 2
        end = idx + 2 + length + 2
        return end if len(buf) >= end else None
    if prefix in (b"*", b"%"):
        count = int(buf[pos + 1 : idx].decode("ascii"))
        if count == -1:
            return idx + 2
        items = count * (2 if prefix == b"%" else 1)
        cur = idx + 2
        for _ in range(items):
            nxt = try_consume_frame(buf, cur)
            if nxt is None:
                return None
            cur = nxt
        return cur
    raise RuntimeError(f"Unsupported RESP prefix {prefix!r} at {pos}")


def read_one_resp(sock: socket.socket, buf: bytearray) -> bytes:
    while True:
        end = try_consume_frame(buf, 0)
        if end is not None:
            out = bytes(buf[:end])
            del buf[:end]
            return out
        chunk = sock.recv(4096)
        if not chunk:
            raise RuntimeError("Unexpected EOF from Redis")
        buf.extend(chunk)


def parse_all_resp_bytes(raw: bytes) -> list[bytes]:
    frames: list[bytes] = []
    pos = 0
    while pos < len(raw):
        end = try_consume_frame(raw, pos)
        if end is None:
            raise RuntimeError(f"Truncated RESP output at {pos}: {raw[pos:]!r}")
        frames.append(raw[pos:end])
        pos = end
    return frames


def main() -> int:
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    nakedkv_bin = os.path.join(repo_root, "tests", "bin", "nakedkv_resp_stdio")
    if not os.path.exists(nakedkv_bin):
        print(f"ERROR: {nakedkv_bin} not built yet", file=sys.stderr)
        return 1

    commands: list[list[bytes]] = [
        # 1. Stage 1 & Stage 2 KV
        [b"PING"],
        [b"PING", b"bare-metal-hello"],
        [b"FLUSHDB"],
        [b"DBSIZE"],
        [b"SET", b"alpha", b"100"],
        [b"TYPE", b"alpha"],
        [b"TYPE", b"missing"],
        [b"GET", b"alpha"],
        [b"EXISTS", b"alpha"],
        [b"EXISTS", b"missing"],
        [b"INCR", b"alpha"],
        [b"INCRBY", b"alpha", b"24"],
        [b"DECR", b"alpha"],
        [b"DECRBY", b"alpha", b"50"],
        [b"GET", b"alpha"],
        [b"SETNX", b"alpha", b"override"],
        [b"GET", b"alpha"],
        [b"SETNX", b"beta", b"fresh\x00binary\r\nsafe"],
        [b"GET", b"beta"],
        [b"DBSIZE"],
        [b"GETDEL", b"beta"],
        [b"GET", b"beta"],
        [b"TTL", b"alpha"],
        [b"PTTL", b"alpha"],
        [b"PERSIST", b"alpha"],
        [b"DEL", b"alpha"],
        [b"DEL", b"alpha"],
        # 2. Cross-Shard Atomic MSET & MGET
        [b"MSET", b"mk1", b"val1", b"mk2", b"val2", b"mk3", b"val3"],
        [b"MGET", b"mk1", b"no_such_key", b"mk2", b"mk3"],
        [b"DBSIZE"],
        # 3. Hashes
        [b"HSET", b"user:1", b"name", b"Alice"],
        [b"HSET", b"user:1", b"name", b"Alicia"],
        [b"HSET", b"user:1", b"role", b"architect"],
        [b"TYPE", b"user:1"],
        [b"HGET", b"user:1", b"name"],
        [b"HGET", b"user:1", b"missing_field"],
        [b"HEXISTS", b"user:1", b"role"],
        [b"HEXISTS", b"user:1", b"none"],
        [b"HLEN", b"user:1"],
        [b"HDEL", b"user:1", b"role"],
        [b"HDEL", b"user:1", b"name"],
        [b"TYPE", b"user:1"],
        # 4. Lists
        [b"RPUSH", b"jobs", b"j1"],
        [b"RPUSH", b"jobs", b"j2"],
        [b"LPUSH", b"jobs", b"j0"],
        [b"TYPE", b"jobs"],
        [b"LLEN", b"jobs"],
        [b"LPOP", b"jobs"],
        [b"RPOP", b"jobs"],
        [b"LPOP", b"jobs"],
        [b"LPOP", b"jobs"],
        [b"TYPE", b"jobs"],
        # 5. Sets
        [b"SADD", b"langs", b"ada"],
        [b"SADD", b"langs", b"spark"],
        [b"SADD", b"langs", b"spark"],
        [b"TYPE", b"langs"],
        [b"SCARD", b"langs"],
        [b"SISMEMBER", b"langs", b"spark"],
        [b"SISMEMBER", b"langs", b"c++"],
        [b"SREM", b"langs", b"ada"],
        [b"SREM", b"langs", b"spark"],
        [b"TYPE", b"langs"],
        # 6. Sorted Sets (including lexicographical score-tie ZRANK)
        [b"ZADD", b"board", b"100", b"bob"],
        [b"ZADD", b"board", b"50", b"alice"],
        [b"ZADD", b"board", b"100", b"aaron"],
        [b"TYPE", b"board"],
        [b"ZCARD", b"board"],
        [b"ZSCORE", b"board", b"bob"],
        [b"ZRANK", b"board", b"alice"],
        [b"ZRANK", b"board", b"aaron"],
        [b"ZRANK", b"board", b"bob"],
        [b"ZREM", b"board", b"alice"],
        [b"ZCARD", b"board"],
        # 7. Transactions: MULTI / EXEC & MULTI / DISCARD
        [b"MULTI"],
        [b"SET", b"tx_k", b"committed"],
        [b"INCR", b"tx_n"],
        [b"GET", b"tx_k"],
        [b"EXEC"],
        [b"MULTI"],
        [b"SET", b"tx_k", b"discarded"],
        [b"DISCARD"],
        [b"GET", b"tx_k"],
        # 8. RESP3 Negotiation (HELLO 3) & RESP3 Typed Null ('_\r\n')
        [b"HELLO", b"3"],
        [b"GET", b"resp3_missing_key"],
        [b"MGET", b"tx_k", b"resp3_missing_key"],
        [b"HGET", b"no_hash", b"f"],
    ]

    wire_input = b"".join(encode_resp(cmd) for cmd in commands)

    proc_nkv = subprocess.run(
        [nakedkv_bin],
        input=wire_input,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=10,
        check=True,
    )
    nkv_frames = parse_all_resp_bytes(proc_nkv.stdout)
    assert len(nkv_frames) == len(commands), (
        f"Expected {len(commands)} replies from NakedKV, got {len(nkv_frames)}"
    )

    port = 16389
    redis_proc = subprocess.Popen(
        [
            "redis-server",
            "--port", str(port),
            "--bind", "127.0.0.1",
            "--save", "",
            "--appendonly", "no",
            "--loglevel", "warning",
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    try:
        sock = None
        for _ in range(30):
            try:
                sock = socket.create_connection(("127.0.0.1", port), timeout=1.0)
                break
            except OSError:
                time.sleep(0.05)
        if sock is None:
            raise RuntimeError("Failed to connect to ephemeral redis-server")

        redis_frames: list[bytes] = []
        rx_buf = bytearray()
        with sock:
            for cmd in commands:
                sock.sendall(encode_resp(cmd))
                redis_frames.append(read_one_resp(sock, rx_buf))
    finally:
        redis_proc.terminate()
        redis_proc.wait(timeout=5)

    for idx, (cmd, r_frame, n_frame) in enumerate(zip(commands, redis_frames, nkv_frames)):
        # HELLO 3 returns server-specific metadata map (%N\r\n...proto\r\n:3\r\n...)
        if cmd == [b"HELLO", b"3"]:
            assert r_frame.startswith(b"%") and b"proto\r\n:3\r\n" in r_frame
            assert n_frame.startswith(b"%") and b"proto\r\n:3\r\n" in n_frame
            continue
        if r_frame != n_frame:
            print(
                f"[DIFF FAIL] Step {idx} cmd={cmd!r}:\n"
                f"  Redis  : {r_frame!r}\n"
                f"  NakedKV: {n_frame!r}",
                file=sys.stderr,
            )
            return 1

    print(
        f"[PASS] Differential test: {len(commands)}/{len(commands)} RESP2 & RESP3 responses "
        f"matched byte-for-byte between Redis and NakedKV SPARK engine."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
