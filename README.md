# NakedKV

[![NakedKV 11-Gate Formal & Bare-Metal CI](https://github.com/naughtcrash/nakedkv/actions/workflows/ci.yml/badge.svg)](https://github.com/naughtcrash/nakedkv/actions/workflows/ci.yml)

**Formally Verified, Bare-Metal, Multicore, Multi-Tenant In-Memory Database**  
*No OS. Just data.*

> [!WARNING]
> **Research Prototype — Not for Production Use.**  
> NakedKV is an experimental systems and formal-verification research project. It has not undergone an external third-party security audit or physical production server burn-in (`M11`), uses volatile in-memory storage, and includes non-SPARK bare-metal hardware/driver components in its Trusted Computing Base. Do **not** deploy NakedKV in production or expose it to untrusted networks.

---

## Overview

**NakedKV** is a Redis-compatible (`RESP2` and `RESP3`), formally verified, multicore, multi-tenant, high-availability in-memory database appliance implemented in **SPARK 2014 (Ada 2022)** and minimal **x86-64** hardware runtime code. It boots directly on x86-64 hardware (via Multiboot2 / UEFI) in 64-bit Ring-0 Long Mode **without Linux, Windows, BSD, POSIX, containers, or a required hypervisor**.

To enable scientifically valid performance and correctness comparisons (Sections 4 & 28), **the exact same 17 formally verified `SPARK_Mode => On` core packages** (`2,283 / 2,283` VCs proved, `0` unproved, plus pure freestanding `SPARKNaCl 4.0.1` cryptography) compile verbatim for:
1. **Bare-Metal `x86_64-elf` (`boot/build/nakedkv.iso` & `nakedkv_node2.iso`, `202 KiB` Ed25519-signed `nakedkv.elf`):** Direct Ring-0 hardware/QEMU execution with fine-grained 4 KiB `W^X` page tables (`IA32_EFER.NXE` + `CR0.WP`), unmapped NULL & stack guard pages, ACPI `MADT` (SMP) + `SRAT` (Multi-NUMA) + `DMAR` (Intel VT-d IOMMU) discovery, IB700 hardware watchdog, 16550A Serial UART (`COM1`), physical-class **Intel `e1000` Gigabit Ethernet (`8254x`/`82574L`)** MMIO DMA + **PCI `VirtIO-Net`** DMA drivers, custom ARP/IPv4/ICMP/TCP stack (with RTO retransmission & idle timeout sweep) across **`:6379`** (`RESP2`/`RESP3`), **`:6380`** (Ed25519-Signed Cloud Management, Signed Updates, HA & Migration), and **`:6381`** (X25519 + Ed25519 + HKDF-SHA256 + RFC 8439 `ChaCha20-Poly1305` AEAD encrypted `RESP2`/`RESP3`), and native Local APIC `INIT-SIPI-SIPI` multicore Application Processor (AP) workers.
2. **Host Test, Scientific Benchmark & Differential Oracle Targets (`tests/`, `benchmarks/`):** Native host execution (`Experiment E2`, `1–8` core `Arch A–D`, `101`-tenant noisy-neighbor suite) verified byte-for-byte (`86 / 86` checks) against real `redis-server 8.10.2` (`Experiment E0`) and `redis-cli`.

---

## Milestone Status Matrix (`M0` – `M15`)

| Milestone | Status | Concrete Deliverable & Verification Evidence |
| :--- | :---: | :--- |
| **M0 — Feasibility** | **Verified** | Audited toolchains; empirically proved FSF `gnat_x86_64_elf 16.1.0` ships no bundled RTS; built & verified minimal Zero-Footprint `x86_64-elf` runtime with static zeroized secondary stack (`runtime/adalib/libgnat.a`, [M0 Report](docs/M0_Toolchain_Feasibility_Report.md)). |
| **M1 — Verified Storage & Data Structures** | **Verified** | Binary-safe SPARK KV engine (`engine/nakedkv_engine.*`), Hashes/Lists/Sets/ZSets (`engine/nakedkv_structures.*`), and tenant-isolated Pub/Sub (`engine/nakedkv_pubsub.*`) proven against `Model_Lookup` + non-interference theorems; **`86/86`** `RESP2` & `RESP3` differential parity checks vs `redis-server 8.10.2`. |
| **M2 — Bare-Metal Boot & NUMA/VT-d** | **Verified** | Multiboot2 header + 64-bit Long Mode transition, 4 GiB paging (4 KiB W^X low 8 MiB + 2 MiB NX RAM & 2–4 GiB UC MMIO), 64-bit GDT/IDT, e820 RAM map, CPUID + `RDRAND`, ACPI `MADT`/`SRAT` (multi-NUMA)/`DMAR` (Intel VT-d) discovery, verified 4 KiB page allocator (`memory/nakedkv_memory.*`). |
| **M3 — Bare-Metal Storage** | **Verified** | Verified SPARK database engine executing live `AUTH`, `SET`, `GET`, `CORESTATS`, `POWEROFF` over bare-metal `COM1` UART (`0x3F8`). |
| **M4 — Native Networking (`e1000` & `VirtIO`)** | **Verified** | PCI enumerator (`drivers/nakedkv_pci.*`), **Intel `e1000` (`8254x`/`82574L`) MMIO DMA driver** (`drivers/nakedkv_e1000.*`), **VirtIO-Net DMA driver** (`drivers/nakedkv_virtio_net.*`), ARP/IPv4/ICMP/TCP stack with RTO retransmission & connection timeout (`network/nakedkv_bare_net.*`), streaming `RESP2`/`RESP3` (`HELLO 3`) server. |
| **M5 — Real Multicore Execution** | **Verified** | Local APIC `INIT-SIPI-SIPI` AP trampoline (`0x8000`), guarded per-core stacks, live hardware `LAPIC_ID`, `NUMA` proximity domain & `RDTSC` verification across 4 simultaneous x86-64 cores (`-smp 4`). |
| **M6 — Multicore Database & Transactions** | **Verified** | Keyed SipHash-2-4 shard routing `(Tenant_ID, Key) -> Shard_ID -> Core_ID` (`sharding/nakedkv_sharding.*`), cross-shard atomic `MSET`/`MGET`, `MULTI`/`EXEC`/`DISCARD` (`workers/nakedkv_workers.*`), and TLC-verified `ShardOwnership.tla` & `MultiKeyTransactions.tla`. |
| **M7 — Native Multi-Tenancy** | **Verified** | Distinct `Tenant_ID` & monotonic `Epoch_Type` (`tenancy/nakedkv_tenancy.*`), salted SHA-256 deny-by-default RBAC & domain separation (`auth/nakedkv_auth.*`), immediate memory zeroization on free/delete, and TLC-verified `TenantIsolation.tla` (`61.9M` generated / `4.65M` distinct states). |
| **M8 — Resource Isolation** | **Verified** | Shreedhar-Varghese Weighted Deficit Round-Robin fair scheduler (`scheduler/nakedkv_scheduler.*`), byte-weighted CPU work budgets, `Max_Connections` caps, `Net_Byte_Tokens` bandwidth limits, and canonical `100 + 1` noisy-neighbor isolation verification (`8.0x` p99 tail-latency reduction). |
| **M9 — Cloud Management Plane** | **Verified** | Dedicated `:6380` provider control-plane protocol (`management/nakedkv_mgmt.*`), persisted JSON cluster controller (`control-plane/nakedkv_cloud_pilot.py`), and cold-reboot reconciliation. |
| **M10 — Security Hardening & Signed Images** | **Verified** | Vendored pure SPARK `SPARKNaCl 4.0.1` (`crypto/nakedkv_crypto.*`), Ed25519-signed `:6380` management + signed ELF update manifests with anti-rollback (`VERIFYUPDATE`, `tools/nakedkv_image_signer.adb`), X25519+Ed25519+HKDF-SHA256+ChaCha20-Poly1305 AEAD `:6381`, hardware `W^X` PTEs + guard pages, IB700 watchdog, and [TCB Analysis](docs/Security_And_TCB_Analysis.md). |
| **M11 — Physical Hardware Deployment** | **Runbook & Intel `e1000` Ready (HW-Blocked on `arm64` Host)** | Physical-class Intel `e1000` (`8254x`/`82574L`) MMIO DMA driver, signed appliance ISO, and [M11 Physical Deployment Guide](docs/Physical_Hardware_Deployment_M11.md) verified on Q35 + 2-NUMA + VT-d; physical x86-64 server silicon boot & external cable test require physical x86-64 hardware (development host is Apple M1 `arm64`). |
| **M12 — Scientific Benchmarking** | **Verified (`E0` vs `E2`, `1–8` Core `Arch A–D`, `101`-Tenant)** | `E2` vs `E0` Redis TCP (`412.6k` vs `333.2k` ops/s, `2.86x` smaller RSS — [E0 vs E2 Report](experiments/E0_vs_E2_TCP_Benchmark_Results.md)); `1–8` core `Arch D` Sharded (`32.7M` uniform / `42.5M` Zipf99 ops/s, `9.38x` over Shared Lock) & `100+1` noisy-neighbor Mode A/B evaluation ([Multicore & 101-Tenant Report](experiments/Multicore_And_MultiTenant_Experiments.md)). Physical RAPL wattage (`E3–E12`) deferred to physical x86-64 silicon. |
| **M13 — High Availability** | **Verified** | Ordered circular primary log, replica `-READONLY` gate, monotonic fencing tokens & split-brain prevention (`replication/nakedkv_replication.*`), TLC-verified `ReplicationFailover.tla`, and live 2-node bare-metal failover test. |
| **M14 — Distributed Operation** | **Verified** | Cross-node tenant partition striping (`-MOVED <node_id>`) and zero-read-downtime live tenant migration (`MIGFREEZE -> EXPORTSLOT -> IMPORTKEY -> MIGCOMPLETE` + source zeroization, `sharding/nakedkv_placement.*`). |
| **M15 — Cloud Provider Pilot** | **Verified** | Multi-customer 2-node 4-core bare-metal cluster lifecycle (`AcmeFinTech`, `BioGenomics`, `CloudScaleAI`) with encrypted AEAD workloads, attributable billing telemetry, HA failover, live migration, and cold-reboot reconciliation (`control-plane/nakedkv_cloud_pilot.py`). |

---

## Repository Structure

```text
NakedKV/
├── boot/                 # Multiboot2 W^X 4KiB+2MiB paging, guard pages, SMP AP trampoline, adaptive polling kernel
├── runtime/              # Minimal Zero-Footprint x86_64-elf Ada/SPARK runtime + zeroized secondary stack
├── arch/x86_64/          # Port/MMIO I/O, CPUID/RDTSC/RDRAND, 16550A UART, IDT, ACPI MADT/SRAT/DMAR, Local APIC SMP
├── arch/aarch64/         # ARM64 bare-metal portability specification
├── drivers/              # PCI enumerator, Intel e1000 GbE MMIO DMA, VirtIO-Net DMA, unified NIC & IB700 watchdog
├── memory/               # Verified physical page-frame allocator with zeroization guarantees (SPARK)
├── network/              # Bare-metal Ethernet, ARP, IPv4, ICMP & 3-port TCP (:6379/:6380/:6381 + RTO/timeout) stack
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
└── tools/                # RTS builder, ELF signer, bare-metal ISO builder, VirtIO & e1000/NUMA tests, 11-gate CI
```

---

## Reproducible Build, Verification & Execution Instructions

### 1. Run All 11 Mandatory CI Quality Gates
```bash
./tools/ci_verify_all.sh
```
*(Set `SKIP_FULL_TLC=1 ./tools/ci_verify_all.sh` for fast ~60s iteration that still runs `ReplicationFailover.tla` and `MultiKeyTransactions.tla`; omit `SKIP_FULL_TLC` to run all 4 exhaustive TLA+ models including the 62-million-state `TenantIsolation.tla` exploration.)*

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

### 4. Build Signed Bare-Metal ISOs & Boot VirtIO-Net, Intel `e1000`+2-NUMA+VT-d, and 2-Node Cluster
```bash
./tools/build_baremetal.sh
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
