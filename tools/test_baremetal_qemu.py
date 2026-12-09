#!/usr/bin/env python3
"""
End-to-End Bare-Metal x86-64 Verification in QEMU (No Guest OS):
  - M2: UEFI/GRUB2 Multiboot2 boot, 4GiB paging, IDT, Multiboot2 RAM map, ACPI MADT, PCI.
  - M3: Verified SPARK KV storage engine interactive commands over COM1 Serial UART.
  - M4: Native VirtIO-Net DMA + ARP + IPv4 + TCP + RESP2 on port 6379 (+ real redis-cli!).
  - M5: Real 4-core SMP execution via Local APIC INIT-SIPI-SIPI & hardware LAPIC IDs.
  - M6: Sharded multicore request routing across BSP & Application Processor workers.
  - M7: Live multi-tenant authentication & namespace isolation over bare-metal TCP.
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
    ovmf_path = "/opt/homebrew/share/qemu/edk2-x86_64-code.fd"

    if not os.path.exists(iso_path):
        print(f"ERROR: Missing {iso_path}; run tools/build_baremetal.sh first.", file=sys.stderr)
        return 1

    host_port = 16379
    qemu_cmd = [
        "qemu-system-x86_64",
        "-machine", "pc",
        "-cpu", "qemu64",
        "-smp", "4",
        "-m", "256M",
        "-drive", f"if=pflash,format=raw,readonly=on,file={ovmf_path}",
        "-cdrom", iso_path,
        "-boot", "d",
        "-netdev", f"user,id=n0,hostfwd=tcp:127.0.0.1:{host_port}-10.0.2.15:6379",
        "-device", "virtio-net-pci,netdev=n0,disable-modern=on",
        "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
        "-display", "none",
        "-serial", "stdio",
        "-monitor", "none",
        "-no-reboot",
    ]

    print(f"[TEST] Launching 4-core bare-metal QEMU appliance (TCP port {host_port} -> 10.0.2.15:6379)...")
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

    def wait_for_serial(marker: str, timeout_s: float = 30.0) -> str:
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
        # 1. Verify M2 (Boot & Discovery), M4 (VirtIO-Net init), M5 (4-core SMP)
        boot_txt = wait_for_serial("[READY] NakedKV Bare-Metal Appliance Ready", timeout_s=35.0)
        idx = boot_txt.find("================================================================")
        clean_boot = boot_txt[idx:] if idx != -1 else boot_txt
        print("\n--- BARE-METAL SERIAL BOOT TRANSCRIPT ---")
        print(clean_boot.strip())
        print("-----------------------------------------\n")

        assert "Detected Logical CPUs  : 4" in clean_boot, "Expected 4 CPUs in ACPI MADT"
        assert "Online Active CPUs     : 4" in clean_boot, "Expected all 4 x86-64 cores online"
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
        sock_a = socket.create_connection(("127.0.0.1", host_port), timeout=5.0)
        buf_a = bytearray()
        buf_b = bytearray()

        with sock_a:
            def cmd_a(*args: str) -> bytes:
                sock_a.sendall(encode_resp2(list(args)))
                return recv_resp2(sock_a, buf_a)

            # First command warms ARP cache in QEMU user-net gateway (10.0.2.2 -> 10.0.2.15)
            assert cmd_a("PING") == b"+PONG\r\n"
            assert cmd_a("SET", "unauth", "x").startswith(b"-NOAUTH")

            # Open second concurrent tenant TCP connection simultaneously alongside sock_a
            sock_b = socket.create_connection(("127.0.0.1", host_port), timeout=5.0)
            with sock_b:
                def cmd_b(*args: str) -> bytes:
                    sock_b.sendall(encode_resp2(list(args)))
                    return recv_resp2(sock_b, buf_b)

                assert cmd_a("AUTH", "1", "t1_rw") == b"+OK\r\n"
                assert cmd_b("AUTH", "2", "t2_rw") == b"+OK\r\n"

                # Tenant 1 reads key written earlier over COM1 serial; Tenant 2 must NOT see it!
                assert cmd_a("GET", "serial:boot_key") == b"$13\r\nBareMetalNoOS\r\n"
                assert cmd_b("GET", "serial:boot_key") == b"$-1\r\n"

                # Canonical Multi-Tenant Isolation Test over live Bare-Metal TCP:6379
                assert cmd_a("SET", "user:123", "Alice") == b"+OK\r\n"
                assert cmd_b("SET", "user:123", "Bob") == b"+OK\r\n"
                assert cmd_a("GET", "user:123") == b"$5\r\nAlice\r\n"
                assert cmd_b("GET", "user:123") == b"$3\r\nBob\r\n"

                # Exercise all 8 logical shards across all 4 CPU cores (Cores 0..3)
                for i in range(16):
                    k = f"shard_test_key_{i}"
                    v = f"val_{i}"
                    assert cmd_a("SET", k, v) == b"+OK\r\n"
                    assert cmd_a("GET", k) == f"${len(v)}\r\n{v}\r\n".encode("ascii")

                assert cmd_a("INCRBY", "bare_counter", "99") == b":99\r\n"
                assert cmd_a("INCR", "bare_counter") == b":100\r\n"

                # Verify AP cores (Cores 1..3) executed routed shard commands!
                ap_ops_reply = cmd_a("CORESTATS")
                ap_ops = int(ap_ops_reply[1:-2].decode("ascii"))
                assert ap_ops > 0, f"Expected AP worker cores (1..3) to execute routed shard ops, got {ap_ops}"
                print(
                    f"[PASS] M4/M6/M7: Native VirtIO-Net TCP:6379 + Multi-Tenant Isolation + "
                    f"Multicore AP Shard Routing verified ({ap_ops} ops executed on AP Cores 1..3)."
                )

        # 4. Verify real off-the-shelf redis-cli interoperability against bare-metal NakedKV!
        if shutil.which("redis-cli"):
            rcli_out = subprocess.check_output(
                ["redis-cli", "-h", "127.0.0.1", "-p", str(host_port), "PING"],
                timeout=5.0,
            ).decode("utf-8").strip()
            assert rcli_out == "PONG", f"Unexpected redis-cli output: {rcli_out!r}"
            print("[PASS] Off-the-shelf `redis-cli` connected via TCP to bare-metal NakedKV -> PONG.")

        # 5. Request per-core hardware LAPIC telemetry over serial & clean poweroff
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
