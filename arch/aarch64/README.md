# NakedKV AArch64 Bare-Metal Target Specification (`arch/aarch64/`)

## Target Environment & Toolchain Status

On our Apple M1 (`arm64`) development workstation:
- `qemu-system-aarch64` (`/opt/homebrew/bin/qemu-system-aarch64`) and EDK2 AArch64 UEFI firmware (`/opt/homebrew/share/qemu/edk2-aarch64-code.fd`) are installed locally.
- `gnat_native 14.2.1` compiles all 17 `SPARK_Mode => On` core packages + `SPARKNaCl 4.0.1` natively to 64-bit ARMv8-A (`arm64-apple-darwin`) machine code (`tests/` and `benchmarks/`), empirically confirming LP64 ARM64 code-generation and endianness compatibility of the entire verified database core.
- `gnat_aarch64_elf` (freestanding `aarch64-none-elf` GNAT cross-compiler) is not currently installed in the local Alire cache (`gnat_x86_64_elf 16.1.0` is the active bare-metal cross-compiler per Section 3: *"Initial CPU architecture: x86-64. Future architecture: AArch64"*).

## Shared Hardware-Independent Verified Core (Zero Changes Required)

By `ADR-001`, **100% of the 17 formally verified `SPARK_Mode => On` packages** (`tenancy/`, `crypto/`, `auth/`, `sharding/`, `scheduler/`, `metrics/`, `memory/`, `engine/` [KV + Structures + PubSub], `protocol/`, `replication/`, `workers/`, `management/`) have zero x86-64 dependencies and compile unchanged for LP64 `aarch64-elf`.

## Platform-Specific Replacements for `arch/aarch64/`

| Architectural Layer | `arch/x86_64/` Implementation | `arch/aarch64/` Equivalent |
| :--- | :--- | :--- |
| Boot & Page Security | Multiboot2 -> Long Mode, 4 KiB `W^X` PTEs (`EFER.NXE` + `CR0.WP`) | UEFI Stub / ARM64 Image (`EL2 -> EL1`), `TTBR0_EL1` 4 KiB `UXN`/`PXN`/`AP[2]` `W^X` descriptors |
| Serial Console | 16550A UART (`COM1` I/O port `0x3F8`) | ARM PrimeCell PL011 MMIO UART (`0x0900_0000` on QEMU `virt` / SBSA) |
| Interrupts & IOMMU | 64-bit IDT + Local APIC + Intel VT-d (`DMAR`) | `VBAR_EL1` Vector Table + ARM GICv3 + ARM SMMUv3 (`IORT`) |
| SMP Multicore Bring-Up | Local APIC `INIT-SIPI-SIPI` (`0x8000` trampoline) | ARM PSCI `CPU_ON` (`SMC`/`HVC` `0xC4000003`) + `MPIDR_EL1` + ACPI `MADT`/`SRAT` |
| Clock & Hardware RNG | `RDTSC` + `CPUID`-guarded `RDRAND` | `CNTVCT_EL0` / `CNTFRQ_EL0` + `ID_AA64ISAR0_EL1.RNDR`-guarded `RNDR` |
| Memory Ordering | `mfence` / `lock xaddq` / `xchgb` | `dmb ish` / ARMv8.1-LSE `ldaddal` / `swpalb` |
| Network Controllers | `drivers/nakedkv_virtio_net.*` & `drivers/nakedkv_e1000.*` | Identical PCIe `NakedKV_E1000` MMIO & `VirtIO-Net` MMIO/PCIe drivers via ECAM |
