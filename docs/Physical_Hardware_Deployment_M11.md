# Milestone M11 — Physical x86-64 Server Deployment Guide & Honesty Statement

Per Sections 2, 5, 17, 28, and 36 (*"QEMU may be used during development, but emulated execution is not equivalent to verified physical bare-metal execution. Do not claim successful physical hardware support based only on QEMU output"*), this document states the exact hardware verification status and provides the reproducible runbook for booting `boot/build/nakedkv.iso` on a physical x86-64 server.

---

## 1. Current Environment Honesty Statement

- **Development & Verification Host:** Apple M1 (`arm64` / `aarch64`, 8 cores, 16 GiB RAM, macOS `27.2.1`).
- **What Has Been Executed & Verified Today:**
  - Standalone `x86_64-elf` Ring-0 Multiboot2 machine images (`boot/build/nakedkv.iso` and `boot/build/nakedkv_node2.iso`, `150 KiB` `nakedkv.elf`, zero OS / zero libc / zero POSIX dependencies) booted via UEFI (`edk2-x86_64-code.fd`) + GRUB2 across single-node and **two-node 4-core SMP clusters** in `qemu-system-x86_64` (`-smp 4`).
  - Hardware page-level `W^X` (`IA32_EFER.NXE` + `CR0.WP`), unmapped `0x0` NULL page and BSP/AP stack guard pages, ACPI RSDP/RSDT/XSDT/MADT discovery, Multiboot2 e820 RAM map discovery, Local APIC `INIT-SIPI-SIPI` 4-core simultaneous execution, IB700 hardware watchdog, PCI VirtIO-Net DMA, `:6379` RESP2, `:6380` Ed25519-signed management, and `:6381` `ChaCha20-Poly1305` AEAD transport.
- **Hardware Blocker for M11 & Physical `E3–E12` Benchmarks:**
  - Because no physical bare-metal `x86-64` server is attached to this Apple M1 (`arm64`) machine, **Milestone M11 (physical x86-64 server boot & external NIC cable test)** and **physical bare-metal energy/latency experiments (`E3–E12` RAPL/wall-wattage)** have **not** been claimed as completed on physical silicon.

---

## 2. Physical x86-64 Server Requirements & NIC Driver Scope

1. **CPU & Firmware:**
   - 64-bit Intel Xeon or AMD EPYC (`x86-64`) with Local APIC (`xAPIC`), `SSE2`, `NX/XD` (`CPUID.80000001H:EDX[20]`), and UEFI or Legacy BIOS boot via GRUB2 Multiboot2.
   - `RDRAND` (`CPUID.01H:ECX[30]`) is automatically detected at runtime and used for ephemeral X25519 entropy when present, falling back safely if absent.
2. **Serial Console:**
   - Standard `16550A` UART on I/O port `0x3F8` (`COM1`, `115200 8N1`) or BMC/IPMI Serial-over-LAN (`ipmitool sol activate`).
3. **Network Interface Controller (NIC):**
   - Current driver (`drivers/nakedkv_virtio_net.*`) implements PCI `VirtIO-Net` (`Vendor 16#1AF4#, Device 16#1000#`), supporting bare-metal SmartNIC/DPU VirtIO-PCI presentation (e.g., NVIDIA BlueField / Pensando / AWS Nitro bare-metal VirtIO-PCI devices).
   - For motherboards with discrete Intel `i210` / `i350` / `X550` / `E810` Ethernet controllers without VirtIO-PCI presentation, add a dedicated MMIO descriptor-ring driver under `drivers/` implementing the same `Init_NIC` / `Poll_Receive` / `Transmit_Frame` interface as `NakedKV_VirtIO_Net`.

---

## 3. Step-by-Step Physical Boot Runbook

1. **Build Reproducible Appliance Image:**
   ```bash
   ./tools/build_baremetal.sh
   shasum -a 256 boot/build/nakedkv.elf boot/build/nakedkv.iso
   ```
2. **Flash to Boot Media or Mount via BMC Virtual Media:**
   ```bash
   # Direct USB flash (replace /dev/sdX carefully on provisioning host):
   sudo dd if=boot/build/nakedkv.iso of=/dev/sdX bs=4M status=progress oflag=sync
   ```
   Or attach `boot/build/nakedkv.iso` via iDRAC / iLO / Redfish Virtual CD-ROM.
3. **Recommended BIOS / UEFI Configuration for Deterministic Benchmarks:**
   - Enable `Execute Disable Bit (XD / NX)`.
   - Disable OS watchdog override if using external BMC watchdog; set Power Profile to `OS Control` (for energy experiments `E10`) or `Maximum Performance` (for peak throughput/p99 experiments `E3–E8`).
   - Record SMT (`Hyper-Threading`) state explicitly (Section 6 requires testing SMT-Off and SMT-On as separate experimental configurations).
4. **Verify Physical Serial Boot & External Client Connectivity:**
   - Connect serial console (`115200 8N1`) and confirm:
     - `[BOOT] Detected Logical CPUs` matches physical core/thread topology from ACPI MADT.
     - `[BOOT] Available Physical RAM` matches installed DIMM capacity from Multiboot2 e820 map.
     - `[SEC ] Hardware Page Security : W^X Enforced`.
     - `[SMP ] Simultaneous Multicore Execution Verified: PASS` with distinct hardware `LAPIC_ID` values per core.
   - From a separate physical load-generator host on the isolated L2 management/data VLAN:
     ```bash
     ./tests/bin/nakedkv_secure_cli mgmt 10.0.2.15 6380 1 PING
     ./tests/bin/nakedkv_secure_cli aead 10.0.2.15 6381 "AUTH|1|t1_rw" "SET|hw:check|PhysicalSilicon" "GET|hw:check"
     ```
