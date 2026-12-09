# NakedKV Threat Model, Tenant Isolation Analysis, and Trusted Computing Base (TCB)

Per Sections 9, 16, 17, 19, and 36, NakedKV makes explicit, verifiable security claims bounded by a clearly documented threat model and Trusted Computing Base.

---

## 1. Attacker & Threat Model

### In-Scope Adversaries
1. **Malicious Co-Hosted Customer Tenant (Mode A / Mode B):**
   - Possesses valid credentials for Tenant $A$ (`Role_Read_Only`, `Role_Read_Write`, or `Role_Tenant_Admin`).
   - Attempts to read, overwrite, delete, export, or evict records owned by Tenant $B$ ($B \neq A$) using identical key names, binary payloads, `FLUSHDB`, `DBSIZE`, live migration, or quota exhaustion.
   - Attempts to exceed Tenant $A$'s admitted memory quota, connection cap (`Max_Connections`), network bandwidth budget (`Net_Byte_Tokens`), or weighted DRR CPU work share (`Weight`).
   - Attempts to escalate privileges from `Role_Tenant_Admin` to `Role_Provider_Admin` or continue using expired sessions (`Session_TTL_Ms`), rotated/revoked credentials (`Cred_Gen`), or deleted tenant lifecycle epochs (`Epoch`).
   - Attempts to read residual memory bytes previously written by Tenant $B$ after slot reclamation, `DEL`, eviction, secondary-stack release, or tenant deletion.
2. **Network & Man-in-the-Middle Adversary:**
   - Sniffs, replays, or modifies packets on the management plane (`:6380`) or encrypted customer data plane (`:6381`).
   - Mitigated by **Ed25519 signatures + strict 64-bit monotonic anti-replay nonces** on `:6380` (`Verify_Signed_Management_Request`), and **X25519 ECDH + Ed25519 Server Identity Signature + HKDF-SHA256 + RFC 8439 `ChaCha20-Poly1305` AEAD** with directional 64-bit sequence numbers and immediate fail-closed TCP reset on Poly1305 MAC failure on `:6381`.
   - Sends malformed, truncated, oversized, or fuzzed Ethernet/ARP/IPv4/TCP/RESP2/AEAD packets attempting buffer overflow, integer overflow, or unauthenticated key access.
3. **Split-Brain / Stale Primary Node:**
   - A partitioned or deposed primary node attempts to accept stale client writes or replicate stale records after failover.
   - Mitigated by formally verified monotonic `Min_Fencing_Token` and `Leadership_Epoch` gates (`NakedKV_Replication` + `ReplicationFailover.tla`).

### Explicitly Out-of-Scope / Non-Claims
1. **Microarchitectural & Timing Side Channels (Section 19):**
   - Functional non-interference (`Theorem_Cross_Tenant_Non_Interference` and `TenantIsolation.tla`) and constant-time digest comparison (`Constant_Time_Eq_32`, constant-time `SPARKNaCl` primitives) prove **logical state, memory-content, and cryptographic secret safety**, NOT absence of shared L1/L2/LLC CPU cache timing, DRAM controller bandwidth contention, or speculative execution side channels. Customers requiring hardware address-space or physical failure-domain separation must use **Mode C (Physically Dedicated Server)**.
2. **Plaintext Testing Port (`:6379`):**
   - Port `:6379` remains enabled alongside `:6381` AEAD solely for isolated private-network compatibility testing (`redis-cli`) per Section 3 (`Default data-plane port: 6379 for isolated testing; Production connections: authenticated TLS`). Production deployments must firewall `:6379` and expose only `:6381` (customer AEAD) and `:6380` (private control-plane VLAN).
3. **Physical Hardware, Firmware & IOMMU DMA Remapping:**
   - Physical DRAM cold-boot, malicious UEFI/SMM firmware, and rogue PCIe NIC DMA (pending chipset-specific VT-d / AMD-Vi IOMMU DMAR table programming on physical hardware in M11) reside inside the hardware TCB.

---

## 2. Hardware Memory & Watchdog Protections (`M10`)

- **Strict Hardware `W^X` Page Tables (`boot/multiboot2_entry.S`, `boot/linker.ld`):**
  - Fine-grained 4 KiB PTEs (`boot_pt0..3`) with `IA32_EFER.NXE = 1` and `CR0.WP = 1`:
    - `.boot` + `.text` (`0x100000 .. __rx_end`): **Read-Only + Executable (`RW=0, NX=0`)** — immutable even from Ring 0.
    - `.rodata` (`__ro_start .. __ro_end`): **Read-Only + Non-Executable (`RW=0, NX=1`)**.
    - `.data` + `.bss` + stacks (`__rw_start .. __rw_end`) + upper RAM/MMIO: **Read-Write + Non-Executable (`RW=1, NX=1`)**.
- **Unmapped Guard Pages:** Physical page `0x0000_0000` (NULL dereference trap), `__bsp_guard_page` (below 256 KiB BSP stack), and `__ap_guard_page` (below AP stack arena) are unmapped (`Present = 0`).
- **Zeroized Static Secondary Stack (`runtime/adainclude/s-secsta.adb`):** Zero dynamic heap; every released temporary secondary-stack frame is scrubbed to `0x00`.
- **Hardware Watchdog (`drivers/nakedkv_watchdog.*`):** IB700 watchdog (`0x443`/`0x441`) armed at boot and petted from the main appliance health loop.

---

## 3. Trusted Computing Base (TCB) Inventory

NakedKV eliminates the ~30-million-line Linux kernel, systemd, container runtime, OpenSSL C heap, and POSIX libc from the appliance TCB (`nakedkv.elf` = **`150 KiB`** total).

| Component | Location | `SPARK_Mode` | Verification Method | TCB Role |
| :--- | :--- | :---: | :--- | :--- |
| Core Types & Zeroization | `tenancy/nakedkv_types.*` | **On** | `gnatprove` (`100%` proved) | Canonical zero-padded keys/values, slice equality |
| Keyed SipHash-2-4 | `crypto/nakedkv_hash.*` | **On** | `gnatprove` (`100%` proved) | Collision-resistant shard & partition hashing |
| Vetted Cryptographic Primitives | `crypto/sparknacl/*` | **On** | Vetted `SPARKNaCl 4.0.1` (BSD-2-Clause, zero heap) | Constant-time Ed25519, X25519, SHA-256/512, HKDF, RFC 8439 ChaCha20-Poly1305 |
| Transport & Mgmt Crypto | `crypto/nakedkv_crypto.*` | **On** | `gnatprove` (`100%` proved) + tamper/replay tests | Salted SHA-256 auth, Ed25519 frame signing/anti-replay, AEAD handshake & record layer |
| Multi-Tenancy & Quotas | `tenancy/nakedkv_tenancy.*` | **On** | `gnatprove` + `TenantIsolation.tla` | Lifecycle epochs, quota/connection/byte bounds, system reserve |
| RBAC & Session Auth | `auth/nakedkv_auth.*` | **On** | `gnatprove` + `TenantIsolation.tla` | Salted SHA-256 RBAC, domain separation, lockout, session TTL |
| Logical Core Sharding | `sharding/nakedkv_sharding.*` | **On** | `gnatprove` + `ShardOwnership.tla` | Authoritative shard-to-core routing & two-phase migration |
| Cross-Node Placement | `sharding/nakedkv_placement.*` | **On** | `gnatprove` + 2-node QEMU pilot | Cross-node partitioning (`-MOVED`) & live tenant migration (`-TRYAGAIN`) |
| Weighted DRR Scheduler | `scheduler/nakedkv_scheduler.*` | **On** | `gnatprove` + fairness unit tests | Shreedhar-Varghese Weighted DRR, CPU work & network byte admission |
| Metrics & Cloud Billing | `metrics/nakedkv_metrics.*` | **On** | `gnatprove` (`100%` proved) | Saturating per-tenant & per-core attributable usage counters |
| Page Frame Allocator | `memory/nakedkv_memory.*` | **On** | `gnatprove` (`100%` proved) | Disjoint physical page frames, zeroize-on-free, no double-free |
| KV Storage Engine | `engine/nakedkv_engine.*` | **On** | `gnatprove` + Redis differential oracle | `Model_Lookup` functional proofs & universal non-interference theorems |
| RESP2 Wire Protocol | `protocol/nakedkv_resp.*` | **On** | `gnatprove` + 2,000-case fuzzer | Streaming parser & encoder, zero buffer/integer overflow |
| HA Replication & Fencing | `replication/nakedkv_replication.*` | **On** | `gnatprove` + `ReplicationFailover.tla` | Circular primary log, monotonic fencing tokens, split-brain prevention |
| Worker Ring Queues | `workers/nakedkv_workers.*` | **On** | `gnatprove` + `ShardOwnership.tla` | Bounded backpressure, tenant attribution, command coordinator |
| Signed Mgmt Plane | `management/nakedkv_mgmt.*` | **On** | `gnatprove` + 2-node QEMU pilot | Ed25519-verified remote provisioning, HA failover, live migration |
| Minimal ZFP Runtime | `runtime/adainclude/*` | Off (Trusted) | Audited (~300 LOC) + zeroized sec-stack | `System`, `Parameters`, static zeroized `Secondary_Stack`, `memcpy`/`memset` |
| x86-64 W^X Boot & SMP | `boot/*`, `arch/x86_64/*` | Off (Trusted) | 4-core QEMU SMP + W^X page-table tests | Multiboot2, 4 KiB W^X PTEs, guard pages, IDT, ACPI MADT, Local APIC |
| VirtIO-Net, Watchdog & TCP | `drivers/*`, `network/*` | Off (Trusted) | Single & 2-node QEMU `:6379/:6380/:6381` tests | PCI, VirtIO DMA rings, IB700 watchdog, ARP/IPv4/ICMP/TCP |
