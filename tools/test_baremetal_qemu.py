#!/usr/bin/env python3
"""
End-to-End Bare-Metal x86-64 Verification in QEMU (No Guest OS):
  - M2: UEFI/GRUB2 Multiboot2 boot, 4GiB W^X paging, IDT, RAM map, ACPI MADT, PCI.
  - M3: Verified SPARK KV storage engine interactive commands over COM1 Serial UART.
  - M4: Native VirtIO-Net DMA + ARP + IPv4 + TCP + RESP2 on port 6379 (+ real redis-cli!).
  - M5: Real 4-core SMP execution via Local APIC INIT-SIPI-SIPI & hardware LAPIC IDs.
  - M6: Sharded multicore request routing across BSP & Application Processor workers.
  - M7/M8: Live multi-tenant authentication, namespace isolation & resource limits.
  - M9/M10: Hardware W^X page tables + unmapped guard pages + IB700 watchdog +
            Ed25519-signed remote management on :6380 (tamper + anti-replay tested) +
            X25519+Ed25519+HKDF-SHA256+ChaCha20-Poly1305 AEAD encrypted RESP2 on :6381!
"""
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time


def encode_resp2(args: list[str]) -> bytes:
    parts = [f"*{len(args)}\r\n".encode("ascii")]
    for a in args:
        b = a.encode("utf-8")
        parts.append(f"${len(b)}\r\n".encode("ascii") + b + b"\r\n")
    return b"".join(parts)


def recv_resp2(sock: socket.socket, buf: bytearray) -> bytes:
    while True:
        idx = buf.find(b"\r\n")
        if idx != -1:
            p = buf[0:1]
            if p in (b"+", b"-", b":"):
                out = bytes(buf[: idx + 2])
                del buf[: idx + 2]
                return out
            elif p == b"$":
                ln = int(buf[1:idx].decode("ascii"))
                if ln == -1:
                    out = bytes(buf[: idx + 2])
                    del buf[: idx + 2]
                    return out
                need = idx + 2 + ln + 2
                if len(buf) >= need:
                    out = bytes(buf[:need])
                    del buf[:need]
                    return out
        chunk = sock.recv(4096)
        if not chunk:
            raise RuntimeError("Unexpected EOF on bare-metal TCP socket")
        buf.extend(chunk)


def strip_ansi(text: str) -> str:
    return re.sub(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b[()][A-Z0-9]", "", text)


def main() -> int:
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    iso_path = os.path.join(repo_root, "boot", "build", "nakedkv.iso")
    secure_cli = os.path.join(repo_root, "tests", "bin", "nakedkv_secure_cli")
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

    if not os.path.exists(iso_path):
        print(f"ERROR: Missing {iso_path}; run tools/build_baremetal.sh first.", file=sys.stderr)
        return 1
    if not os.path.exists(secure_cli):
        print(f"ERROR: Missing {secure_cli}; build tests/nakedkv_host_tests.gpr first.", file=sys.stderr)
        return 1

    host_resp_port = 16379
    host_mgmt_port = 16380
    host_aead_port = 16381
    qemu_cmd = [
        "qemu-system-x86_64",
        "-machine", "pc",
        "-cpu", "qemu64,+rdrand",
        "-smp", "4",
        "-m", "256M",
        *ovmf_qemu_args(),
        "-cdrom", iso_path,
        "-boot", "d",
        "-netdev",
        (
            f"user,id=n0,"
            f"hostfwd=tcp:127.0.0.1:{host_resp_port}-10.0.2.15:6379,"
            f"hostfwd=tcp:127.0.0.1:{host_mgmt_port}-10.0.2.15:6380,"
            f"hostfwd=tcp:127.0.0.1:{host_aead_port}-10.0.2.15:6381"
        ),
        "-device", "virtio-net-pci,netdev=n0,disable-modern=on",
        "-device", "ib700",
        "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
        "-display", "none",
        "-serial", "stdio",
        "-monitor", "none",
        "-no-reboot",
    ]

    print(
        f"[TEST] Launching 4-core W^X bare-metal QEMU appliance "
        f"(:{host_resp_port}->6379, :{host_mgmt_port}->6380, :{host_aead_port}->6381)..."
    )
    proc = subprocess.Popen(
        qemu_cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )

    serial_buf = bytearray()
    buf_lock = threading.Lock()

    def reader_thread() -> None:
        assert proc.stdout is not None
        while True:
            b = proc.stdout.read(1)
            if not b:
                break
            with buf_lock:
                serial_buf.extend(b)

    t = threading.Thread(target=reader_thread, daemon=True)
    t.start()

    def get_serial_text() -> str:
        with buf_lock:
            raw = bytes(serial_buf)
        return strip_ansi(raw.decode("latin1", errors="replace"))

    def wait_for_serial(marker: str, timeout_s: float = 35.0) -> str:
        deadline = time.time() + timeout_s
        while time.time() < deadline:
            txt = get_serial_text()
            if marker in txt:
                return txt
            if proc.poll() is not None:
                raise RuntimeError(f"QEMU exited prematurely ({proc.returncode}). Log:\n{txt}")
            time.sleep(0.05)
        raise TimeoutError(f"Timed out waiting for '{marker}'. Current serial log:\n{get_serial_text()}")

    try:
        # 1. Verify M2, M4, M5, M10 W^X & Watchdog Hardware Security Boot Banner
        boot_txt = wait_for_serial("[READY] NakedKV Bare-Metal Appliance Ready", timeout_s=35.0)
        idx = boot_txt.find("================================================================")
        clean_boot = boot_txt[idx:] if idx != -1 else boot_txt
        print("\n--- BARE-METAL SERIAL BOOT TRANSCRIPT ---")
        print(clean_boot.strip())
        print("-----------------------------------------\n")

        assert "Detected Logical CPUs  : 4" in clean_boot, "Expected 4 CPUs in ACPI MADT"
        assert "Online Active CPUs     : 4" in clean_boot, "Expected all 4 x86-64 cores online"
        assert "W^X Enforced" in clean_boot, "Expected hardware W^X NXE+WP page protection"
        assert "IB700 Armed" in clean_boot, "Expected IB700 hardware watchdog armed"
        assert "Simultaneous Multicore Execution Verified: PASS" in clean_boot, "Expected SMP verification PASS"
        assert "VirtIO-Net DMA Online" in clean_boot, "Expected VirtIO-Net DMA driver online"

        # 2. Verify M3: Bare-Metal Storage over COM1 Serial UART
        assert proc.stdin is not None
        proc.stdin.write(
            b"AUTH 1 t1_rw\r\n"
            b"SET serial:boot_key BareMetalNoOS\r\n"
            b"GET serial:boot_key\r\n"
        )
        proc.stdin.flush()
        wait_for_serial("$13\r\nBareMetalNoOS\r\n", timeout_s=10.0)
        print("[PASS] M3: Verified SPARK Engine executed AUTH/SET/GET over bare-metal COM1 serial.")

        # 3. Verify M4, M6, M7: Native VirtIO-Net + TCP/IP + RESP2 + Multicore Shards + Multi-Tenancy
        sock_a = socket.create_connection(("127.0.0.1", host_resp_port), timeout=5.0)
        buf_a = bytearray()
        buf_b = bytearray()

        with sock_a:
            def cmd_a(*args: str) -> bytes:
                sock_a.sendall(encode_resp2(list(args)))
                return recv_resp2(sock_a, buf_a)

            # Warm ARP cache in QEMU user-net gateway (10.0.2.2 -> 10.0.2.15)
            assert cmd_a("PING") == b"+PONG\r\n"
            assert cmd_a("SET", "unauth", "x").startswith(b"-NOAUTH")

            sock_b = socket.create_connection(("127.0.0.1", host_resp_port), timeout=5.0)
            with sock_b:
                def cmd_b(*args: str) -> bytes:
                    sock_b.sendall(encode_resp2(list(args)))
                    return recv_resp2(sock_b, buf_b)

                assert cmd_a("AUTH", "1", "t1_rw") == b"+OK\r\n"
                assert cmd_b("AUTH", "2", "t2_rw") == b"+OK\r\n"

                assert cmd_a("GET", "serial:boot_key") == b"$13\r\nBareMetalNoOS\r\n"
                assert cmd_b("GET", "serial:boot_key") == b"$-1\r\n"

                assert cmd_a("SET", "user:123", "Alice") == b"+OK\r\n"
                assert cmd_b("SET", "user:123", "Bob") == b"+OK\r\n"
                assert cmd_a("GET", "user:123") == b"$5\r\nAlice\r\n"
                assert cmd_b("GET", "user:123") == b"$3\r\nBob\r\n"

                for i in range(16):
                    k = f"shard_test_key_{i}"
                    v = f"val_{i}"
                    assert cmd_a("SET", k, v) == b"+OK\r\n"
                    assert cmd_a("GET", k) == f"${len(v)}\r\n{v}\r\n".encode("ascii")

                ap_ops_reply = cmd_a("CORESTATS")
                ap_ops = int(ap_ops_reply[1:-2].decode("ascii"))
                assert ap_ops > 0, f"Expected AP worker cores (1..3) to execute routed shard ops, got {ap_ops}"
                print(
                    f"[PASS] M4/M6/M7: Native VirtIO-Net TCP:6379 + Multi-Tenant Isolation + "
                    f"Multicore AP Shard Routing verified ({ap_ops} ops executed on AP Cores 1..3)."
                )

        # 4. Verify M9 & M10: Ed25519-Signed Management Plane over Bare-Metal TCP:6380
        def run_mgmt(nonce: int, *args: str, tamper: bool = False) -> str:
            cli_cmd = [secure_cli, "mgmt"]
            if tamper:
                cli_cmd.append("--tamper")
            cli_cmd.extend(["127.0.0.1", str(host_mgmt_port), str(nonce), *args])
            return subprocess.check_output(cli_cmd, timeout=5.0, text=True).strip()

        assert run_mgmt(1, "PING") == "+MGMT_PONG"
        # Remotely provision Tenant 3 over Ed25519-signed management port :6380!
        assert run_mgmt(2, "PROVISION", "3", "32", "t3_ro", "t3_rw", "t3_adm") == "+OK"
        # Anti-replay check: replaying Nonce=2 MUST be rejected!
        replay_out = run_mgmt(2, "PING")
        assert replay_out.startswith("-NOAUTH"), f"Expected anti-replay rejection, got {replay_out!r}"
        # Tamper check: 1-bit flipped Ed25519 signature on Nonce=3 MUST be rejected!
        tamper_out = run_mgmt(3, "PING", tamper=True)
        assert tamper_out.startswith("-NOAUTH"), f"Expected Ed25519 tamper rejection, got {tamper_out!r}"
        print("[PASS] M9/M10: Ed25519-signed remote management (:6380), anti-replay & tamper rejection verified.")

        # 5. Verify M10: X25519 + Ed25519 + HKDF-SHA256 + ChaCha20-Poly1305 AEAD over Bare-Metal TCP:6381
        aead_out = subprocess.check_output(
            [
                secure_cli,
                "aead",
                "127.0.0.1",
                str(host_aead_port),
                "AUTH|3|t3_rw",
                "SET|tls:secret|EncryptedOnBareMetal",
                "GET|tls:secret",
            ],
            timeout=8.0,
            text=True,
        ).strip().splitlines()
        assert aead_out == [
            "+OK",
            "+OK",
            "$20\\nEncryptedOnBareMetal",
        ], f"Unexpected AEAD responses: {aead_out!r}"
        print("[PASS] M10: Authenticated X25519+Ed25519+ChaCha20-Poly1305 AEAD (:6381) verified for Tenant 3.")

        # 6. Verify off-the-shelf redis-cli interoperability against bare-metal NakedKV
        if shutil.which("redis-cli"):
            rcli_out = subprocess.check_output(
                ["redis-cli", "-h", "127.0.0.1", "-p", str(host_resp_port), "PING"],
                timeout=5.0,
            ).decode("utf-8").strip()
            assert rcli_out == "PONG", f"Unexpected redis-cli output: {rcli_out!r}"
            print("[PASS] Off-the-shelf `redis-cli` connected via TCP to bare-metal NakedKV -> PONG.")

        # 7. Request per-core hardware LAPIC telemetry over serial & clean poweroff
        proc.stdin.write(b"CORESTATS\r\nPOWEROFF\r\n")
        proc.stdin.flush()
        final_txt = wait_for_serial("+OK Shutting down NakedKV bare-metal appliance", timeout_s=10.0)
        for line in final_txt.splitlines():
            if line.startswith("+CORESTATS"):
                print(f"[TELEMETRY] {line}")

        proc.wait(timeout=5.0)
        print("[PASS] Bare-metal appliance shut down cleanly.")
        return 0

    except Exception:
        print("\n--- SERIAL TAIL ON ERROR ---", file=sys.stderr)
        print(get_serial_text()[-1500:], file=sys.stderr)
        raise
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()


if __name__ == "__main__":
    sys.exit(main())
