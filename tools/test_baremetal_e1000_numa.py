#!/usr/bin/env python3
"""
Bare-Metal x86-64 Verification on Intel Q35 + Intel e1000 Gigabit Ethernet +
2-Node ACPI SRAT Multi-NUMA Topology + Intel VT-d IOMMU (ACPI DMAR):
  - Verifies bare-metal Intel 82540EM (0x8086:0x100E) MMIO DMA descriptor rings.
  - Verifies ACPI SRAT 2-node NUMA proximity domain discovery (Cores 0..1 -> NUMA 0,
    Cores 2..3 -> NUMA 1) and ACPI DMAR Intel VT-d DRHD hardware unit discovery.
  - Verifies live RESP3 ('HELLO 3'), atomic MSET/MGET, Hashes/Lists/Sets/ZSets,
    MULTI/EXEC transactions, and cross-tenant Pub/Sub isolation over Intel e1000 TCP!
  - Verifies Ed25519-signed ELF firmware manifest ('VERIFYUPDATE') & anti-rollback
    on :6380, plus ChaCha20-Poly1305 AEAD encrypted RESP3 on :6381!
"""
from __future__ import annotations
import os
import re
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
            raise RuntimeError("Unexpected EOF on bare-metal e1000 TCP socket")
        buf.extend(chunk)


def strip_ansi(text: str) -> str:
    return re.sub(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b[()][A-Z0-9]", "", text)


def main() -> int:
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    iso_path = os.path.join(repo_root, "boot", "build", "nakedkv.iso")
    elf_path = os.path.join(repo_root, "boot", "build", "nakedkv.elf")
    manifest_path = os.path.join(repo_root, "boot", "build", "nakedkv.elf.manifest")
    secure_cli = os.path.join(repo_root, "tests", "bin", "nakedkv_secure_cli")
    signer_cli = os.path.join(repo_root, "tests", "bin", "nakedkv_image_signer")
    def ovmf_qemu_args() -> list[str]:
        env_p = os.environ.get("OVMF_PATH", "")
        if env_p.lower() == "bios":
            return []
        candidates = [
            env_p,
            "/opt/homebrew/share/qemu/edk2-x86_64-code.fd",
            "/usr/local/share/qemu/edk2-x86_64-code.fd",
            "/usr/share/ovmf/OVMF.fd",
            "/usr/share/OVMF/OVMF_CODE_4M.fd",
            "/usr/share/OVMF/OVMF_CODE.fd",
            "/usr/share/qemu/OVMF.fd",
        ]
        for p in candidates:
            if p and os.path.exists(p):
                if p.endswith("OVMF.fd") and os.path.getsize(p) <= 8 * 1024 * 1024:
                    return ["-bios", p]
                return ["-drive", f"if=pflash,format=raw,readonly=on,file={p}"]
        return []

    for p in (iso_path, elf_path, secure_cli, signer_cli):
        if not os.path.exists(p):
            print(f"ERROR: Missing {p}", file=sys.stderr)
            return 1

    # Sign nakedkv.elf at Build_Seq=2 with Ed25519 + SHA-256
    subprocess.check_call([signer_cli, elf_path, "2", manifest_path])
    with open(manifest_path, "r", encoding="utf-8") as f:
        manifest_hex = f.read().strip()

    resp_port = 18379
    mgmt_port = 18380
    aead_port = 18381

    qemu_cmd = [
        "qemu-system-x86_64",
        "-machine", "q35,kernel-irqchip=split",
        "-device", "intel-iommu",
        "-cpu", "qemu64,+rdrand",
        "-smp", "4",
        "-m", "256M",
        "-object", "memory-backend-ram,id=m0,size=128M",
        "-object", "memory-backend-ram,id=m1,size=128M",
        "-numa", "node,nodeid=0,cpus=0-1,memdev=m0",
        "-numa", "node,nodeid=1,cpus=2-3,memdev=m1",
        *ovmf_qemu_args(),
        "-cdrom", iso_path,
        "-boot", "d",
        "-netdev",
        (
            f"user,id=n0,"
            f"hostfwd=tcp:127.0.0.1:{resp_port}-10.0.2.15:6379,"
            f"hostfwd=tcp:127.0.0.1:{mgmt_port}-10.0.2.15:6380,"
            f"hostfwd=tcp:127.0.0.1:{aead_port}-10.0.2.15:6381"
        ),
        "-device", "e1000,netdev=n0",
        "-device", "ib700",
        "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
        "-display", "none",
        "-serial", "stdio",
        "-monitor", "none",
        "-no-reboot",
    ]

    print("[TEST] Launching 4-core Q35 + Intel e1000 GbE + 2-NUMA + Intel VT-d IOMMU bare-metal appliance...")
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

    def wait_serial(marker: str, timeout_s: float = 40.0) -> str:
        deadline = time.time() + timeout_s
        while time.time() < deadline:
            txt = serial_text()
            if marker in txt:
                return txt
            if proc.poll() is not None:
                raise RuntimeError(f"QEMU exited prematurely ({proc.returncode}):\n{txt}")
            time.sleep(0.05)
        raise TimeoutError(f"Timed out waiting for {marker!r}:\n{serial_text()}")

    try:
        boot_txt = wait_serial("[READY] NakedKV Bare-Metal Appliance Ready", timeout_s=45.0)
        idx = boot_txt.find("================================================================")
        clean_boot = boot_txt[idx:] if idx != -1 else boot_txt
        print("\n--- Q35 + INTEL E1000 + 2-NUMA + VT-D BOOT TRANSCRIPT ---")
        print(clean_boot.strip())
        print("---------------------------------------------------------\n")

        assert "NUMA Nodes Discovered  : 2" in clean_boot, "Expected 2 ACPI SRAT NUMA nodes"
        assert "IOMMU (Intel VT-d)     : ACPI DMAR DRHD Discovered" in clean_boot, "Expected Intel VT-d DMAR DRHD"
        assert "Intel e1000 GbE Online : MMIO=" in clean_boot, "Expected bare-metal Intel e1000 MMIO DMA online"
        assert "NUMA=0" in clean_boot and "NUMA=1" in clean_boot, "Expected per-core NUMA 0 & NUMA 1 affinity"
        assert "Simultaneous Multicore Execution Verified: PASS" in clean_boot

        # 1. Verify RESP3, MSET/MGET, Structures, MULTI/EXEC & Cross-Tenant PubSub over Intel e1000 TCP:6379
        s1 = socket.create_connection(("127.0.0.1", resp_port), timeout=6.0)
        b1 = bytearray()
        b2 = bytearray()
        with s1:
            def c1(*args: str) -> bytes:
                s1.sendall(encode_resp(list(args)))
                return recv_resp(s1, b1)

            # Warm ARP on Intel e1000 RX/TX DMA descriptor rings
            assert c1("PING") == b"+PONG\r\n"

            s2 = socket.create_connection(("127.0.0.1", resp_port), timeout=6.0)
            with s2:
                def c2(*args: str) -> bytes:
                    s2.sendall(encode_resp(list(args)))
                    return recv_resp(s2, b2)

                # Negotiate RESP3 + AUTH in a single HELLO 3 command on s1!
                h3 = c1("HELLO", "3", "AUTH", "1", "t1_rw")
                assert h3.startswith(b"%4\r\n") and b"proto\r\n:3\r\n" in h3
                assert c1("GET", "no_key") == b"_\r\n", "Expected RESP3 '_' Null over Intel e1000"

                # Atomic Cross-Shard MSET & MGET
                assert c1("MSET", "e1000:a", "11", "e1000:b", "22") == b"+OK\r\n"
                assert c1("MGET", "e1000:a", "missing", "e1000:b") == b"*3\r\n$2\r\n11\r\n_\r\n$2\r\n22\r\n"

                # Structured Data Types (Hash, List, Set, Sorted Set)
                assert c1("HSET", "h:1", "f1", "v1") == b":1\r\n"
                assert c1("HGET", "h:1", "f1") == b"$2\r\nv1\r\n"
                assert c1("LPUSH", "l:1", "x") == b":1\r\n"
                assert c1("SADD", "s:1", "m1") == b":1\r\n"
                assert c1("ZADD", "z:1", "99", "alice") == b":1\r\n"
                assert c1("ZRANK", "z:1", "alice") == b":0\r\n"

                # MULTI / EXEC Transaction
                assert c1("MULTI") == b"+OK\r\n"
                assert c1("INCR", "e1000:a") == b"+QUEUED\r\n"
                assert c1("GET", "e1000:a") == b"+QUEUED\r\n"
                assert c1("EXEC") == b"*2\r\n:12\r\n$2\r\n12\r\n"

                # Cross-Tenant Pub/Sub Non-Interference over Intel e1000
                assert c2("AUTH", "2", "t2_rw") == b"+OK\r\n"
                assert c1("SUBSCRIBE", "chan:sec").startswith(b"*3\r\n")
                assert c2("SUBSCRIBE", "chan:sec").startswith(b"*3\r\n")
                assert c1("PUBLISH", "chan:sec", "OnlyForTenant1") == b":1\r\n"
                assert c2("POLLSUB") == b"$-1\r\n"
                assert b"OnlyForTenant1" in c1("POLLSUB")

        print("[PASS] Bare-metal Intel e1000 GbE DMA: RESP3, MSET/MGET, Structures, MULTI/EXEC & Pub/Sub verified.")

        # 2. Verify Ed25519-Signed Software Update Manifest ('VERIFYUPDATE') & Anti-Rollback on :6380
        upd_ok = subprocess.check_output(
            [secure_cli, "mgmt", "127.0.0.1", str(mgmt_port), "1", "VERIFYUPDATE", f"hex:{manifest_hex}"],
            timeout=6.0,
            text=True,
        ).strip()
        assert upd_ok == ":2", f"Expected accepted update build seq :2, got {upd_ok!r}"

        upd_rollback = subprocess.check_output(
            [secure_cli, "mgmt", "127.0.0.1", str(mgmt_port), "2", "VERIFYUPDATE", f"hex:{manifest_hex}"],
            timeout=6.0,
            text=True,
        ).strip()
        assert upd_rollback.startswith("-NOAUTH"), f"Expected anti-rollback rejection, got {upd_rollback!r}"
        print("[PASS] Bare-metal Ed25519-signed ELF update manifest (:6380 VERIFYUPDATE) & anti-rollback verified.")

        # 3. Verify ChaCha20-Poly1305 AEAD Encrypted RESP3 over Intel e1000 :6381
        aead_rep = subprocess.check_output(
            [
                secure_cli,
                "aead",
                "127.0.0.1",
                str(aead_port),
                "HELLO|3|AUTH|1|t1_rw",
                "GET|e1000:a",
                "GET|missing_resp3",
            ],
            timeout=8.0,
            text=True,
        ).strip().splitlines()
        assert aead_rep[0].startswith("%4") and aead_rep[1] == "$2\\n12" and aead_rep[2] == "_", (
            f"Unexpected AEAD RESP3 over e1000: {aead_rep!r}"
        )
        print("[PASS] ChaCha20-Poly1305 AEAD encrypted RESP3 (:6381) over bare-metal Intel e1000 verified.")

        assert proc.stdin is not None
        proc.stdin.write(b"POWEROFF\r\n")
        proc.stdin.flush()
        proc.wait(timeout=6.0)
        print("[PASS] Q35 + Intel e1000 + 2-NUMA + VT-d appliance shut down cleanly.")
        return 0
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()


if __name__ == "__main__":
    sys.exit(main())
