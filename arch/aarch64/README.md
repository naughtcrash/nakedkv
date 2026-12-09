# NakedKV AArch64 Bare-Metal Target Roadmap (`arch/aarch64/`)

## Target Feasibility (Validated in M0)

During M0 toolchain validation, Alire (`alr`) confirmed availability of `gnat_aarch64_elf` alongside `qemu-system-aarch64` and EDK2 AArch64 UEFI firmware (`/opt/homebrew/share/qemu/edk2-aarch64-code.fd`).

## Shared Hardware-Independent Core

By ADR-001, **100% of the 12 formally verified SPARK core packages** (`tenancy/`, `crypto/`, `auth/`, `sharding/`, `scheduler/`, `metrics/`, `memory/`, `engine/`, `protocol/`, `workers/`, `management/`) have zero x86-64 dependencies and compile unchanged for LP64 `aarch64-elf`.

## Platform-Specific Replacements Planned for AArch64

| Architectural Layer | `arch/x86_64/` Implementation | Planned `arch/aarch64/` Equivalent |
| :--- | :--- | :--- |
| Boot Protocol | Multiboot2 (`0xE85250D6`) -> 64-bit Long Mode | UEFI Stub / ARM64 Linux-header Image (`EL2` -> `EL1`, MMU 4KiB/2MiB granules) |
| Serial Console | 16550A UART (`COM1` I/O port `0x3F8`) | ARM PrimeCell PL011 MMIO UART (`0x0900_0000` on QEMU `virt`) |
| Interrupt Controller | 64-bit IDT + Local APIC (`0xFEE0_0000`) | Exception Vector Table (`VBAR_EL1`) + ARM GICv3 Distributor/Redistributor |
| SMP Multicore Bring-Up | Local APIC `INIT-SIPI-SIPI` (`0x8000` trampoline) | ARM PSCI `CPU_ON` (`SMC`/`HVC` `0xC4000003`) + `MPIDR_EL1` affinity IDs |
| Monotonic Clock & Entropy | `RDTSC` + `RDRAND` | `CNTVCT_EL0` / `CNTFRQ_EL0` + ARMv8.5-RNG `RNDR` |
| Memory Ordering | `mfence` / `lock xaddq` / `xchgb` | `dmb ish` / LSE `ldaddal` / `swpalb` |
