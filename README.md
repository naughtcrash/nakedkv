# NakedKV

**Formally Verified, Bare-Metal, Multicore, Multi-Tenant In-Memory Database**  
*No OS. Just data.*

---

## Overview

**NakedKV** is a Redis-compatible (`RESP2`), formally verified, multicore, multi-tenant in-memory key-value database appliance implemented in **SPARK 2014 (Ada 2022)** and minimal **x86-64** hardware runtime code. It boots directly on x86-64 hardware (via Multiboot2 / UEFI) in 64-bit Ring-0 Long Mode **without Linux, Windows, BSD, POSIX, containers, or a required hypervisor**.

To enable scientifically valid performance and correctness comparisons (Section 4 & 28), **the exact same 13 formally verified SPARK core packages** compile verbatim for:
1. **Bare-Metal `x86_64-elf` (`boot/build/nakedkv.iso`, 81 KiB ELF64 kernel):** Direct physical/QEMU execution over 16550A Serial UART (`COM1`), PCI VirtIO-Net DMA (`10.0.2.15:6379`), custom ARP/IPv4/ICMP/TCP stack, and native Local APIC `INIT-SIPI-SIPI` multicore Application Processor (AP) workers.
2. **Host Test, Benchmark & Differential Oracle Targets (`tests/`, `benchmarks/`):** Native host execution (`Experiment E2`) verified against real `redis-server` (`Experiment E0`) and `redis-cli`.

---

## Implemented & Verified Milestones (M0 – M7 + M8/M9 Foundations)

| Milestone | Status | Concrete Deliverable & Verification Evidence |
| :--- | :---: | :--- |
| **M0 — Feasibility** | **Verified** | Audited toolchains; empirically proved FSF `gnat_x86_64_elf` 16.1.0 ships no bundled RTS; built & verified minimal Zero-Footprint `x86_64-elf` runtime (`runtime/adalib/libgnat.a`, [M0 Report](docs/M0_Toolchain_Feasibility_Report.md)). |
| **M1 — Verified Storage Engine** | **Verified** | Binary-safe SPARK KV shard engine (`engine/nakedkv_engine.*`) proven against mathematical map `Model_Lookup` (`SET`, `GET`, `DEL`, `EXISTS`, `SETNX`, `GETDEL`, `INCR`/`DECR`/`INCRBY`/`DECRBY`, `EXPIRE`/`PEXPIRE`/`TTL`/`PTTL`/`PERSIST`, `DBSIZE`, `FLUSHDB`); 27/27 differential parity checks vs `redis-server`. |
| **M2 — Bare-Metal Boot** | **Verified** | Multiboot2 header + 32-bit -> 64-bit Long Mode transition, 4 GiB 2 MiB-page identity paging (WB RAM + UC MMIO), 64-bit GDT/IDT, Multiboot2 e820 RAM discovery, CPUID + RDRAND entropy, ACPI RSDP/RSDT/XSDT/MADT discovery, verified 4 KiB page frame allocator (`memory/nakedkv_memory.*`). |
| **M3 — Bare-Metal Storage** | **Verified** | Verified SPARK database engine executing live `AUTH`, `SET`, `GET`, `CORESTATS` over bare-metal `COM1` UART (`0x3F8`). |
| **M4 — Native Networking** | **Verified** | PCI bus enumerator (`drivers/nakedkv_pci.*`), VirtIO-Net split-virtqueue DMA driver (`drivers/nakedkv_virtio_net.*`), Ethernet/ARP/IPv4/ICMP/TCP stack (`network/nakedkv_bare_net.*`), streaming zero-allocation RESP2 server on TCP port `6379` verified with concurrent sockets and `redis-cli`. |
| **M5 — Real Multicore Execution** | **Verified** | Local APIC `INIT-SIPI-SIPI` 16-bit -> 32-bit -> 64-bit AP trampoline (`0x8000`), per-core 32 KiB stacks, live hardware `LAPIC_ID` & `RDTSC` verification, simultaneous parallel barrier execution across 4 x86-64 cores (`-smp 4`). *(Note: Verified in bare-metal QEMU; M11 physical x86-64 server validation remains distinct per Section 5.)* |
| **M6 — Multicore Database** | **Verified** | Keyed SipHash-2-4 logical shard routing `(Tenant_ID, Key) -> Shard_ID -> Core_ID` (`sharding/nakedkv_sharding.*`), bounded backpressure queues (`workers/nakedkv_workers.*`), two-phase shard migration, live AP worker execution (`16,070+` ops routed across AP Cores `1..3`), and TLC-verified `ShardOwnership.tla`. |
| **M7/M8/M9 — Multi-Tenancy, Quotas & Control Plane** | **Verified** | First-class `Tenant_ID` & monotonic `Epoch_Type` (`tenancy/nakedkv_tenancy.*`), deny-by-default RBAC & domain separation (`auth/nakedkv_auth.*`), byte-weighted work & token-bucket admission (`scheduler/nakedkv_scheduler.*`), immediate memory zeroization on free/delete, atomic provider provisioning/deletion (`management/nakedkv_mgmt.*`), reference workflow (`control-plane/reference_cloud_demo.adb`), and TLC-verified `TenantIsolation.tla` (`4.65M` distinct states). |

---

## Repository Structure

```text
NakedKV/
├── boot/                 # Multiboot2 entry, 4GiB paging, SMP AP trampoline, linker.ld, kernel main
├── runtime/              # Minimal Zero-Footprint x86_64-elf Ada/SPARK runtime (libgnat.a)
├── arch/x86_64/          # Port/MMIO I/O, CPUID/RDTSC/RDRAND, 16550A UART, IDT, ACPI MADT, Local APIC SMP
├── arch/aarch64/         # ARM64 bare-metal portability specification
├── drivers/              # Bare-metal PCI enumerator & VirtIO-Net split-ring DMA driver
├── memory/               # Verified physical page-frame allocator with zeroization guarantees (SPARK)
├── network/              # Bare-metal Ethernet, ARP, IPv4, ICMP, and multi-connection TCP:6379 stack
├── crypto/               # Collision-resistant keyed SipHash-2-4 & constant-time compare (SPARK)
├── protocol/             # Streaming, fragment-safe, zero-allocation RESP2 parser & encoder (SPARK)
├── engine/               # Formally verified multi-tenant KV storage shard & Model_Lookup map (SPARK)
├── workers/              # Bounded per-core request rings & sharded command coordinator (SPARK)
├── sharding/             # Logical shard routing table & controlled two-phase migration (SPARK)
├── tenancy/              # Core types, tenant lifecycle state machine, epochs & quota ledger (SPARK)
├── auth/                 # Deny-by-default RBAC, credential rotation/revocation & lockout (SPARK)
├── scheduler/            # Byte-weighted CPU work-unit & token-bucket admission control (SPARK)
├── replication/          # Verified leadership epochs, fencing tokens & split-brain gate (SPARK)
├── management/           # Authenticated, idempotent provider appliance control-plane API (SPARK)
├── control-plane/        # Reference 14-step cloud provider provisioning workflow demo
├── metrics/              # Saturating per-tenant & per-core observability/billing counters (SPARK)
├── verification/spark/   # GNATprove project & formal verification proof artifacts
├── verification/tla/     # TLA+ system-level specs (TenantIsolation.tla, ShardOwnership.tla)
├── tests/                # 12,300+ host assertions, 5,000-op property oracle, fuzzer & Redis diff test
├── benchmarks/           # Host E2 throughput, tail-latency & noisy-neighbor benchmark harness
├── experiments/          # Recorded E2 experimental protocol, metadata & raw measurements
├── docs/                 # M0 report, ADRs, Proof Report, TCB/Threat Model, Compatibility Matrix, Research Log
└── tools/                # Reproducible RTS builder, bare-metal ISO builder, QEMU test & full CI gate
```

---

## Reproducible Build, Verification & Execution Instructions

### 1. Run All Mandatory CI Quality Gates (RTS + SPARK Proofs + Host Tests + Redis Diff + Bare-Metal Build + 4-Core QEMU)
```bash
SKIP_FULL_TLC=1 ./tools/ci_verify_all.sh
```
*(Omit `SKIP_FULL_TLC=1` to include the ~5-minute exhaustive 64-million-state TLC model check in addition to GNATprove and QEMU.)*

### 2. Run SPARK Formal Verification (`gnatprove` with Z3, cvc5, Alt-Ergo)
```bash
export MACOSX_DEPLOYMENT_TARGET=15.0
gnatprove -P verification/spark/nakedkv_spark.gpr -j4 --report=statistics
```

### 3. Run Exhaustive TLA+ System-Level Model Checking (`TLC`)
```bash
cd verification/tla
java -XX:+UseParallelGC -cp ~/Downloads/tla2tools.jar tlc2.TLC -workers 4 -cleanup TenantIsolation.tla
java -XX:+UseParallelGC -cp ~/Downloads/tla2tools.jar tlc2.TLC -workers 4 -cleanup ShardOwnership.tla
```

### 4. Build & Boot the Standalone 4-Core Bare-Metal x86-64 Appliance in QEMU
```bash
./tools/build_baremetal.sh
python3 ./tools/test_baremetal_qemu.py
```
