# Scientific Experimental Design: Hypotheses H1–H7 & Configurations E0–E12

Per Sections 1, 15, 28, 29, 30, and 35, NakedKV's performance, scalability, memory-efficiency, and energy-efficiency claims are treated strictly as **falsifiable scientific hypotheses**. This document defines the controlled experimental protocol across configurations `E0`–`E12` to accept or reject each hypothesis without confounding variables.

---

## 1. Falsifiable Research Hypotheses & Acceptance/Rejection Criteria

| ID | Research Hypothesis | Controlled Comparison Pair | Primary Falsification / Acceptance Metrics |
| :--- | :--- | :--- | :--- |
| **H1** | Removing the general-purpose OS reduces computational overhead per KV operation. | `E2` (SPARK engine on Linux) vs. `E3`/`E5` (identical SPARK engine on bare metal, same core count & NIC) | Instructions/op, CPU cycles/op (`RDTSC` / PMU), kernel-vs-Ring0 time, ops/sec/core, p99 & p99.9 latency at 50% and 80% load. Reject H1 if bare metal fails to reduce cycles/op by $\ge 10\%$ at matched security & consistency. |
| **H2** | Workload-specific bounded arena/slab allocation improves memory efficiency and eliminates fragmentation drift. | `E0`/`E1` (Redis/Valkey `jemalloc`) vs. `E2`/`E5` (NakedKV static/slab arenas) under 24-hour churn & variable sizes | Total physical RAM footprint / live payload bytes, metadata overhead/key (`344 B` fixed slot vs. size-class slabs), p99 allocation latency under 95% quota occupancy. |
| **H3** | Native shared-nothing multicore execution with logical shards improves core-count scalability over shared tables. | `E3` (1 core) vs. `E4` (multicore shared table, Arch B) vs. `E5` (multicore sharded workers, Arch D/E) across 1, 2, 4, 8, 16, 32, 64 cores | Scaling efficiency $S(N) = \frac{\text{Throughput}(N)}{N \cdot \text{Throughput}(1)}$, LLC misses/op, cross-core handoff latency (`RDTSC`), false-sharing counter validation. |
| **H4** | Integrated bare-metal DMA networking reduces request-processing copy and syscall/context-switch overhead. | `E2` (Linux POSIX sockets) vs. `E9` (Linux kernel-bypass `io_uring`/DPDK) vs. `E5` (Bare-metal VirtIO/Intel NIC DMA) | Byte copies along `NIC -> DMA -> TCP -> TLS -> RESP -> Shard -> NIC`, L1d/LLC cache misses, p99.9 tail latency at matched packet rates. |
| **H5** | Formal verification (`gnatprove` + `TLC`) establishes stronger correctness guarantees and catches defects missed by testing. | Empirical defect audit during NakedKV development (`Research_Log.md` Entries 002 & 003) + mutation/fuzz testing | Defect classes mathematically eliminated (AoRTE, quota bypass, cross-tenant non-interference, split-brain shard migration) + concrete bugs caught by Z3/TLC prior to deployment. |
| **H6** | Native multi-tenancy improves hardware utilization and hosting density vs. per-tenant VM/container Redis instances. | `N` isolated Redis containers/VMs on Linux vs. `E6` (Mode A shared NakedKV) & `E7` (Mode B dedicated-core NakedKV) for $N \in \{10, 100, 1000, 10000\}$ | Idle memory overhead per tenant (`Tenant_Descriptor` < 128 B vs. container/VM OS footprint), tenant provisioning latency ($\mu$s vs. seconds), victim tenant p99 latency under 100-normal + 1-adversarial noisy-neighbor flood. |
| **H7** | The bare-metal architecture improves operations/sec, tail latency, and operations/watt (operations/joule). | `E0`/`E1` vs. `E10`/`E11` (Bare-metal NakedKV with adaptive polling + authenticated TLS) using external hardware power meter / RAPL | External wall-plug PDU/IPMI watts & Intel/AMD RAPL package+DRAM joules (reported separately from simulated estimates per Section 29), ops/joule at idle, 25%, 50%, 90% load. |

---

## 2. Experimental Configuration Matrix (`E0` – `E12`)

| Config | System Under Test | OS / Runtime | Persistence | Auth & TLS | Purpose |
| :---: | :--- | :--- | :--- | :--- | :--- |
| **E0** | Redis (latest stable) | Linux (tuned governor, THP/IRQ documented) | Disabled (`--save "" --appendonly no`) | Matched (`NOPASS` vs `AUTH`+TLS) | Industry baseline 1 |
| **E1** | Valkey (latest stable) | Linux (identical kernel & NIC tuning to E0) | Disabled | Matched | Industry baseline 2 (multithreaded I/O comparison) |
| **E2** | NakedKV SPARK Engine | Host OS (`gnat_native` `-O3 -gnatp`) | Volatile (identical) | Matched | Isolates SPARK engine efficiency from bare-metal OS removal |
| **E3** | NakedKV Bare-Metal (1 Core) | Bare-Metal `x86_64-elf` (Arch A) | Volatile | Matched | Single-core bare-metal baseline |
| **E4** | NakedKV Bare-Metal (Shared Store) | Bare-Metal SMP (Arch B) | Volatile | Matched | Measures lock/cache contention of shared hash table |
| **E5** | NakedKV Bare-Metal (Sharded) | Bare-Metal SMP (Arch C/D/E) | Volatile | Matched | Primary shared-nothing multicore evaluation |
| **E6** | NakedKV Mode A Multi-Tenant | Bare-Metal SMP (Shared workers + quotas) | Volatile | RBAC Auth (+ TLS in E11) | Multi-tenant density & fair-scheduler noisy-neighbor test |
| **E7** | NakedKV Mode B Multi-Tenant | Bare-Metal SMP (Dedicated cores & arenas) | Volatile | RBAC Auth (+ TLS in E11) | Quantifies hardware resource-dedication isolation benefit vs Mode A |
| **E8** | NakedKV NUMA-Local | Bare-Metal Dual-Socket SMP (Arch F) | Volatile | RBAC Auth | Evaluates ACPI SRAT NUMA-pinned shard & arena placement |
| **E9** | NakedKV Linux Kernel-Bypass | Linux + DPDK / `AF_XDP` | Volatile | Matched | Separates kernel-network-stack removal from full OS removal |
| **E10** | NakedKV Energy-Aware | Bare-Metal SMP + Adaptive Polling / C-states | Volatile | Matched | Evaluates ops/joule & tail-latency vs pure busy-poll |
| **E11** | NakedKV Production Security | Bare-Metal SMP + RBAC + Vetted TLS 1.3 | Volatile | Full Mutual/Server TLS | Production-equivalent appliance throughput & latency |
| **E12** | NakedKV Multi-Node HA | 2–3 Physical Bare-Metal Nodes + Replication | Replicated Volatile | Full Auth + TLS | Measures sync vs async replication overhead & failover RTO |

---

## 3. Mandatory Controls for Physical Server Execution (M11 / M12)

1. **Identical Physical Hardware:** Same server SKU, BIOS settings, CPU microcode, turbo/C-state settings recorded, ECC DRAM configuration, and physical Ethernet NIC (e.g., Intel X710 / E810 / I225).
2. **Separate Load Generators:** Client load (`memtier_benchmark` / `redis-benchmark` / custom multi-tenant generator) must run on independent physical machines over a dedicated switch, never sharing cores or loopback with the SUT.
3. **Full Core Accounting:** All cores used by NIC interrupts, polling, TLS, management, and storage must be counted in `ops/sec/core`.
4. **Statistical Rigor:** Minimum $k \ge 5$ independent runs per configuration after warm-up; report median, mean, standard deviation, min/max, `p50`, `p95`, `p99`, `p99.9`, and `max` latency without cherry-picking.
