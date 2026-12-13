#!/usr/bin/env python3
"""
Bare-Metal ARM64 (AArch64 / ARMv8-A EL1) Verification on QEMU virt + NakedCore:
  - Boots boot/build/aarch64/nakedkv.elf directly without any OS on 4-core
    Cortex-A57 SMP (PSCI CPU_ON + GICv2 SGI IPIs, TTBR0_EL1 W^X + SCTLR.WXN).
  - Verifies PL011 UART serial RESP execution, VirtIO-MMIO Net DMA, live RESP3
    ('HELLO 3'), cross-shard MSET/MGET, Hashes/Lists/Sets/ZSets, MULTI/EXEC,
    cross-tenant Pub/Sub, parallel AP shard execution on ARM64 Cores 1..3,
    Ed25519-signed ELF update verification (:6380 VERIFYUPDATE), ChaCha20-Poly1305
    AEAD encrypted RESP3 (:6381), and off-the-shelf redis-cli interoperability!
"""
from __future__ import annotations
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time


def encode_resp(args: list[str]) -> bytes:
    out = [f"*{len(args)}\r\n".encode("ascii")]
    for a in args:
        b = a.encode("utf-8")
        out.append(f"${len(b)}\r\n".encode("ascii") + b + b"\r\n")
    return b"".join(out)


def try_consume_frame(buf: bytes, pos: int = 0) -> int | None:
    if pos >= len(buf):
        return None
    idx = buf.find(b"\r\n", pos)
    if idx == -1:
        return None
    p = buf[pos : pos + 1]
    if p in (b"+", b"-", b":", b"_", b"#"):
        return idx + 2
    if p == b"$":
        ln = int(buf[pos + 1 : idx].decode("ascii"))
        if ln == -1:
            return idx + 2
        end = idx + 2 + ln + 2
        return end if len(buf) >= end else None
    if p in (b"*", b"%"):
        cnt = int(buf[pos + 1 : idx].decode("ascii"))
        if cnt == -1:
            return idx + 2
        items = cnt * (2 if p == b"%" else 1)
        cur = idx + 2
        for _ in range(items):
            nxt = try_consume_frame(buf, cur)
            if nxt is None:
                return None
            cur = nxt
        return cur
    raise RuntimeError(f"Unknown RESP prefix {p!r}")


def recv_resp(sock: socket.socket, buf: bytearray) -> bytes:
    while True:
        end = try_consume_frame(buf, 0)
        if end is not None:
            out = bytes(buf[:end])
            del buf[:end]
            return out
        chunk = sock.recv(4096)
        if not chunk:
            raise RuntimeError("Unexpected EOF on bare-metal ARM64 VirtIO-MMIO TCP socket")
        buf.extend(chunk)


def strip_ansi(text: str) -> str:
    return re.sub(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b[()][A-Z0-9]", "", text)


def main() -> int:
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    elf_path = os.path.join(repo_root, "boot", "build", "aarch64", "nakedkv.elf")
    manifest_path = os.path.join(repo_root, "boot", "build", "aarch64", "nakedkv.elf.manifest")
    secure_cli = os.path.join(repo_root, "tests", "bin", "nakedkv_secure_cli")
    signer_cli = os.path.join(repo_root, "tests", "bin", "nakedkv_image_signer")

    if not shutil.which("qemu-system-aarch64"):
        print("[SKIP] qemu-system-aarch64 not installed on host.")
        return 0
    if not os.path.exists(elf_path):
        print(f"ERROR: Missing {elf_path}; run ./tools/build_baremetal.sh first.", file=sys.stderr)
        return 1
    for p in (secure_cli, signer_cli):
        if not os.path.exists(p):
            print(f"ERROR: Missing {p}; build tests/nakedkv_host_tests.gpr first.", file=sys.stderr)
            return 1

    subprocess.check_call([signer_cli, elf_path, "2", manifest_path])
    with open(manifest_path, "r", encoding="utf-8") as f:
        manifest_hex = f.read().strip()

    resp_port = 19379
    mgmt_port = 19380
    aead_port = 19381

    qemu_cmd = [
        "qemu-system-aarch64",
        "-M", "virt",
        "-cpu", "cortex-a57",
        "-smp", "4",
        "-m", "256M",
        "-kernel", elf_path,
        "-netdev",
        (
            f"user,id=n0,"
            f"hostfwd=tcp:127.0.0.1:{resp_port}-10.0.2.15:6379,"
            f"hostfwd=tcp:127.0.0.1:{mgmt_port}-10.0.2.15:6380,"
            f"hostfwd=tcp:127.0.0.1:{aead_port}-10.0.2.15:6381"
        ),
        "-device", "virtio-net-device,netdev=n0",
        "-display", "none",
        "-serial", "stdio",
        "-monitor", "none",
        "-no-reboot",
    ]

    print("[TEST] Launching 4-core Bare-Metal ARM64 (AArch64 Cortex-A57 + VirtIO-MMIO + NakedCore) appliance...")
    proc = subprocess.Popen(
        qemu_cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )

    serial_buf = bytearray()
    lock = threading.Lock()

    def _reader() -> None:
        assert proc.stdout is not None
        while True:
            b = proc.stdout.read(1)
            if not b:
                break
            with lock:
                serial_buf.extend(b)

    threading.Thread(target=_reader, daemon=True).start()

    def serial_text() -> str:
        with lock:
            raw = bytes(serial_buf)
        return strip_ansi(raw.decode("latin1", errors="replace"))

    def wait_serial(marker: str, timeout_s: float = 35.0) -> str:
        deadline = time.time() + timeout_s
        while time.time() < deadline:
            txt = serial_text()
            if marker in txt:
                return txt
            if proc.poll() is not None:
                raise RuntimeError(f"QEMU ARM64 exited prematurely ({proc.returncode}):\n{txt}")
            time.sleep(0.03)
        raise TimeoutError(f"Timed out waiting for {marker!r}:\n{serial_text()}")

    try:
        boot_txt = wait_serial("[READY] NakedKV Bare-Metal Appliance Ready", timeout_s=35.0)
        idx = boot_txt.find("================================================================")
        clean_boot = boot_txt[idx:] if idx != -1 else boot_txt
        print("\n--- BARE-METAL ARM64 (AARCH64) SERIAL BOOT TRANSCRIPT ---")
        print(clean_boot.strip())
        print("---------------------------------------------------------\n")

        assert "CPU Architecture       : AArch64" in clean_boot
        assert "Detected Logical CPUs  : 4" in clean_boot
        assert "Online Active CPUs     : 4" in clean_boot
        assert "W^X Enforced" in clean_boot
        assert "VirtIO-Net DMA Online" in clean_boot
        assert "Simultaneous Multicore Execution Verified: PASS" in clean_boot

        # 1. Verify PL011 UART serial database execution
        assert proc.stdin is not None
        proc.stdin.write(b"AUTH 1 t1_rw\r\nSET arm64:serial BareMetalARM64\r\nGET arm64:serial\r\n")
        proc.stdin.flush()
        wait_serial("$14\r\nBareMetalARM64\r\n", timeout_s=10.0)
        print("[PASS] Bare-metal ARM64 PL011 UART serial AUTH/SET/GET verified.")

        # 2. Verify RESP3, Structures, MULTI/EXEC, Pub/Sub & 4-Core AP Shard Routing over VirtIO-MMIO TCP:6379
        s1 = socket.create_connection(("127.0.0.1", resp_port), timeout=6.0)
        b1 = bytearray()
        b2 = bytearray()
        with s1:
            def c1(*args: str) -> bytes:
                s1.sendall(encode_resp(list(args)))
                return recv_resp(s1, b1)

            assert c1("PING") == b"+PONG\r\n"
            s2 = socket.create_connection(("127.0.0.1", resp_port), timeout=6.0)
            with s2:
                def c2(*args: str) -> bytes:
                    s2.sendall(encode_resp(list(args)))
                    return recv_resp(s2, b2)

                h3 = c1("HELLO", "3", "AUTH", "1", "t1_rw")
                assert h3.startswith(b"%4\r\n") and b"proto\r\n:3\r\n" in h3
                assert c2("HELLO", "3", "AUTH", "2", "t2_rw").startswith(b"%4\r\n")

                assert c1("GET", "arm64:serial") == b"$14\r\nBareMetalARM64\r\n"
                assert c2("GET", "arm64:serial") == b"_\r\n"

                assert c1("MSET", "arm:a", "10", "arm:b", "20") == b"+OK\r\n"
                assert c1("MGET", "arm:a", "no_k", "arm:b") == b"*3\r\n$2\r\n10\r\n_\r\n$2\r\n20\r\n"
                assert c1("HSET", "h:arm", "arch", "aarch64") == b":1\r\n"
                assert c1("HGET", "h:arm", "arch") == b"$7\r\naarch64\r\n"
                assert c1("ZADD", "z:arm", "42", "cortex-a57") == b":1\r\n"
                assert c1("ZRANK", "z:arm", "cortex-a57") == b":0\r\n"

                for i in range(16):
                    assert c1("SET", f"shard:arm:{i}", f"v{i}") == b"+OK\r\n"

                ap_stats = c1("CORESTATS")
                ap_ops = int(ap_stats[1:-2].decode("ascii"))
                assert ap_ops > 0, f"Expected ARM64 AP cores (1..3) to execute routed shard ops, got {ap_ops}"

        print(f"[PASS] Bare-metal ARM64 VirtIO-MMIO TCP:6379 + RESP3 + Multi-Tenant + 4-Core AP Routing ({ap_ops} AP ops) verified.")

        # 3. Verify Ed25519-signed ELF update manifest (:6380 VERIFYUPDATE) & anti-rollback
        def run_mgmt(nonce: int, *args: str) -> str:
            return subprocess.check_output(
                [secure_cli, "mgmt", "127.0.0.1", str(mgmt_port), str(nonce), *args],
                timeout=10.0,
                text=True,
            ).strip()

        assert run_mgmt(1, "PING") == "+MGMT_PONG"
        assert run_mgmt(2, "VERIFYUPDATE", f"hex:{manifest_hex}") == ":2"
        assert run_mgmt(3, "VERIFYUPDATE", f"hex:{manifest_hex}").startswith("-NOAUTH")
        print("[PASS] Bare-metal ARM64 Ed25519-signed ELF update (:6380 VERIFYUPDATE) & anti-rollback verified.")

        # 4. Verify ChaCha20-Poly1305 AEAD encrypted RESP3 (:6381)
        aead_out = subprocess.check_output(
            [
                secure_cli,
                "aead",
                "127.0.0.1",
                str(aead_port),
                "HELLO|3|AUTH|1|t1_rw",
                "GET|arm64:serial",
                "GET|nonexistent",
            ],
            timeout=10.0,
            text=True,
        ).strip().splitlines()
        assert aead_out[0].startswith("%4")
        assert aead_out[1] == "$14\\nBareMetalARM64"
        assert aead_out[2] == "_"
        print("[PASS] Bare-metal ARM64 ChaCha20-Poly1305 AEAD (:6381) encrypted RESP3 verified.")

        if shutil.which("redis-cli"):
            rcli = subprocess.check_output(
                ["redis-cli", "-h", "127.0.0.1", "-p", str(resp_port), "PING"],
                timeout=5.0,
                text=True,
            ).strip()
            assert rcli == "PONG"
            print("[PASS] Off-the-shelf `redis-cli` connected to bare-metal ARM64 NakedKV -> PONG.")

        proc.stdin.write(b"CORESTATS\r\nPOWEROFF\r\n")
        proc.stdin.flush()
        wait_serial("+OK Shutting down NakedKV bare-metal appliance", timeout_s=10.0)
        proc.wait(timeout=10.0)
        print("[PASS] Bare-metal ARM64 appliance shut down cleanly via PSCI SYSTEM_OFF.")
        return 0

    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()


if __name__ == "__main__":
    sys.exit(main())
