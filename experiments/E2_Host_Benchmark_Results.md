# Experiment E2 — Host-Compiled SPARK Engine Baseline & Noisy-Neighbor Measurements

Per Sections 28, 29, 30, and 35, this file records the exact hardware, toolchain flags, memory footprint, and empirical measurements from running NakedKV's hardware-independent SPARK database engine on the development host (`Experiment E2`), alongside differential validation against `redis-server` (`Experiment E0`).

---

## 1. Experimental Environment & Reproducibility Metadata

- **Date:** 2026-12-09
- **Host Hardware:** Apple M1 (`arm64`), 8 cores, 16 GiB physical RAM (`17,179,869,184` bytes)
- **Host OS:** macOS 27.2.1 (`Darwin Kernel Version 27.2.0`)
- **Ada/SPARK Compiler:** `gnat_native` 14.2.1 via `gprbuild` 26.0.1
- **Benchmark Compiler Flags (`benchmarks/nakedkv_bench.gpr`):** `-gnat2022 -gnatwJ -O3 -gnatp` (`MACOSX_DEPLOYMENT_TARGET=15.0`)
- **Executable:** `benchmarks/bin/host_engine_bench`

### Important Scientific Limitation (Section 28 & 35)
- Because the development machine is an `arm64` host whereas the bare-metal appliance target (`boot/build/nakedkv.iso`) is `x86-64` running under `qemu-system-x86_64` TCG software instruction emulation, **timings inside QEMU TCG must NOT be compared against native `arm64` Redis or host binaries**.
- Direct bare-metal vs. Linux OS throughput, tail-latency, and operations-per-watt experiments (`E0`/`E1`/`E2` vs. `E3`–`E12`) require identical physical `x86-64` server hardware (Milestone M11/M12).

---

## 2. Measured Static Memory Footprint

| Structure | Measured Size | Notes |
| :--- | :--- | :--- |
| `Slot_Entry` (`Occupied`, `Owner`, `Expire_At`, `64B Key`, `256B Val`) | `2,752` bits (`344` bytes) | Zero heap allocator metadata fragmentation; 24 bytes per-slot overhead beyond 320B max key+value payload |
| `NakedKV_Instance` (16 tenants, 16 logical shards × 64 slots, 16 core queues, RBAC, metrics) | `548,944` bytes (`~536.1 KiB`) | Complete multi-tenant sharded database state statically bounded in `.bss` |
| Standalone Bare-Metal Appliance ELF (`boot/build/nakedkv.elf`) | `81 KiB` (`.text` + `.rodata` + `.data`) | Includes Multiboot2 boot, SMP AP trampoline, IDT, ACPI MADT, PCI, VirtIO-Net, ARP/IPv4/ICMP/TCP, RESP2, and verified SPARK KV engine |

---

## 3. E2 In-Memory Execution & Noisy-Neighbor Contention Results

Workload: Pre-parsed RESP2 `SET bench:key:01 <32B>` and `GET bench:key:01`, 16 logical shards, full RBAC session + epoch validation + SipHash-2-4 shard routing + work-unit admission + metrics accounting enabled on every operation.

### Run A: Single-Tenant 50% SET / 50% GET (`N = 10,000` operations)
- **Sustained Throughput:** `1,994,416 ops/sec` (~`501 ns/op` mean wall-clock including `Ada.Real_Time.Clock` timestamps around every individual operation)
- **Latency Percentiles (1,000 ns host clock resolution):**
  - `p50`: `< 1,000 ns` (`0 ns` delta at `1 us` clock tick)
  - `p95`: `1,000 ns`
  - `p99`: `1,000 ns`
  - `p99.9`: `1,000 ns`

### Run B: Multi-Tenant Noisy-Neighbor Contention (`N = 10,000` victim GETs against 2:1 adversarial flood)
- **Setup:** Adversarial Tenant 2 (`Rate_Burst_Cap = 500`) attempts `20,000` write requests interleaved 2:1 with Normal Tenant 1's `10,000` `GET` requests.
- **Observed Isolation:**
  - Adversarial Tenant 2 throttled after exhausting its 500-token burst (`19,500` requests deterministically rejected by `NakedKV_Scheduler.Try_Admit_Work`).
  - Normal Tenant 1 experienced **zero rejected requests**, **zero evicted keys**, and **identical tail latency** (`p50 < 1,000 ns`, `p99 = 1,000 ns`, `p99.9 = 1,000 ns`).
