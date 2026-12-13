# NakedKV

[![NakedKV 12-Gate Formal & Multi-Arch Bare-Metal CI](https://github.com/naughtcrash/nakedkv/actions/workflows/ci.yml/badge.svg)](https://github.com/naughtcrash/nakedkv/actions/workflows/ci.yml)

**Formally Verified, Bare-Metal, Multicore, Multi-Tenant In-Memory Database**  
*No OS. Just data.*

> [!WARNING]
> **Research Prototype — Not for Production Use.**  
> NakedKV is an experimental systems and formal-verification research project. It has not undergone an external third-party security audit or physical production server burn-in (`M11`), uses volatile in-memory storage, and includes non-SPARK bare-metal hardware/driver components in its Trusted Computing Base. Do **not** deploy NakedKV in production or expose it to untrusted networks.

---

## Overview

**NakedKV** is a Redis-compatible (`RESP2` and `RESP3`), formally verified, multicore, multi-tenant, high-availability in-memory database appliance implemented in **SPARK 2014 (Ada 2022)** on top of **[NakedCore](https://github.com/naughtcrash/nakedcore)** (`vendor/nakedcore`) — a freestanding, multi-architecture (`x86-64` and `ARM64` `aarch64`) bare-metal runtime, boot, SMP, VirtIO, and SPARK-verified TCP/IP infrastructure framework. NakedKV boots directly on hardware in `x86-64` Ring-0 Long Mode or `ARMv8-A` `EL1` **without Linux, Windows, BSD, POSIX, containers, or a required hypervisor**.

To enable scientifically valid performance and correctness comparisons (Sections 4 & 28), **the exact same 17 formally verified `SPARK_Mode => On` database packages** (`2,283 / 2,283` VCs proved, `0` unproved, plus pure freestanding `SPARKNaCl 4.0.1` cryptography) compile verbatim for:
1. **Bare-Metal `x86_64-elf` (`boot/build/nakedkv.iso` & `nakedkv_node2.iso`, `229 KiB` Ed25519-signed `nakedkv.elf` via `NakedCore`):** Direct Ring-0 execution (Multiboot2 / UEFI / PVH) with strict 4 KiB `W^X` page tables (`IA32_EFER.NXE` + `CR0.WP`), unmapped NULL & stack guard pages, ACPI `MADT` (SMP) + `SRAT` (Multi-NUMA) + `DMAR` (Intel VT-d IOMMU) discovery, IB700 hardware watchdog, 16550A Serial UART (`COM1`), physical-class **Intel `e1000` Gigabit Ethernet (`8254x`/`82574L`)** MMIO DMA + **`NakedCore` SPARK-verified `VirtIO-Net`** DMA drivers, **`NakedCore` SPARK-verified ARP/IPv4/ICMP/RFC 9293 TCP stack** across **`:6379`** (`RESP2`/`RESP3`), **`:6380`** (Ed25519-Signed Cloud Management, Signed Updates, HA & Migration), and **`:6381`** (X25519 + Ed25519 + HKDF-SHA256 + RFC 8439 `ChaCha20-Poly1305` AEAD encrypted `RESP2`/`RESP3`), and native Local APIC `INIT-SIPI-SIPI` multicore Application Processor (AP) workers.
2. **Bare-Metal `aarch64-elf` (`boot/build/aarch64/nakedkv.elf` & `nakedkv.img`, `276 KiB` Ed25519-signed `ARM64` Image via `NakedCore`):** Direct `ARMv8-A EL1` execution (`EL2 -> EL1` drop, `VMSAv8-64` 4 KiB `W^X` page tables + `SCTLR_EL1.WXN`, Flattened Device Tree CPU/RAM/VirtIO discovery, `ARM PSCI CPU_ON` 4-core SMP bring-up, `PL011` UART, and `VirtIO-MMIO` networking over the identical `NakedCore` SPARK TCP/IP stack and 17 verified `NakedKV` packages).
3. **Host Test, Scientific Benchmark & Differential Oracle Targets (`tests/`, `benchmarks/`):** Native host execution (`Experiment E2`, `1–8` core `Arch A–D`, `101`-tenant noisy-neighbor suite) verified byte-for-byte (`86 / 86` checks) against real `redis-server 8.10.2` (`Experiment E0`) and `redis-cli`.

---

## Milestone Status Matrix (`M0` – `M15` + `ARM64` via `NakedCore`)

| Milestone | Status | Concrete Deliverable & Verification Evidence |
| :--- | :---: | :--- |
| **M0 — Feasibility & `NakedCore` Runtime** | **Verified** | Built on `NakedCore` (`vendor/nakedcore`) freestanding SMP-safe Zero-Footprint runtimes for both **`x86_64-elf`** (`runtime/adalib/libgnat.a`) and **`aarch64-elf`** (`runtime_aarch64/adalib/libgnat.a`) with per-core zeroized static secondary stacks and mechanical Zero-OS ELF audits ([M0 Report](docs/M0_Toolchain_Feasibility_Report.md)). |
| **M1 — Verified Storage & Data Structures** | **Verified** | Binary-safe SPARK KV engine (`engine/nakedkv_engine.*`), Hashes/Lists/Sets/ZSets (`engine/nakedkv_structures.*`), and tenant-isolated Pub/Sub (`engine/nakedkv_pubsub.*`) proven against `Model_Lookup` + non-interference theorems; **`86/86`** `RESP2` & `RESP3` differential parity checks vs `redis-server 8.10.2`. |
| **M2 — Multi-Arch Bare-Metal Boot & `W^X`** | **Verified** | Powered by `NakedCore.Boot`: `x86-64` Multiboot2/PVH -> 64-bit Long Mode + dynamic Uncached MMIO mapping + ACPI `MADT`/`SRAT`/`DMAR`, and `ARM64` Linux-Image header -> `EL1` `VMSAv8-64` `W^X` (`SCTLR_EL1.WXN`) + FDT discovery + verified 4 KiB page allocator (`memory/nakedkv_memory.*`). |
| **M3 — Bare-Metal Storage** | **Verified** | Verified SPARK database engine executing live `AUTH`, `SET`, `GET`, `CORESTATS`, `POWEROFF` over `x86-64` `COM1` 16550A UART and `ARM64` `PL011` UART via `NakedCore.Drivers.Serial`. |
| **M4 — Native Networking (`e1000` & `VirtIO`)** | **Verified** | Unified NIC layer (`drivers/nakedkv_nic.*`) combining **Intel `e1000` (`8254x`/`82574L`) MMIO DMA** (`arch/x86_64/nakedkv_e1000.*`) and **`NakedCore.Drivers.Virtio.Net`** (SPARK-verified `Split_Ring` over `x86-64` VirtIO-PCI and `ARM64` VirtIO-MMIO) with **`NakedCore.Networking.Stack` + `TCP`** (`100% SPARK_Mode => On` ARP/IPv4/ICMP/RFC 9293 TCP) in `network/nakedkv_bare_net.*`. |
| **M5 — Real Multicore Execution (`x86-64` & `ARM64`)** | **Verified** | `NakedCore.CPU` SMP bring-up across both **`x86-64`** (Local APIC `INIT-SIPI-SIPI`, `LAPIC_ID`, `NUMA`, `RDTSC`) and **`ARM64`** (`PSCI CPU_ON` `0xC4000003`, `MPIDR_EL1`, `CNTVCT_EL0`) verified across 4 simultaneous CPU cores (`-smp 4`). |
| **M6 — Multicore Database & Transactions** | **Verified** | Keyed SipHash-2-4 shard routing `(Tenant_ID, Key) -> Shard_ID -> Core_ID` (`sharding/nakedkv_sharding.*`), cross-shard atomic `MSET`/`MGET`, `MULTI`/`EXEC`/`DISCARD` (`workers/nakedkv_workers.*`), and TLC-verified `ShardOwnership.tla` & `MultiKeyTransactions.tla`. |
| **M7 — Native Multi-Tenancy** | **Verified** | Distinct `Tenant_ID` & monotonic `Epoch_Type` (`tenancy/nakedkv_tenancy.*`), salted SHA-256 deny-by-default RBAC & domain separation (`auth/nakedkv_auth.*`), immediate memory zeroization on free/delete, and TLC-verified `TenantIsolation.tla` (`61.9M` generated / `4.65M` distinct states). |
| **M8 — Resource Isolation** | **Verified** | Shreedhar-Varghese Weighted Deficit Round-Robin fair scheduler (`scheduler/nakedkv_scheduler.*`), byte-weighted CPU work budgets, `Max_Connections` caps, `Net_Byte_Tokens` bandwidth limits, and canonical `100 + 1` noisy-neighbor isolation verification (`8.0x` p99 tail-latency reduction). |
| **M9 — Cloud Management Plane** | **Verified** | Dedicated `:6380` provider control-plane protocol (`management/nakedkv_mgmt.*`), persisted JSON cluster controller (`control-plane/nakedkv_cloud_pilot.py`), and cold-reboot reconciliation. |
| **M10 — Security Hardening & Signed Images** | **Verified** | Vendored pure SPARK `SPARKNaCl 4.0.1` (`crypto/nakedkv_crypto.*`), Ed25519-signed `:6380` management + signed `x86-64` & `ARM64` ELF update manifests with anti-rollback (`VERIFYUPDATE`, `tools/nakedkv_image_signer.adb`), X25519+Ed25519+HKDF-SHA256+ChaCha20-Poly1305 AEAD `:6381`, hardware `W^X` PTEs + guard pages, IB700 watchdog, and [TCB Analysis](docs/Security_And_TCB_Analysis.md). |
| **M11 — Physical Hardware Deployment** | **Runbook & Intel `e1000` Ready (HW-Blocked on `arm64` Laptop)** | Physical-class Intel `e1000` (`8254x`/`82574L`) MMIO DMA driver, signed `x86-64` ISOs & `ARM64` raw image, and [M11 Physical Deployment Guide](docs/Physical_Hardware_Deployment_M11.md) verified on Q35 + 2-NUMA + VT-d and `ARM64` `virt`; physical server silicon burn-in requires dedicated lab server hardware. |
| **M12 — Scientific Benchmarking** | **Verified (`E0` vs `E2`, `1–8` Core `Arch A–D`, `101`-Tenant)** | `E2` vs `E0` Redis TCP (`412.6k` vs `333.2k` ops/s, `2.86x` smaller RSS — [E0 vs E2 Report](experiments/E0_vs_E2_TCP_Benchmark_Results.md)); `1–8` core `Arch D` Sharded (`32.7M` uniform / `42.5M` Zipf99 ops/s, `9.38x` over Shared Lock) & `100+1` noisy-neighbor Mode A/B evaluation ([Multicore & 101-Tenant Report](experiments/Multicore_And_MultiTenant_Experiments.md)). Physical RAPL wattage (`E3–E12`) deferred to physical server silicon. |
| **M13 — High Availability** | **Verified** | Ordered circular primary log, replica `-READONLY` gate, monotonic fencing tokens & split-brain prevention (`replication/nakedkv_replication.*`), TLC-verified `ReplicationFailover.tla`, and live 2-node bare-metal failover test. |
| **M14 — Distributed Operation** | **Verified** | Cross-node tenant partition striping (`-MOVED <node_id>`) and zero-read-downtime live tenant migration (`MIGFREEZE -> EXPORTSLOT -> IMPORTKEY -> MIGCOMPLETE` + source zeroization, `sharding/nakedkv_placement.*`). |
| **M15 — Cloud Provider Pilot** | **Verified** | Multi-customer 2-node 4-core bare-metal cluster lifecycle (`AcmeFinTech`, `BioGenomics`, `CloudScaleAI`) with encrypted AEAD workloads, attributable billing telemetry, HA failover, live migration, and cold-reboot reconciliation (`control-plane/nakedkv_cloud_pilot.py`). |

---

## Repository Structure

```text
NakedKV/
├── vendor/nakedcore/     # NakedCore bare-metal foundation (x86-64 & ARM64 RTS, W^X boot, SMP, VirtIO, SPARK TCP/IP)
├── boot/                 # Multi-arch GPR project & portable appliance kernel entry built on NakedCore.Boot & CPU
├── arch/x86_64/          # NakedKV x86-64 hardware extensions: Intel e1000 GbE MMIO DMA, IB700 watchdog, RDRAND
├── arch/aarch64/         # NakedKV ARM64 (AArch64 EL1) hardware extensions & platform documentation
├── drivers/              # Unified NIC dispatcher (Intel e1000 + NakedCore VirtIO-Net PCI/MMIO) & HW extension spec
├── memory/               # Verified physical page-frame allocator with zeroization guarantees (SPARK)
├── network/              # Multi-port (:6379/:6380/:6381) DB/Mgmt/AEAD adapter over NakedCore.Networking.Stack & TCP
├── crypto/               # Keyed SipHash-2-4, SPARKNaCl 4.0.1 & verified Ed25519/X25519/AEAD/Signed-Update layer (SPARK)
├── protocol/             # Streaming, fragment-safe, zero-allocation RESP2 & RESP3 (HELLO 3) parser & encoder (SPARK)
├── engine/               # Verified String KV (Model_Lookup), Hashes/Lists/Sets/ZSets & Multi-Tenant Pub/Sub (SPARK)
├── workers/              # Bounded per-core rings, atomic MSET/MGET, MULTI/EXEC/DISCARD & coordinator (SPARK)
├── sharding/             # Core shard routing + cross-node placement & live migration state machine (SPARK)
├── tenancy/              # Core types, tenant lifecycle state machine, epochs, connection & byte quotas (SPARK)
├── auth/                 # Salted SHA-256 RBAC, Ed25519 provider PK pinning, rotation & session TTL (SPARK)
├── scheduler/            # Shreedhar-Varghese Weighted DRR, CPU work & network byte admission (SPARK)
├── replication/          # Circular primary log, monotonic fencing tokens & split-brain gate (SPARK)
├── management/           # Ed25519-signed remote provisioning, VERIFYUPDATE, HA failover & live migration API (SPARK)
├── control-plane/        # Reference workflow demo + 2-node bare-metal M15 cloud provider pilot controller
├── metrics/              # Saturating per-tenant & per-core observability/billing counters (SPARK)
├── verification/spark/   # GNATprove project & 17-unit formal verification config (2,283/2,283 VCs proved)
├── verification/tla/     # 4 TLA+ specs (TenantIsolation, ShardOwnership, MultiKeyTransactions, ReplicationFailover)
├── tests/                # 12,548 host assertions, signed-mgmt/AEAD CLI, fuzzer & 86/86 Redis RESP2/RESP3 diff suite
├── benchmarks/           # Direct engine, E0-vs-E2 TCP, and 1-8 core Arch A-D + 101-tenant scientific suite
├── experiments/          # E0-vs-E2 TCP report, Multicore & 101-Tenant report, and pilot control-plane JSON
├── docs/                 # M0 report, ADRs, Proof Report, TCB/Threat Model, Compatibility, M11 Guide, Research Log
└── tools/                # ELF signer, multi-arch bare-metal builder, x86-64 & ARM64 QEMU suites, 12-gate CI
```

---

## Reproducible Build, Verification & Execution Instructions

### 0. Clone with `NakedCore` Submodule
```bash
git clone --recurse-submodules https://github.com/naughtcrash/nakedkv.git
cd nakedkv
```

### 1. Run All 12 Mandatory CI Quality Gates
```bash
./tools/ci_verify_all.sh
```
*(Set `SKIP_FULL_TLC=1 ./tools/ci_verify_all.sh` for fast ~90s iteration that still runs `ReplicationFailover.tla`, `MultiKeyTransactions.tla`, and all 4 bare-metal `x86-64` & `ARM64` QEMU suites; omit `SKIP_FULL_TLC` to run all 4 exhaustive TLA+ models including the 62-million-state `TenantIsolation.tla` exploration.)*

### 2. Run 17-Unit SPARK Formal Verification (`gnatprove` with Z3, cvc5, Alt-Ergo)
```bash
export MACOSX_DEPLOYMENT_TARGET=15.0
gprbuild -P verification/spark/sparknacl_build.gpr -j0
gnatprove -P verification/spark/nakedkv_spark.gpr -j4 --report=statistics
```

### 3. Run All 4 TLA+ System-Level Model Checks (`TLC`)
```bash
cd verification/tla
java -XX:+UseParallelGC -cp ~/Downloads/tla2tools.jar tlc2.TLC -workers 4 -cleanup ReplicationFailover.tla
java -XX:+UseParallelGC -cp ~/Downloads/tla2tools.jar tlc2.TLC -workers 4 -cleanup MultiKeyTransactions.tla
java -XX:+UseParallelGC -cp ~/Downloads/tla2tools.jar tlc2.TLC -workers 4 -cleanup ShardOwnership.tla
java -XX:+UseParallelGC -cp ~/Downloads/tla2tools.jar tlc2.TLC -workers 4 -cleanup TenantIsolation.tla
```

### 4. Build Signed `x86-64` & `ARM64` Bare-Metal Images & Run All 4 Bare-Metal QEMU Suites
```bash
./tools/build_baremetal.sh
python3 ./tools/test_baremetal_aarch64.py
python3 ./tools/test_baremetal_qemu.py
python3 ./tools/test_baremetal_e1000_numa.py
python3 ./control-plane/nakedkv_cloud_pilot.py
```

### 5. Run Scientific Benchmarks (`E0` vs `E2` TCP, `1–8` Core `Arch A–D`, and `101`-Tenant Isolation)
```bash
export MACOSX_DEPLOYMENT_TARGET=15.0
gprbuild -P benchmarks/nakedkv_bench.gpr -j0
python3 ./benchmarks/run_e0_vs_e2_benchmark.py
python3 ./benchmarks/run_scientific_suite.py
```
