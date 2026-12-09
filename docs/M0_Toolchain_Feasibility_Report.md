# M0 — Toolchain, Bare-Board Runtime, and SMP Feasibility Report

**Date:** 2026-12-09  
**Host Development System:** Apple M1 (`arm64`), macOS 27.2.1 (`Darwin Kernel Version 27.2.0`), 8 logical cores, 16 GiB RAM  
**Target Bare-Metal Architecture:** `x86_64-elf` (64-bit Long Mode, Ring 0, Multiboot2)

---

## 1. Executive Summary

Milestone M0 empirically evaluated the compiler toolchains, bare-board runtime availability, formal verification provers, system-level model checkers, bootloader image generators, and hardware emulation tooling required to build NakedKV without relying on any general-purpose guest operating system.

### Key Empirical Finding (Critical Runtime Discovery)

Invoking `x86_64-elf-gnatls -v` on the FSF bare-metal cross-compiler (`gnat_x86_64_elf` 16.1.0) produced:

```text
GNATLS 16.1.0
Default runtime not available. Use --RTS= with a valid runtime
```

A full recursive filesystem audit confirmed **zero bundled Ada runtime directories (`adainclude` / `adalib` / `runtime.xml`)** ship inside `gnat_x86_64_elf` 16.1.0—meaning there is **no pre-built Ravenscar or Jorvik SMP multicore Ada tasking runtime for bare-metal `x86_64-elf`**.

Per Section 3 of the NakedKV specification (*"If the available x86-64 runtime cannot initialize and execute across multiple processors, either: 1. Extend the minimal hardware runtime. 2. Implement explicit native CPU workers..."*), NakedKV resolves this cleanly and transparently by:

1. Implementing an audited, minimal Zero-Footprint (ZFP) `x86_64-elf` Ada/SPARK runtime in `runtime/` (`runtime/adalib/libgnat.a`, verified via `tools/build_rts.sh` and `x86_64-elf-gnatls --RTS=runtime`).
2. Implementing explicit native x86-64 Application Processor (AP) initialization via Local APIC `INIT-SIPI-SIPI` in `arch/x86_64/` and native per-core shared-nothing execution loops in `workers/`, rather than simulating concurrency on one core or substituting host OS threads.

---

## 2. Validated Toolchain Matrix

| Component | Tool / Binary | Validated Version | License | Role in NakedKV |
| :--- | :--- | :--- | :--- | :--- |
| Package / Toolchain Manager | `alr` (Alire) | `2.1.1` | GPL-3.0-or-later | Reproducible Ada/SPARK toolchain management |
| Host Ada/SPARK Compiler | `gnat_native` (`gcc`) | `14.2.1` | GPL-3.0-or-later WITH GCC-exception-3.1 | Host-based execution (`E2`), unit, property & differential testing |
| Build System | `gprbuild` | `26.0.1` | GPL-3.0-or-later | Multi-target builds (`host` and `x86_64-elf`) |
| Bare-Metal Cross-Compiler | `gnat_x86_64_elf` (`x86_64-elf-gcc`) | `16.1.0` | GPL-3.0-or-later WITH GCC-exception-3.1 | Freestanding `x86_64-elf` kernel, drivers, and SPARK engine |
| Bare-Metal Linker / Binutils | `x86_64-elf-ld.bfd`, `x86_64-elf-as` | `2.44` (bundled with `16.1.0`) | GPL-3.0-or-later | Multiboot2 ELF64 linking at physical `1 MiB` |
| SPARK Formal Verifier | `gnatprove` (`gnat2why`, `why3`) | `14.1.1` (Why3 `1.6.0+git`) | GPL-3.0-or-later | Flow analysis, AoRTE proof, and functional contract proof |
| SMT Prover 1 | `z3` | `4.13.0` (64-bit) | MIT License | Primary arithmetic, array, and quantifier SMT discharge |
| SMT Prover 2 | `cvc5` | `1.1.2` | BSD-3-Clause (linked with LGPLv3 GMP/LibPoly) | Independent multi-prover SMT verification |
| SMT Prover 3 | `alt-ergo` | `2.4.0` | Apache-2.0 / OCamlPro non-commercial / open-source | Algebraic and polymorphic Why3 proof obligations |
| System-Level Model Checker | `tlc2.TLC` (`tla2tools.jar`) on OpenJDK | `2026.10.06` / Corretto `25.0.1` | MIT License (TLA+ Tools) / GPLv2+CE (OpenJDK) | Exhaustive state-space verification of concurrency & isolation |
| Multiboot2 Bootloader Tool | `x86_64-elf-grub-mkrescue` + `xorriso` | GRUB `2.12` / `xorriso 1.5.8.pl02` | GPL-3.0-or-later | Reproducible bootable Multiboot2 ISO (`nakedkv.iso`) |
| Hardware Emulator | `qemu-system-x86_64` | `11.1.4` | GPL-2.0-only | Bare-metal Multiboot2 boot, SMP (`-smp 4`), and VirtIO-Net testing |
| Differential Oracle | `redis-server`, `redis-cli` | Installed via Homebrew | BSD-3-Clause / RSALv2 / SSPL (external oracle only) | Differential behavioral testing (`E0` / compatibility validation) |

---

## 3. Licensing Analysis & Reproducible Alternatives

1. **Runtime Exception Preservation (Compiled NakedKV Appliance Binary):**
   - Both `gnat_native` (14.2.1) and `gnat_x86_64_elf` (16.1.0) from `GNAT-FSF-builds` carry the **GCC Runtime Library Exception v3.1** (`GPL-3.0-or-later WITH GCC-exception-3.1`).
   - NakedKV's minimal bare-metal runtime (`runtime/adainclude/`) uses only FSF GCC Runtime Library Exception intrinsic specifications (`ada.ads`, `interfac.ads`, `a-unccon.ads`, `s-stoele.ads/.adb`, `s-maccod.ads`, `s-atacco.ads/.adb`, `s-unstyp.ads`) plus clean-room NakedKV bare-metal units (`system.ads`, `last_chance_handler.ads/.adb`, `gnat_mem_builtins.ads/.adb`). Linking against `runtime/adalib/libgnat.a` therefore imposes no copyleft restriction on proprietary or permissive cloud-provider appliance deployments.
2. **Build & Verification Tooling (Build-Time Only):**
   - `gnatprove`, `gprbuild`, `qemu-system-x86_64`, and `xorriso` are invoked strictly as external build/verification/test tools; none of their code is linked into the NakedKV binary.
   - **Bootloader Note:** `x86_64-elf-grub` (GRUB 2.12, GPL-3.0-or-later) is packaged on the outer boot medium (`boot/grub/`) as a separate Multiboot2 loader program executing prior to transferring control to the standalone `nakedkv.elf` machine image. Alternative permissive Multiboot2 bootloaders (e.g., Limine under BSD-2-Clause) can boot the exact same Multiboot2-compliant `nakedkv.elf` image without modification.

---

## 4. Empirical Build & Runtime Verification Evidence

1. **Minimal Bare-Metal Runtime Compilation (`tools/build_rts.sh`):**
   - Compiled all 9 runtime units with `x86_64-elf-gcc -O2 -mno-red-zone -fno-pic -fno-pie -ffunction-sections -fdata-sections -nostdinc` and archived `runtime/adalib/libgnat.a`.
   - Enforced zero-footprint restrictions via `runtime/gnat.adc`:
     - `No_Exception_Propagation`, `No_Finalization`, `No_Tasking`, `No_Protected_Types`, `No_Delay`, `No_Recursion`, `No_Secondary_Stack`, `No_Implicit_Heap_Allocations`.
   - Verified runtime recognition via `x86_64-elf-gnatls -v --RTS=/Users/sam/Documents/NakedKV/runtime` (exit code `0`).
2. **x86-64 ABI & Interrupt Safety Requirements Identified:**
   - All bare-metal Ada and assembly units **must** compile with `-mno-red-zone` so Ring-0 hardware interrupts/exceptions do not clobber the 128-byte System V AMD64 red zone below `%rsp`.
   - Early boot assembly (`boot/`) **must** enable SSE (`CR0.MP=1`, `CR0.EM=0`, `CR4.OSFXSR=1`, `CR4.OSXMMEXCPT=1`) before entering 64-bit Ada code so compiler-emitted XMM register moves never trigger `#UD` (Invalid Opcode).

---

## 5. Known Environment Boundaries & Honesty Statement

- **Host CPU vs. Target CPU:** The development host is an Apple M1 (`arm64`), whereas the primary bare-metal target is `x86-64`. Consequently, `qemu-system-x86_64` executes via TCG software emulation on this host rather than hardware KVM/HVF x86 virtualization.
- **Implication for Benchmarking & Claims:** Functional bare-metal boot (M2), bare-metal storage (M3), VirtIO-Net + TCP/RESP2 networking (M4), APIC `INIT-SIPI-SIPI` multicore execution (M5), sharded multicore routing (M6), and multi-tenant isolation (M7) can all be genuinely executed and functionally verified inside `qemu-system-x86_64`. However, per Sections 2, 5, 28, and 36:
  - Emulated QEMU TCG execution is **never** claimed as verified physical bare-metal hardware support (M11 requires an actual x86-64 physical server).
  - Performance and power hypotheses (Section 1 & 28) can be benchmarked natively on host hardware for `E0` (Redis) vs. `E2` (host-compiled NakedKV SPARK engine), while bare-metal vs. OS performance (`E3`–`E12`) must be executed on dedicated physical x86-64 hardware (M11/M12), never extrapolated from TCG emulation timings.
