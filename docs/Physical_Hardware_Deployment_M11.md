# Milestone M11 — Physical x86-64 Server Deployment Guide & Honesty Statement

Per Sections 2, 5, 17, 28, and 36 (*"QEMU may be used during development, but emulated execution is not equivalent to verified physical bare-metal execution. Do not claim successful physical hardware support based only on QEMU output"*), this document states the exact hardware verification status and provides the reproducible runbook for booting `boot/build/nakedkv.iso` on a physical x86-64 server.

---

## 1. Current Environment Honesty Statement

- **Development & Verification Host:** Apple M1 (`arm64` / `aarch64`, 8 physical cores, 16 GiB RAM, macOS `27.2.1`).
- **What Has Been Executed & Verified Today:**
  - Standalone `x86_64-elf` Ring-0 Multiboot2 machine images (`boot/build/nakedkv.iso` and `boot/build/nakedkv_node2.iso`, `202 KiB` Ed25519-signed `nakedkv.elf`, zero OS / zero libc / zero POSIX dependencies) booted via UEFI (`edk2-x86_64-code.fd`) + GRUB2 across:
    1. **Intel Q35 + Physical-Class Intel `e1000` Gigabit Ethernet (`82540EM` `0x8086:0x100E`) + 2-Node ACPI `SRAT` Multi-NUMA + Intel VT-d `DMAR` IOMMU (`tools/test_baremetal_e1000_numa.py`)**: 4 simultaneous x86-64 cores (`Cores 0..1 -> NUMA 0`, `Cores 2..3 -> NUMA 1`), MMIO DMA descriptor rings at `0x81040000`, live `RESP3` (`HELLO 3`), cross-shard `MSET`/`MGET`, Hashes/Lists/Sets/ZSets, `MULTI`/`EXEC`, cross-tenant Pub/Sub, Ed25519-signed ELF update verification (`VERIFYUPDATE`), and `ChaCha20-Poly1305` AEAD (`:6381`).
    2. **Single-Node & Two-Node 4-Core SMP Clusters with `VirtIO-Net` (`tools/test_baremetal_qemu.py`, `control-plane/nakedkv_cloud_pilot.py`)**: Full M13 HA replication/fencing, M14 cross-node `-MOVED` sharding & live zero-read-downtime tenant migration, and cold-reboot reconciliation.
- **Hardware Blocker for M11 & Physical `E3–E12` Benchmarks:**
  - Because no physical bare-metal `x86-64` server is attached to this Apple M1 (`arm64`) machine, **Milestone M11 (physical x86-64 server boot & external NIC cable test)** and **physical bare-metal energy/latency experiments (`E3–E12` RAPL/wall-wattage)** have **not** been claimed as completed on physical silicon.

---

## 2. Supported Physical x86-64 Server Hardware & NIC Drivers

1. **CPU, NUMA & Firmware:**
   - 64-bit Intel Xeon or AMD EPYC (`x86-64`) with Local APIC (`xAPIC`), `SSE2`, `NX/XD` (`CPUID.80000001H:EDX[20]`), ACPI `MADT`, optional multi-socket ACPI `SRAT` NUMA tables, optional ACPI `DMAR` (Intel VT-d), and UEFI or Legacy BIOS boot via GRUB2 Multiboot2.
   - `RDRAND` (`CPUID.01H:ECX[30]`) is dynamically detected at runtime and used for ephemeral X25519 entropy when present.
2. **Serial Console:**
   - Standard `16550A` UART on I/O port `0x3F8` (`COM1`, `115200 8N1`) or BMC/IPMI Serial-over-LAN (`ipmitool sol activate`).
3. **Built-In Bare-Metal Network Interface Controller (NIC) Drivers (`drivers/`):**
   - **Physical Intel Gigabit Ethernet (`drivers/nakedkv_e1000.*`):** Supports Intel `82540EM` (`0x8086:0x100E`), `82545EM` (`0x8086:0x100F`), `82543GC` (`0x8086:0x1004`), and `82574L` (`0x8086:0x10D3` — common dedicated management/appliance NIC on Supermicro server motherboards) via 32-bit/64-bit PCI MMIO BAR0, hardware/EEPROM MAC discovery (`RAL0`/`RAH0` + `EERD`), Interrupt Throttling Moderation (`ITR`), and zeroize-on-recycle 32-descriptor RX/TX DMA rings.
   - **PCI `VirtIO-Net` (`drivers/nakedkv_virtio_net.*`):** Supports `0x1AF4:0x1000` for bare-metal SmartNIC/DPU VirtIO-PCI presentation (e.g., NVIDIA BlueField / AWS Nitro bare-metal VirtIO-PCI devices).

---

## 3. Step-by-Step Physical Boot & Signed Update Runbook

1. **Build Reproducible Appliance Image & Signed Update Manifest:**
   ```bash
   ./tools/build_baremetal.sh
   shasum -a 256 boot/build/nakedkv.elf boot/build/nakedkv.elf.manifest boot/build/nakedkv.iso
   ```
2. **Flash to Boot Media or Mount via BMC Virtual Media:**
   ```bash
   # Direct USB flash (replace /dev/sdX carefully on provisioning host):
   sudo dd if=boot/build/nakedkv.iso of=/dev/sdX bs=4M status=progress oflag=sync
   ```
   Or attach `boot/build/nakedkv.iso` via iDRAC / iLO / Supermicro BMC / Redfish Virtual CD-ROM.
3. **Recommended BIOS / UEFI Configuration for Deterministic Benchmarks:**
   - Enable `Execute Disable Bit (XD / NX)` and ACPI `SRAT` NUMA reporting.
   - Set Power Profile to `OS Control` (for adaptive energy-polling experiments `E10`) or `Maximum Performance` (for peak throughput/p99 experiments `E3–E8`).
   - Record SMT (`Hyper-Threading`) state explicitly (Section 6 requires testing SMT-Off and SMT-On as separate experimental configurations).
4. **Verify Physical Serial Boot & External Client Connectivity:**
   - Connect serial console (`115200 8N1`) and confirm:
     - `[BOOT] Detected Logical CPUs` and `[BOOT] NUMA Nodes Discovered` match installed socket/core topology.
     - `[BOOT] Available Physical RAM` matches installed DIMM capacity from Multiboot2 e820 map.
     - `[NET ] Intel e1000 GbE Online` (or `VirtIO-Net DMA Online`) prints discovered physical MAC address.
     - `[SMP ] Simultaneous Multicore Execution Verified: PASS` with distinct hardware `LAPIC_ID` and `NUMA` values per core.
   - From a separate physical load-generator host on the isolated L2 management/data VLAN:
     ```bash
     ./tests/bin/nakedkv_secure_cli mgmt 10.0.2.15 6380 1 PING
     ./tests/bin/nakedkv_secure_cli mgmt 10.0.2.15 6380 2 VERIFYUPDATE "$(cat boot/build/nakedkv.elf.manifest)"
     ./tests/bin/nakedkv_secure_cli aead 10.0.2.15 6381 "HELLO|3|AUTH|1|t1_rw" "SET|hw:check|PhysicalSilicon" "GET|hw:check"
     ```
