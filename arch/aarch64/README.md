# NakedKV AArch64 (`ARM64`) Bare-Metal Architecture (`arch/aarch64/`)

## Implementation & Verification Status: **Implemented & Verified on `NakedCore`**

By migrating NakedKV's bare-metal foundation onto **[NakedCore](https://github.com/naughtcrash/nakedcore)** (`vendor/nakedcore`), `AArch64` (`ARMv8-A EL1`) has graduated from a future target specification (Section 3) to a **first-class, mechanically audited, CI-tested bare-metal target** alongside `x86-64`:

- **Freestanding Cross-Compiler & Zero-Footprint Runtime:** Built with `gnat_aarch64_elf 16.1.0` against `vendor/nakedcore/runtime_aarch64` (`./vendor/nakedcore/tools/build_rts.sh aarch64`) with per-core zeroized static secondary stacks.
- **Signed Bare-Metal Artifacts:** `./tools/build_baremetal.sh` builds, audits (`audit_baremetal_elf.py`: `PT_LOAD=3` strict `W^X`, `ARM64ImageHdr=OK`, `zero-syscalls=OK`), and Ed25519-signs `boot/build/aarch64/nakedkv.elf` (`276 KiB`), `nakedkv.elf.manifest`, and raw ARM64 boot image `boot/build/aarch64/nakedkv.img`.
- **End-to-End 4-Core Bare-Metal Verification (`tools/test_baremetal_aarch64.py`):** Boots `boot/build/aarch64/nakedkv.elf` directly on 4-core `qemu-system-aarch64 -M virt -cpu cortex-a57 -smp 4` (with zero guest OS) and verifies:
  1. `EL2 -> EL1` drop, `VMSAv8-64` 4 KiB `W^X` page tables + `SCTLR_EL1.WXN`, and Flattened Device Tree (`FDT`) discovery of 4 CPUs, 256 MiB RAM, and VirtIO-MMIO transports.
  2. `ARM PSCI CPU_ON` (`0xC4000003`) 4-core simultaneous SMP execution across Cores `0..3`.
  3. Live `PL011` UART serial `AUTH` / `SET` / `GET`.
  4. `VirtIO-MMIO` DMA networking over `NakedCore`'s `SPARK_Mode => On` RFC 9293 TCP/IP stack across `:6379` (`RESP2` & `RESP3`, cross-tenant isolation, AP shard routing, and off-the-shelf `redis-cli` connectivity), `:6380` (Ed25519-signed `VERIFYUPDATE` & anti-rollback), and `:6381` (`ChaCha20-Poly1305` AEAD encrypted `RESP3`), finishing with clean `PSCI SYSTEM_OFF`.

## Shared Hardware-Independent Verified Core (Zero Changes Required)

100% of the **17 formally verified `SPARK_Mode => On` NakedKV packages** (`2,283 / 2,283` VCs proved) + `SPARKNaCl 4.0.1` + `NakedCore.Networking.Stack` / `TCP` + `NakedCore.Drivers.Virtio.Split_Ring` compile unchanged for LP64 `aarch64-elf`.

## Dual-Architecture Mapping (`NakedCore` + `arch/{x86_64,aarch64}/nakedkv_hw_ext.adb`)

| Architectural Layer | `x86-64` Implementation | `AArch64` (`ARM64`) Implementation |
| :--- | :--- | :--- |
| Boot & Page Security | `NakedCore` Multiboot2/PVH -> Long Mode, 4 KiB `W^X` PTEs (`EFER.NXE` + `CR0.WP`) | `NakedCore` ARM64 Image (`EL2 -> EL1`), `TTBR0_EL1` 4 KiB `UXN`/`PXN`/`AP[2]` `W^X` + `SCTLR_EL1.WXN` |
| Serial Console | `NakedCore.Drivers.Serial` 16550A UART (`COM1` `0x3F8`) | `NakedCore.Drivers.Serial` ARM PrimeCell `PL011` MMIO UART (`0x0900_0000`) |
| Platform Discovery | Multiboot2 e820 + ACPI `MADT` / `SRAT` (NUMA) / `DMAR` (Intel VT-d) | Flattened Device Tree (`FDT`) `/cpus`, `/memory`, `virtio_mmio` |
| SMP Multicore Bring-Up | `NakedCore.CPU` Local APIC `INIT-SIPI-SIPI` (`0x8000` trampoline) | `NakedCore.CPU` ARM `PSCI CPU_ON` (`HVC` `0xC4000003`) + `MPIDR_EL1` |
| Clock & Entropy Seed | `RDTSC` + `CPUID`-guarded `RDRAND` (`arch/x86_64/nakedkv_hw_ext.adb`) | `CNTVCT_EL0` / `CNTFRQ_EL0` counter seed (`arch/aarch64/nakedkv_hw_ext.adb`) |
| Memory Ordering | GCC `__atomic_*` / `mfence` / `lock` (`NakedCore.CPU`) | GCC `__atomic_*` / `dmb ish` / `dsb sy` (`NakedCore.CPU`) |
| Network Controllers | `Intel e1000` PCIe MMIO (`nakedkv_e1000.*`) + `NakedCore` `VirtIO-Net` PCI | `NakedCore` `VirtIO-Net` MMIO (`NakedCore.Drivers.Virtio.Net`) |
