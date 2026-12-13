# NakedKV Scientific Research Log

Per Section 35 (*Research and documentation principles*), every architectural milestone and experimental finding—including negative findings and environment constraints—is recorded here with reproducible commands and raw evidence.

---

## Entry 001 — M0 Bare-Metal x86-64 Runtime & SMP Investigation (2026-12-09)

1. **Problem:** Determine whether standard open-source GNAT bare-metal x86-64 toolchains provide an out-of-the-box Ravenscar/Jorvik multicore runtime suitable for NakedKV.
2. **Hypothesis (H-M0):** `gnat_x86_64_elf` ships a minimal `light` or `light-tasking` runtime that can be directly targeted by `gprbuild`.
3. **Experiment:** Installed `gnat_x86_64_elf=16.1.0` via Alire (`alr`) and inspected runtime search paths with `x86_64-elf-gnatls -v` and full filesystem search for `system.ads` and `runtime.xml`.
4. **Result (Hypothesis Rejected — Negative Result Recorded):**
   - `x86_64-elf-gnatls -v` reported `Default runtime not available. Use --RTS= with a valid runtime`.
   - Zero `adainclude` or `adalib` directories ship in `gnat_x86_64_elf=16.1.0`.
5. **Action Taken & Verification:**
   - Implemented a minimal, auditable Zero-Footprint `x86_64-elf` runtime in `runtime/` (`tools/build_rts.sh`), compiled with `-mno-red-zone -fno-pic -fno-pie`, producing `runtime/adalib/libgnat.a`.
   - Selected explicit hardware Local APIC `INIT-SIPI-SIPI` per-core worker loops (`ADR-002`) for native multicore execution.

---

## Entry 002 — TLA+ Model Checking Caught Ghost-Attribution & Lifecycle Subtlety (2026-12-09)

1. **Problem:** Verify system-level multi-tenant lifecycle transitions, credential revocation, quota enforcement, eviction isolation, and memory-reuse zeroization before writing Ada/SPARK implementation code.
2. **Hypothesis (H-TLA-1):** Our initial `TenantIsolation.tla` specification satisfies `TypeOK`, `ResourceIsolationInvariant`, `MemoryReuseIsolationInvariant`, `ResponseIsolationInvariant`, `FunctionalNonInterferenceInvariant`, and `LifecycleDeletionInvariant` across all reachable states.
3. **Experiment:** Ran `tlc2.TLC -workers 4 TenantIsolation.tla` on OpenJDK 25.0.1.
4. **Result:**
   - Initial TLC run explored 49,272 distinct states in 1s and produced an 11-state counterexample trace when `CompleteDeleteTenant(1)` executed immediately after a data-plane `SET` by Tenant 2 without updating the actor tag in `lastResp`, revealing that **control-plane lifecycle mutations must also carry explicit tenant attribution and be subjected to the exact same cross-tenant non-interference invariant as data-plane operations**.
   - After attributing all control-plane lifecycle actions (`BeginProvision`, `ActivateTenant`, `RollbackProvision`, `SuspendTenant`, `ResumeTenant`, `RotateCredentials`, `BeginDeleteTenant`, `CompleteDeleteTenant`) to their target tenant `t`, TLC exhaustively verified **100% of reachable states** (`61,931,339` states generated, `4,654,377` distinct states to depth 31) with zero invariant violations, proving both data-plane and lifecycle non-interference.
   - `ShardOwnership.tla` likewise passed exhaustive TLC verification (`2,079,702` states generated, `545,297` distinct states, `3,271,782` temporal graph states) proving single authoritative shard ownership during live two-phase migration (`SingleAuthoritativeOwnerInvariant`), bounded queue backpressure, per-connection pipelined sequence ordering, and temporal liveness (`AllAdmittedEventuallyDelivered`, `MigrationsEventuallyComplete`).

---

## Entry 003 — SPARK Formal Verification Caught Three Subtle Corner-Case Bugs Missed by Conventional Testing (2026-12-09)

1. **Problem:** Establish whether formal verification (`gnatprove` with Z3, cvc5, and Alt-Ergo) discovers real implementation defects beyond conventional unit and differential tests (Hypothesis 5 in Section 1).
2. **Findings (Positive Evidence for Hypothesis 5):**
   - **Defect 1 (Signed Division-Toward-Zero Boundary Bypass in RESP2 Parser):** In `NakedKV_RESP.Parse_Decimal_CRLF`, the overflow guard `if Acc > (Max_Allow - D) / 10` failed when `Max_Allow < D` (e.g., `Max_Allow = 6, D = 9`), because `(6 - 9) / 10 = -3 / 10 = 0` in truncating integer division, allowing `Acc = 9 > Max_Allow`. Z3 generated an exact counterexample (`Max_Allow = 8, D = 9`). Fixed via `if D > Max_Allow or else Acc > (Max_Allow - D) / 10`.
   - **Defect 2 (64-Bit Signed Overflow in `TTL` Rounding):** In `NakedKV_Workers.Execute_Command`, `(Pttl_Ms + 500) / 1000` could overflow `Integer_64'Last` when `Pttl_Ms` was within `500 ms` of `2^63 - 1`. Replaced with overflow-free `Pttl_Ms / 1000 + (if Pttl_Ms mod 1000 >= 500 then 1 else 0)`.
   - **Defect 3 (Zero-Quota Active Tenant Eviction Corner Case):** `gnatprove` proved that if a tenant could ever enter `State_Active` with `Quota_Slots = 0`, `Evict_One_Tenant_Local` could evict a slot while still failing the subsequent `Try_Charge_Slot`. Tightened `Descriptor_Well_Formed` (`State_Holds_Reservation => Quota_Slots >= 1`) and guarded `Evict_One_Tenant_Local` with `Charged_Slots >= 1`.

---

## Entry 004 — Bare-Metal x86-64 Stack-vs-BSS Page-Table Adjacency & Aggregate Temporaries (2026-12-09)

1. **Problem:** Initial 4-core bare-metal boot in `qemu-system-x86_64 -smp 4` completed Multiboot2 memory discovery, PCI VirtIO-Net DMA init, and 4-core Local APIC `INIT-SIPI-SIPI` bring-up (`Simultaneous Multicore Execution Verified: PASS`), then stalled inside `Init_Instance`.
2. **Root Cause:** Full-array aggregate assignment `Inst.Shards := (others => (others => <>))` caused GCC to construct a ~344 KiB temporary aggregate on the 64 KiB `bsp_stack`, growing downward into adjacent `.bss` page tables (`boot_pd0..3`).
3. **Resolution & Lesson:** Replaced large array aggregate assignments with in-place per-element `in out` initialization loops (`Init_Store`, `Init_Queue`), expanded `bsp_stack` to 256 KiB, and placed `.bss` page tables above all processor stacks. Bare-metal appliance immediately booted to `[READY]` in <1 second after GRUB handoff.

---

## Entry 005 — MacOS Host Assembler Deployment Target Discovery (2026-12-09)

1. **Observation:** On macOS 27.2.1 (`Darwin 27.2.0`), `gnat_native` 14.2.1 passed `-mmacosx-version-min=18.0` to Apple `clang -cc1as`, which rejected version `18.0` (macOS numbering jumped from 15 to 26/27).
2. **Reproducible Fix:** Exporting `MACOSX_DEPLOYMENT_TARGET=15.0` in all host build and CI scripts (`tools/ci_verify_all.sh`) resolves host assembly cleanly with zero compiler warnings.

---

## Entry 006 — Complementarity of Proof and Testing: Multi-Pop DRR Fairness Bug (2026-12-10)

1. **Problem:** Implement and verify Shreedhar-Varghese Weighted Deficit Round-Robin (`NakedKV_Scheduler.Schedule_Next_DRR`) for Milestone M8.
2. **Observation (Empirical Test Catching Specification Blind Spot):**
   - `Schedule_Next_DRR` passed 100% of `gnatprove` VCs proving absence of overflow, work conservation (`Selected_T` had `Pending >= 1`), and zero idle deficit accumulation (`Pending = 0 => Deficit = 0`).
   - However, our quantitative fairness unit test (`Weight = 3` vs `Weight = 1` with `Req_Cost = 100 <= Quantum_min = 100`) failed on the first run (`20:20` instead of `30:10`), because advancing `Cursor := Next_Tenant (Cur)` after popping a single small request while `Deficits (Cur) >= Req_Cost` caused `T1`'s unused deficit to accumulate without draining multiple requests per round.
3. **Fix & Re-Verification:** Added `Active_Turn : Boolean` to `DRR_Scheduler` so a tenant with remaining `Deficit >= Req_Cost` drains its quantum before `Cursor` advances and without receiving duplicate quantum additions. Both `gnatprove` (`0` unproved VCs) and the `3:1` quantitative fairness test (`30` vs `10` across 40 rounds) passed immediately—directly confirming Section 31 (*"Formal verification and empirical testing are complementary requirements"*).

---

## Entry 007 — Bare-Metal Hardware `CR0.WP=1` GDT Trap & `RDRAND` CPUID Guard (2026-12-10)

1. **Problem:** Enforce hardware `W^X` 4 KiB page protections (`IA32_EFER.NXE=1`, `CR0.WP=1`) and ephemeral X25519 handshake entropy in bare-metal Long Mode (`M10`).
2. **Findings During Bare-Metal QEMU Bring-Up:**
   - **Finding A (`CR0.WP=1` vs `.rodata` GDT):** Placing `gdt64` in `.rodata` (`RW=0, NX=1`) with descriptor Accessed bit `A=0` (`0x9A`/`0x92`) caused an immediate Ring-0 Write-Protection Page Fault (`#PF`, `e=0x0003`, `CR2=0x11b014`) on `movw $0x10, %ds`, because x86-64 CPU microcode writes `A=1` back to the GDT descriptor in memory! Moving `gdt64` to `.data` (`RW=1, NX=1` — still non-executable) and pre-setting `A=1` (`0x9B`/`0x93`) resolved the fault while keeping `.text` strictly `RO+X` and `.rodata` strictly `RO+NX`.
   - **Finding B (`RDRAND` CPUID Check):** Calling `rdrand` on `-cpu qemu64` without `+rdrand` triggered `#UD` when `Generate_Ephemeral_Entropy` assumed `RDRAND` support. Guarding `Generate_Ephemeral_Entropy` with dynamic `CPUID.01H:ECX[30]` inspection (`Has_RR`) and enabling `-cpu qemu64,+rdrand` verified clean execution across both configurations.

---

## Entry 008 — TLA+ & Two-Node Bare-Metal Cluster Validation of HA Failover & Live Migration (2026-12-10)

1. **Hypothesis:** Monotonic fencing tokens (`Min_Fencing_Token`) and leadership epochs prevent split-brain writes and committed-write loss across asynchronous/semi-synchronous failover (`M13`), and zero-read-downtime freeze (`TMig_Frozen_Exporting`) enables zero-data-loss live tenant migration (`M14`).
2. **Verification & Execution:**
   - `verification/tla/ReplicationFailover.tla` passed exhaustive TLC verification (`5,509` generated / `3,581` distinct states, `0` errors) for `NoSplitBrainInvariant`, `NoLostCommittedWritesInvariant`, and `ReplicaConvergenceInvariant`.
   - `control-plane/nakedkv_cloud_pilot.py` booted **two simultaneous 4-core W^X bare-metal appliances** (`nakedkv.iso` Node 1 & `nakedkv_node2.iso` Node 2), validating Ed25519-signed provisioning (`:6380`), `ChaCha20-Poly1305` AEAD customer sessions (`:6381`), `PULLREPL -> APPLYREPL` log shipping, deposed primary fencing (`-READONLY`), cross-node `-MOVED` sharding, live 3-key tenant migration (`MIGFREEZE -> EXPORTSLOT -> IMPORTKEY -> MIGCOMPLETE`), and cold-reboot JSON state reconciliation.

---

## Entry 009 — Milestone M12 Controlled `E0` (Redis 8.10.2) vs `E2` (NakedKV SPARK Engine) Benchmark (2026-12-10)

1. **Question (Section 28):** Does a formally verified, zero-heap SPARK storage and protocol engine (`E2`) impose a performance penalty relative to C-based `redis-server` (`E0`) when both run over identical OS TCP loopback sockets, and how large is the OS socket/context-switch tax?
2. **Controlled Experiment (`benchmarks/run_e0_vs_e2_benchmark.py`, `k = 5` trials, volatile mode, authenticated sessions, `TCP_NODELAY=1`):**
   - **Unpipelined `SET` (`32B, P=1`):** `E2` NakedKV = **`35,034 +/- 644` ops/s** (`p50 = 27.00 us`, `p99 = 39.08 us`) vs `E0` Redis = **`31,544 +/- 916` ops/s** (`p50 = 30.00 us`, `p99 = 50.21 us`).
   - **Pipelined 80/20 `GET+SET` (`32B, P=16`):** `E2` NakedKV = **`412,634 +/- 22,353` ops/s** (`p50 = 2.30 us/op`) vs `E0` Redis = **`333,198 +/- 3,762` ops/s** (`p50 = 2.89 us/op`).
   - **Memory Footprint:** `E2` NakedKV RSS = **`2,688 KiB`** vs `E0` Redis RSS = **`7,696 KiB`** (`2.86x` smaller RSS; bare-metal `nakedkv.elf` = **`150 KiB`**).
   - **OS Syscall Tax Quantification:** Direct in-process calls to `Execute_Command` (`host_engine_bench`) achieved **`1,847,063` ops/s** (`p99 <= 1,000 ns`), showing that ~98% of single-request `P=1` host latency (`~28 us` vs `~0.54 us`) is spent in POSIX socket syscalls and kernel loopback scheduling rather than SPARK database logic. Full results recorded in `experiments/E0_vs_E2_TCP_Benchmark_Results.md`.

---

## Entry 010 — TLA+ & SPARK Verification of Cross-Shard Multi-Key Atomicity, Structures, `RESP3` & Pub/Sub (2026-12-10)

1. **Problem (Sections 3, 12, 18, 20):** Extend NakedKV to full `RESP3` (`HELLO 3`), cross-shard `MSET`/`MGET`, `MULTI`/`EXEC`/`DISCARD`, Hashes/Lists/Sets/Sorted Sets (`NakedKV_Structures`), and tenant-isolated Pub/Sub (`NakedKV_PubSub`) without introducing partial cross-shard quota-exhaustion writes or unproved verification conditions.
2. **Hypothesis (H-TLA-2):** Pre-validating both unique new-key quota headroom (`Charged_Slots + Needed_New <= Quota_Slots`) and target shard free-slot availability across all shards before mutating any shard guarantees all-or-nothing cross-shard `MSET` semantics without distributed rollback locks.
3. **Verification:**
   - `verification/tla/MultiKeyTransactions.tla` passed exhaustive `TLC` model checking (`1,806,593` generated / `168,960` distinct states, `0` errors) for `QuotaNeverExceededInvariant`, `AtomicAllOrNothingBatchInvariant`, `CrossTenantTxnIsolationInvariant`, and `QueuedBeforeExecNoSideEffectInvariant`.
   - `gnatprove` proved **`2,267 / 2,267` verification conditions (`0` unproved, `0` justified, `0` `pragma Assume`)** across all **17** `SPARK_Mode => On` units (`222` subprograms/packages).
   - `tests/differential_redis_test.py` matched **`86 / 86`** `RESP2` and `RESP3` wire responses byte-for-byte against `redis-server 8.10.2`.

---

## Entry 011 — Bare-Metal Q35 PCIe MMIO Caching, UEFI VT-d Handoff & Intel `e1000` RX Ring Wakeup (2026-12-10)

1. **Problem:** Bring up a physical-class **Intel `e1000` Gigabit Ethernet (`82540EM` `0x8086:0x100E`)** MMIO DMA driver alongside ACPI `SRAT` 2-node NUMA and ACPI `DMAR` Intel VT-d IOMMU discovery on Q35 (`tools/test_baremetal_e1000_numa.py`).
2. **Findings During Bare-Metal Q35 Bring-Up:**
   - **Q35 PCI 32-bit MMIO Window (`0x8000_0000+`):** OVMF maps Q35 PCIe 32-bit BARs starting at `0x8000_0000` (`e1000` BAR0 = `0x81040000`); updated `boot/multiboot2_entry.S` so `2.0 .. 4.0 GiB` (`0x8000_0000 .. 0xFFFF_FFFF`) is mapped as Uncached MMIO (`PCD=1, PWT=1, NX=1`).
   - **Intel `e1000` `RCTL.EN` vs `RDT` Ordering & Unified ARP Dispatch:** Hardware/QEMU `e1000` RX rings only wake and flush queued frames on `REG_RDT` write when `RCTL_EN` is already enabled, and `Handle_ARP` required routing through unified `NIC_Transmit_Frame` rather than legacy `VirtIO_Net.Transmit_Frame`.
   - **Result:** 4-core Q35 + Intel `e1000` + 2-NUMA + Intel VT-d bare-metal appliance booted cleanly and passed live `RESP3`, `MSET`/`MGET`, Structures, `MULTI`/`EXEC`, Pub/Sub, Ed25519 `VERIFYUPDATE`, and `:6381` AEAD RESP3 verification in 11 seconds.

---

## Entry 012 — Empirical Multicore (`1–8` Cores, `Arch B/C/D`), `101`-Tenant Noisy-Neighbor & Memory-Churn Findings (2026-12-10)

1. **Experiments Executed (`benchmarks/run_scientific_suite.py`, `k = 5` trials, Apple M1 8 physical cores):**
   - **Multicore Architectures (`H3` Supported):** At `8` cores, `Arch_D_Sharded_Uniform` reached **`27,791,921` ops/s** (`32,687,259` ops/s at 4 P-cores, `97.2%` scaling efficiency) and `Arch_D_Sharded_Zipf99` reached **`42,489,822` ops/s**, whereas `Arch_B_Shared_Lock` collapsed from `8,481,281` ops/s (`1` core) to **`2,964,005` ops/s** (`8` cores, **`9.38x` slower than Sharded**) and `Arch_C_Dedicated_Dispatch` saturated at `8.5M–9.3M` ops/s on its single dispatcher core.
   - **Canonical `100 Normal + 1 Adversarial` Noisy-Neighbor Experiment (`H6` Supported):** Under `40x` `256B` write floods from Tenant 101, `Unisolated_Shared_FIFO` degraded victim throughput to `138,573` ops/s and victim `p99` to `8,000 ns`. **Mode A (`Mode_A_Shared_Weighted_DRR`)** throttled `4,999` adversarial excess writes, restoring victim throughput to **`6,578,947` ops/s (`47.5x` higher)** and reducing victim `p99` to **`1,000 ns` (`8.0x` lower)**; **Mode B (`Mode_B_Dedicated_Cores_Arenas`)** reached **`7,812,500` ops/s** with `p99.9 = 1,000 ns`.
   - **Memory Churn Trade-Off (`H2` Nuanced):** Fixed `344 B` universal slots eliminate heap fragmentation drift (`0.0%` vs Redis `mem_fragmentation_ratio = 7.69` on small churned datasets) and permit `O(1)` verified zeroization, at the cost of higher raw slot footprint for tiny `32 B` values (`344 B` vs `168 B` slab arena vs `136.7 B` Redis net `jemalloc` payload). Full tables recorded in `experiments/Multicore_And_MultiTenant_Experiments.md`.


---

## Entry 013 — Migrating Bare-Metal Foundation to `NakedCore` & Unlocking `ARM64` (`AArch64`) SMP Execution
- **Problem:** NakedKV originally carried 39 custom non-SPARK bare-metal infrastructure files (`runtime/`, `boot/multiboot2_entry.S`, `arch/x86_64/*`, `drivers/nakedkv_pci.*`, `drivers/nakedkv_virtio_net.*`, and an unverified custom TCP/IP state machine in `network/nakedkv_bare_net.adb`) restricted solely to `x86-64`.
- **Hypothesis (`H5` / TCB Minimization & Multi-Architecture Portability):** Rebasing NakedKV onto [`NakedCore`](https://github.com/naughtcrash/nakedcore) (`vendor/nakedcore`) can simultaneously shrink NakedKV's unverified Trusted Computing Base (by replacing custom VirtIO ring math and custom Ethernet/ARP/IPv4/ICMP/TCP processing with `NakedCore`'s `SPARK_Mode => On` `Virtio.Split_Ring` and 11-state RFC 9293 `Networking.Stack` / `TCP`) and unlock native 4-core bare-metal **`ARM64` (`aarch64-elf`)** execution with zero modifications to any of NakedKV's 17 verified database packages.
- **Experiment & Engineering Findings:**
  1. Retired 39 duplicated bare-metal files in NakedKV and imported `vendor/nakedcore/nakedcore.gpr` in `boot/nakedkv_baremetal.gpr`, retaining NakedKV's physical-class `Intel e1000` PCIe MMIO DMA driver (`arch/x86_64/nakedkv_e1000.*`, dynamically mapped via `NakedCore.Arch.X86_64.Platform.Ensure_Physical_Mapped (..., Is_MMIO => True)`) alongside `NakedCore.Drivers.Virtio.Net` (VirtIO-PCI on `x86-64` and VirtIO-MMIO on `ARM64`).
  2. Added an `8 KiB` per-connection ACK-clocked TX staging ring in `network/nakedkv_bare_net.*` over `NakedCore.Networking.TCP.Send` (`1-MSS = 1,400 B` verified unacknowledged window), preserving multi-command Redis pipelining and large `EXPORTSLOT` transfers without dropping replies on `Status_Would_Block`.
  3. Built, mechanically audited (`audit_baremetal_elf.py`: strict 3-segment `W^X`, zero OS syscalls), Ed25519-signed, and booted both **`x86-64`** (`229 KiB` ELF; `VirtIO-Net`, `Q35 + Intel e1000 + 2-NUMA + VT-d`, and 2-node M15 cluster) and **`ARM64`** (`276 KiB` ELF on 4-core `qemu-system-aarch64 -M virt -cpu cortex-a57 -smp 4` with `PSCI CPU_ON`, `VMSAv8-64 W^X + SCTLR_EL1.WXN`, `PL011` UART, `VirtIO-MMIO`, `:6379/:6380/:6381`, and `redis-cli`).
- **Outcome:** **Accepted.** All 17 NakedKV `SPARK_Mode => On` packages (`2,283 / 2,283` VCs proved) compiled completely unchanged across `x86_64-elf`, `aarch64-elf`, and native host targets while moving the TCP/IP and VirtIO split-ring state machines inside the SPARK-verified boundary.
