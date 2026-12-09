#!/usr/bin/env python3
"""
Differential RESP2 Behavioral Test: NakedKV (SPARK Host Engine) vs. Redis (E0 vs E2).
Executes an identical stream of RESP2 multibulk commands against a real ephemeral
redis-server (with persistence disabled per Section 28) and NakedKV's host binary,
asserting exact byte-for-byte RESP2 protocol equivalence on all supported commands.
"""
import os
import socket
import subprocess
import sys
import time


def encode_resp2(args: list[bytes]) -> bytes:
    out = [f"*{len(args)}\r\n".encode("ascii")]
    for a in args:
        out.append(f"${len(a)}\r\n".encode("ascii") + a + b"\r\n")
    return b"".join(out)


def read_one_resp(sock: socket.socket, buf: bytearray) -> bytes:
    while True:
        idx = buf.find(b"\r\n")
        if idx != -1:
            prefix = buf[0:1]
            if prefix in (b"+", b"-", b":"):
                frame = bytes(buf[: idx + 2])
                del buf[: idx + 2]
                return frame
            elif prefix == b"$":
                length = int(buf[1:idx].decode("ascii"))
                if length == -1:
                    frame = bytes(buf[: idx + 2])
                    del buf[: idx + 2]
                    return frame
                total = idx + 2 + length + 2
                if len(buf) >= total:
                    frame = bytes(buf[:total])
                    del buf[:total]
                    return frame
        chunk = sock.recv(4096)
        if not chunk:
            raise RuntimeError("Unexpected EOF from Redis")
        buf.extend(chunk)


def parse_all_resp_bytes(raw: bytes) -> list[bytes]:
    frames = []
    pos = 0
    while pos < len(raw):
        idx = raw.find(b"\r\n", pos)
        if idx == -1:
            raise RuntimeError(f"Truncated RESP output at {pos}: {raw[pos:]!r}")
        prefix = raw[pos : pos + 1]
        if prefix in (b"+", b"-", b":"):
            frames.append(raw[pos : idx + 2])
            pos = idx + 2
        elif prefix == b"$":
            length = int(raw[pos + 1 : idx].decode("ascii"))
            if length == -1:
                frames.append(raw[pos : idx + 2])
                pos = idx + 2
            else:
                end = idx + 2 + length + 2
                frames.append(raw[pos:end])
                pos = end
        else:
            raise RuntimeError(f"Unknown RESP prefix {prefix!r}")
    return frames


def main() -> int:
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    nakedkv_bin = os.path.join(repo_root, "tests", "bin", "nakedkv_resp_stdio")
    if not os.path.exists(nakedkv_bin):
        print(f"ERROR: {nakedkv_bin} not built yet", file=sys.stderr)
        return 1

    commands: list[list[bytes]] = [
        [b"PING"],
        [b"PING", b"bare-metal-hello"],
        [b"FLUSHDB"],
        [b"DBSIZE"],
        [b"SET", b"alpha", b"100"],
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
        [b"DBSIZE"],
        [b"TTL", b"alpha"],
        [b"PTTL", b"alpha"],
        [b"PERSIST", b"alpha"],
        [b"DEL", b"alpha"],
        [b"DEL", b"alpha"],
        [b"DBSIZE"],
    ]

    wire_input = b"".join(encode_resp2(cmd) for cmd in commands)

    # 1. Run against NakedKV SPARK Engine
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

    # 2. Run against real Redis Server (--save "" --appendonly no)
    port = 16389
    redis_proc = subprocess.Popen(
        [
            "redis-server",
            "--port",
            str(port),
            "--bind",
            "127.0.0.1",
            "--save",
            "",
            "--appendonly",
            "no",
            "--loglevel",
            "warning",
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

        redis_frames = []
        rx_buf = bytearray()
        with sock:
            for cmd in commands:
                sock.sendall(encode_resp2(cmd))
                redis_frames.append(read_one_resp(sock, rx_buf))
    finally:
        redis_proc.terminate()
        redis_proc.wait(timeout=5)

    # 3. Compare wire-for-wire RESP2 outputs
    for idx, (cmd, r_frame, n_frame) in enumerate(zip(commands, redis_frames, nkv_frames)):
        if r_frame != n_frame:
            print(
                f"[DIFF FAIL] Step {idx} cmd={cmd!r}:\n"
                f"  Redis  : {r_frame!r}\n"
                f"  NakedKV: {n_frame!r}",
                file=sys.stderr,
            )
            return 1

    print(
        f"[PASS] Differential test: {len(commands)}/{len(commands)} RESP2 responses "
        f"matched byte-for-byte between Redis and NakedKV SPARK engine."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
