# Milestone M12 — Scientific Experimental Benchmark Results (`E0` vs `E2`)

## 1. Experimental Setup & Controls

- **Host Hardware:** Apple M1 (`arm64`, 8 cores, 16 GiB RAM, macOS `27.2.1`).
- **`E0` Competitor:** `Redis server v=8.10.2 sha=00000000:1 malloc=libc bits=64 build=764b3e45065a66fb` configured volatile (`--save "" --appendonly no --requirepass bench_rw`).
- **`E2` Subject:** `nakedkv_host_tcp_server` compiled with `gnat_native 14.2.1` (`-O3 -gnatp`), executing the **exact formally verified `SPARK_Mode => On` database, RESP2 parser, SHA-256 auth, SipHash-2-4 sharding, and tenant quota/accounting engine** shared verbatim with bare-metal `nakedkv.elf`.
- **Trials:** `k = 5` independent trials per workload over TCP loopback (`127.0.0.1`, `TCP_NODELAY=1`).
- **Process Resident Memory (RSS):** `E0` Redis = **`7696 KiB`** vs. `E2` NakedKV = **`2688 KiB`** (static zero-heap footprint; bare-metal `nakedkv.elf` binary = **`150 KiB`**).

## 2. Throughput and Tail Latency Comparison

| Workload | System | Mean Throughput (ops/s) | Std Dev (ops/s) | p50 (us) | p95 (us) | p99 (us) | p99.9 (us) | Max (us) |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Unpipelined SET (32B, P=1) | E0 (Redis 8.x on OS) | 31,544 | 916 | 30.00 | 37.83 | 50.21 | 111.17 | 163.58 |
| Unpipelined SET (32B, P=1) | E2 (NakedKV SPARK on OS) | 35,034 | 644 | 27.00 | 32.38 | 39.08 | 63.29 | 145.04 |
| Unpipelined GET (32B, P=1) | E0 (Redis 8.x on OS) | 31,524 | 179 | 30.83 | 35.38 | 40.33 | 54.46 | 83.62 |
| Unpipelined GET (32B, P=1) | E2 (NakedKV SPARK on OS) | 33,396 | 837 | 28.96 | 33.04 | 39.92 | 64.38 | 151.92 |
| Mixed 50/50 SET+GET (128B, P=1) | E0 (Redis 8.x on OS) | 30,455 | 1,748 | 31.54 | 38.83 | 61.17 | 110.83 | 161.21 |
| Mixed 50/50 SET+GET (128B, P=1) | E2 (NakedKV SPARK on OS) | 33,621 | 639 | 28.79 | 33.08 | 39.25 | 78.25 | 184.83 |
| Pipelined 80/20 GET+SET (32B, P=16) | E0 (Redis 8.x on OS) | 333,198 | 3,762 | 2.89 | 3.21 | 3.68 | 4.72 | 5.67 |
| Pipelined 80/20 GET+SET (32B, P=16) | E2 (NakedKV SPARK on OS) | 412,634 | 22,353 | 2.30 | 2.85 | 3.72 | 6.28 | 10.05 |

## 3. In-Process Direct Engine Baseline (OS Syscall Overhead Quantification)

- Calling `Execute_Command` directly in-process (`host_engine_bench`, eliminating POSIX socket syscalls and kernel TCP loopback context switches) achieves **1,847,063 ops/sec** (`p99 <= 1,000 ns`) on the identical verified SPARK engine, directly quantifying the OS socket/context-switch tax (~98% of unpipelined `P=1` TCP loopback latency: `~28 us` vs `< 1 us`) that NakedKV's bare-metal integrated `VirtIO-Net -> TCP -> RESP -> Shard` path targets.

## 4. Experimental Limitations & Physical Bare-Metal Scope (`E3–E12`)

- **No Fabricated Bare-Metal Numbers:** On this Apple M1 (`arm64`) development machine, bare-metal `x86-64` images execute under `qemu-system-x86_64` TCG software binary translation rather than physical `x86-64` silicon.
- Consequently, physical bare-metal throughput, hardware RAPL/wall-power (`ops/watt`), and physical NIC latency benchmarks (`E3–E12`, Milestone **M11**) must be executed on a dedicated physical `x86-64` server with a separate physical load-generator machine.
