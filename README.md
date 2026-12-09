# NakedKV

**Formally Verified, Bare-Metal, Multicore, Multi-Tenant In-Memory Database**  
*No OS. Just data.*

---

## Overview

**NakedKV** is a Redis-compatible (`RESP2`), formally verified, multicore, multi-tenant, high-availability in-memory key-value database appliance implemented in **SPARK 2014 (Ada 2022)** and minimal **x86-64** hardware runtime code. It boots directly on x86-64 hardware (via Multiboot2 / UEFI) in 64-bit Ring-0 Long Mode **without Linux, Windows, BSD, POSIX, containers, or a required hypervisor**.

To enable scientifically valid performance and correctness comparisons (Sections 4 & 28), **the exact same 15 formally verified `SPARK_Mode => On` core packages** (plus pure freestanding `SPARKNaCl 4.0.1` cryptography) compile verbatim for:
1. **Bare-Metal `x86_64-elf` (`boot/build/nakedkv.iso` & `nakedkv_node2.iso`, `150 KiB` `nakedkv.elf`):** Direct Ring-0 hardware/QEMU execution with fine-grained 4 KiB `W^X` page tables (`IA32_EFER.NXE` + `CR0.WP`), unmapped NULL & stack guard pages, IB700 hardware watchdog, 16550A Serial UART (`COM1`), PCI VirtIO-Net DMA, custom ARP/IPv4/ICMP/TCP stack across **`:6379`** (RESP2), **`:6380`** (Ed25519-Signed Cloud Management/HA/Migration), and **`:6381`** (X25519 + Ed25519 + HKDF-SHA256 + RFC 8439 `ChaCha20-Poly1305` AEAD encrypted RESP2), and native Local APIC `INIT-SIPI-SIPI` multicore Application Processor (AP) workers.
2. **Host Test, Benchmark & Differential Oracle Targets (`tests/`, `benchmarks/`):** Native host execution (`Experiment E2`) verified against real `redis-server` (`Experiment E0`) and `redis-cli`.

---

## Milestone Status Matrix (`M0` – `M15`)

| Milestone | Status | Concrete Deliverable & Verification Evidence |
| :--- | :---: | :--- |
| **M0 — Feasibility** | **Verified** | Audited toolchains; empirically proved FSF `gnat_x86_64_elf 16.1.0` ships no bundled RTS; built & verified minimal Zero-Footprint `x86_64-elf` runtime with static zeroized secondary stack (`runtime/adalib/libgnat.a`, [M0 Report](docs/M0_Toolchain_Feasibility_Report.md)). |
| **M1 — Verified Storage Engine** | **Verified** | Binary-safe SPARK KV shard engine (`engine/nakedkv_engine.*`) proven against mathematical map `Model_Lookup` + universal ghost non-interference theorems; `27/27` differential parity checks vs `redis-server`. |
| **M2 — Bare-Metal Boot** | **Verified** | Multiboot2 header + 64-bit Long Mode transition, 4 GiB paging (4 KiB W^X low 8 MiB + 2 MiB NX RAM/UC MMIO), 64-bit GDT/IDT, e820 RAM map discovery, CPUID + dynamic `RDRAND` entropy, ACPI RSDP/RSDT/XSDT/MADT discovery, verified 4 KiB page frame allocator (`memory/nakedkv_memory.*`). |
| **M3 — Bare-Metal Storage** | **Verified** | Verified SPARK database engine executing live `AUTH`, `SET`, `GET`, `CORESTATS`, `POWEROFF` over bare-metal `COM1` UART (`0x3F8`). |
| **M4 — Native Networking** | **Verified** | PCI enumerator (`drivers/nakedkv_pci.*`), VirtIO-Net split-virtqueue DMA driver (`drivers/nakedkv_virtio_net.*`), Ethernet/ARP/IPv4/ICMP/TCP stack (`network/nakedkv_bare_net.*`), streaming zero-allocation RESP2 server verified with concurrent sockets and `redis-cli`. |
| **M5 — Real Multicore Execution** | **Verified** | Local APIC `INIT-SIPI-SIPI` AP trampoline (`0x8000`), guarded per-core stacks, live hardware `LAPIC_ID` & `RDTSC` verification, simultaneous parallel barrier execution across 4 x86-64 cores (`-smp 4`). |
| **M6 — Multicore Database** | **Verified** | Keyed SipHash-2-4 logical shard routing `(Tenant_ID, Key) -> Shard_ID -> Core_ID` (`sharding/nakedkv_sharding.*`), bounded backpressure queues (`workers/nakedkv_workers.*`), two-phase shard migration, live AP worker execution, and TLC-verified `ShardOwnership.tla`. |
| **M7 — Native Multi-Tenancy** | **Verified** | Distinct `Tenant_ID` & monotonic `Epoch_Type` (`tenancy/nakedkv_tenancy.*`), salted SHA-256 deny-by-default RBAC & domain separation (`auth/nakedkv_auth.*`), immediate memory zeroization on free/delete, and TLC-verified `TenantIsolation.tla` (`61.9M` generated / `4.65M` distinct states). |
| **M8 — Resource Isolation** | **Verified** | Shreedhar-Varghese Weighted Deficit Round-Robin fair scheduler (`scheduler/nakedkv_scheduler.*`), byte-weighted CPU work budgets, `Max_Connections` caps, `Net_Byte_Tokens` bandwidth limits, and noisy-neighbor isolation tests. |
| **M9 — Cloud Management Plane** | **Verified** | Dedicated `:6380` provider control-plane protocol (`management/nakedkv_mgmt.*`), persisted JSON cluster controller (`control-plane/nakedkv_cloud_pilot.py`), and cold-reboot reconciliation. |
| **M10 — Security Hardening** | **Verified** | Vendored pure SPARK `SPARKNaCl 4.0.1` (`crypto/nakedkv_crypto.*`), Ed25519-signed `:6380` management with monotonic anti-replay, X25519+Ed25519+HKDF-SHA256+ChaCha20-Poly1305 AEAD `:6381`, session TTLs, hardware 4 KiB `W^X` PTEs + guard pages, IB700 watchdog, and [TCB Analysis](docs/Security_And_TCB_Analysis.md). |
| **M11 — Physical Hardware Deployment** | **Runbook Ready (HW-Blocked on `arm64` Host)** | Bootable x86-64 appliance ISO & [M11 Physical Deployment Guide](docs/Physical_Hardware_Deployment_M11.md) prepared; physical x86-64 server silicon boot & external physical NIC cable test require physical x86-64 hardware (development host is Apple M1 `arm64`). |
| **M12 — Scientific Benchmarking** | **Verified (`E0` vs `E2` Host TCP)** | Controlled `k = 5` trial TCP loopback comparison vs `redis-server 8.10.2` (`E2` NakedKV: `412,634` ops/s pipelined vs `E0` Redis: `333,198` ops/s; `2,688 KiB` vs `7,696 KiB` RSS; `1.85M` ops/s direct in-process — [M12 Report](experiments/E0_vs_E2_TCP_Benchmark_Results.md)). Physical bare-metal `E3–E12` power/NIC tests deferred to physical x86-64 server. |
| **M13 — High Availability** | **Verified** | Ordered circular primary log, replica `-READONLY` gate, monotonic fencing tokens & split-brain prevention (`replication/nakedkv_replication.*`), TLC-verified `ReplicationFailover.tla`, and live 2-node bare-metal failover test. |
| **M14 — Distributed Operation** | **Verified** | Cross-node tenant partition striping (`-MOVED <node_id>`) and zero-read-downtime live tenant migration (`MIGFREEZE -> EXPORTSLOT -> IMPORTKEY -> MIGCOMPLETE` + source zeroization, `sharding/nakedkv_placement.*`). |
| **M15 — Cloud Provider Pilot** | **Verified** | Multi-customer 2-node 4-core bare-metal cluster lifecycle (`AcmeFinTech`, `BioGenomics`, `CloudScaleAI`) with encrypted AEAD workloads, attributable billing telemetry, HA failover, live migration, and cold-reboot reconciliation (`control-plane/nakedkv_cloud_pilot.py`). |

---

## Repository Structure

```text
NakedKV/
├── boot/                 # Multiboot2 W^X 4KiB+2MiB paging, guard pages, SMP AP trampoline, kernel main
├── runtime/              # Minimal Zero-Footprint x86_64-elf Ada/SPARK runtime + zeroized secondary stack
├── arch/x86_64/          # Port/MMIO I/O, CPUID/RDTSC/RDRAND, 16550A UART, IDT, ACPI MADT, Local APIC SMP
├── arch/aarch64/         # ARM64 bare-metal portability specification
├── drivers/              # Bare-metal PCI enumerator, VirtIO-Net DMA driver & IB700 hardware watchdog
├── memory/               # Verified physical page-frame allocator with zeroization guarantees (SPARK)
├── network/              # Bare-metal Ethernet, ARP, IPv4, ICMP & 3-port TCP (:6379/:6380/:6381) stack
├── crypto/               # Keyed SipHash-2-4, SPARKNaCl 4.0.1 & verified Ed25519/X25519/AEAD layer (SPARK)
├── protocol/             # Streaming, fragment-safe, zero-allocation RESP2 parser & encoder (SPARK)
├── engine/               # Formally verified multi-tenant KV storage shard & Model_Lookup map (SPARK)
├── workers/              # Bounded per-core request rings & sharded/replicated/distributed coordinator (SPARK)
├── sharding/             # Core shard routing + cross-node placement & live migration state machine (SPARK)
├── tenancy/              # Core types, tenant lifecycle state machine, epochs, connection & byte quotas (SPARK)
├── auth/                 # Salted SHA-256 RBAC, Ed25519 provider PK pinning, rotation & session TTL (SPARK)
├── scheduler/            # Shreedhar-Varghese Weighted DRR, CPU work & network byte admission (SPARK)
├── replication/          # Circular primary log, monotonic fencing tokens & split-brain gate (SPARK)
├── management/           # Ed25519-signed remote provisioning, HA failover & live migration API (SPARK)
├── control-plane/        # Reference workflow demo + 2-node bare-metal M15 cloud provider pilot controller
├── metrics/              # Saturating per-tenant & per-core observability/billing counters (SPARK)
├── verification/spark/   # GNATprove project & 15-unit formal verification configuration (0 unproved VCs)
├── verification/tla/     # TLA+ specs (TenantIsolation.tla, ShardOwnership.tla, ReplicationFailover.tla)
├── tests/                # 12,509 host assertions, signed-mgmt/AEAD CLI, fuzzer & Redis differential suite
├── benchmarks/           # Direct engine & E0-vs-E2 controlled TCP benchmark servers and runner
├── experiments/          # Reproducible E0-vs-E2 TCP benchmark report & persisted pilot control-plane JSON
├── docs/                 # M0 report, ADRs, Proof Report, TCB/Threat Model, Compatibility, M11 Guide, Log
└── tools/                # Reproducible RTS builder, bare-metal ISO builder, QEMU test & 9-gate CI pipeline
```

---

## Reproducible Build, Verification & Execution Instructions

### 1. Run All 9 Mandatory CI Quality Gates
```bash
SKIP_FULL_TLC=1 ./tools/ci_verify_all.sh
```
*(Runs `ReplicationFailover.tla` automatically; omit `SKIP_FULL_TLC=1` to also run the ~5-minute 64-million-state exhaustive `TenantIsolation.tla` and `ShardOwnership.tla` TLC checks.)*

### 2. Run 15-Unit SPARK Formal Verification (`gnatprove` with Z3, cvc5, Alt-Ergo)
```bash
export MACOSX_DEPLOYMENT_TARGET=15.0
gprbuild -P verification/spark/sparknacl_build.gpr -j0
gnatprove -P verification/spark/nakedkv_spark.gpr -j4 --report=statistics
```

### 3. Run TLA+ System-Level Model Checking (`TLC`)
```bash
cd verification/tla
java -XX:+UseParallelGC -cp ~/Downloads/tla2tools.jar tlc2.TLC -workers 4 -cleanup ReplicationFailover.tla
java -XX:+UseParallelGC -cp ~/Downloads/tla2tools.jar tlc2.TLC -workers 4 -cleanup TenantIsolation.tla
java -XX:+UseParallelGC -cp ~/Downloads/tla2tools.jar tlc2.TLC -workers 4 -cleanup ShardOwnership.tla
```

### 4. Build & Boot Single-Node and Two-Node 4-Core Bare-Metal Clusters in QEMU
```bash
./tools/build_baremetal.sh
python3 ./tools/test_baremetal_qemu.py
python3 ./control-plane/nakedkv_cloud_pilot.py
```

### 5. Run Milestone M12 Controlled `E0` (Redis) vs `E2` (NakedKV) TCP Benchmark
```bash
export MACOSX_DEPLOYMENT_TARGET=15.0
gprbuild -P benchmarks/nakedkv_bench.gpr -j0
python3 ./benchmarks/run_e0_vs_e2_benchmark.py
```
