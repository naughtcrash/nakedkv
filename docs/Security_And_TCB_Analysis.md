# NakedKV Threat Model, Tenant Isolation Analysis, and Trusted Computing Base (TCB)

Per Sections 9, 16, 17, 19, and 36, NakedKV makes explicit, verifiable security claims bounded by a clearly documented threat model and Trusted Computing Base.

---

## 1. Attacker & Threat Model

### In-Scope Adversaries
1. **Malicious Co-Hosted Customer Tenant (Mode A / Mode B):**
   - Possesses valid credentials for Tenant $A$ (`Role_Read_Only`, `Role_Read_Write`, or `Role_Tenant_Admin`).
   - Attempts to read, overwrite, delete, or evict records owned by Tenant $B$ ($B \neq A$) using identical key names, binary payloads, `FLUSHDB`, `DBSIZE`, or quota exhaustion.
   - Attempts to exceed Tenant $A$'s admitted memory quota or monopolize request processing via high-rate / large-payload noisy-neighbor traffic.
   - Attempts to escalate privileges from `Role_Tenant_Admin` to `Role_Provider_Admin` or continue using revoked credentials / deleted tenant lifecycle epochs.
   - Attempts to read residual memory bytes previously written by Tenant $B$ after slot reclamation, `DEL`, eviction, or tenant deletion.
2. **Unauthenticated Network Peer:**
   - Sends malformed, truncated, oversized, or fuzzed Ethernet/ARP/IPv4/TCP/RESP2 packets to port `6379` attempting buffer overflow, integer overflow, unauthenticated key access, or brute-force credential guessing.

### Explicitly Out-of-Scope / Non-Claims (Current Milestone)
1. **Microarchitectural & Timing Side Channels (Section 19):**
   - Functional non-interference (`Theorem_Cross_Tenant_Non_Interference` and `TenantIsolation.tla`) proves **logical state and memory-content isolation**, NOT absence of shared L1/L2/LLC CPU cache timing, memory-controller bandwidth contention, or speculative execution side channels (Spectre/MDS/L1TF). Customers requiring hardware address-space or physical failure-domain separation must use **Mode C (Physically Dedicated Server)** until Ring-3/page-table/IOMMU hardware separation is evaluated.
2. **Transport Encryption (M10 Roadmap):**
   - Current bare-metal TCP port `6379` implements authenticated RESP2 (`AUTH <tenant_id> <secret>`) without TLS wire encryption. Per Section 17 (*"Do not expose the early unauthenticated/unencrypted prototype to the public internet"*), `0.1.0` must only be deployed on isolated private test networks until M10 integrates a vetted TLS 1.3 library (e.g., WolfSSL / SPARKNaCl, both present in local Alire cache) and mutual-TLS management authentication.
3. **Physical Hardware & Firmware Attacks:**
   - Physical DRAM cold-boot, malicious UEFI/BIOS firmware, SMM rootkits, and unverified NIC firmware DMA attacks (pending IOMMU / VT-d table programming in M10) lie inside the hardware TCB.

---

## 2. Trusted Computing Base (TCB) Inventory

NakedKV eliminates the ~30-million-line general-purpose Linux OS kernel, systemd, container runtime, and POSIX libc from the appliance TCB.

| Component | Location | `SPARK_Mode` | Verification Method | TCB Role |
| :--- | :--- | :---: | :--- | :--- |
| Core Types & Zeroization | `tenancy/nakedkv_types.*` | **On** | `gnatprove` (Z3, cvc5, Alt-Ergo) | Canonical zero-padded keys/values, slice equality |
| Keyed SipHash-2-4 | `crypto/nakedkv_hash.*` | **On** | `gnatprove` | Collision-resistant shard & credential hashing |
| Multi-Tenancy & Quotas | `tenancy/nakedkv_tenancy.*` | **On** | `gnatprove` + `TenantIsolation.tla` | Lifecycle epochs, quota bounds, system reserve |
| RBAC & Session Auth | `auth/nakedkv_auth.*` | **On** | `gnatprove` + `TenantIsolation.tla` | Deny-by-default RBAC, domain separation, lockout |
| Logical Sharding | `sharding/nakedkv_sharding.*` | **On** | `gnatprove` + `ShardOwnership.tla` | Authoritative shard-to-core routing & migration |
| Fair Work Scheduler | `scheduler/nakedkv_scheduler.*` | **On** | `gnatprove` | Byte-weighted CPU work & token-bucket admission |
| Metrics & Billing | `metrics/nakedkv_metrics.*` | **On** | `gnatprove` | Saturating per-tenant & per-core counters |
| Page Frame Allocator | `memory/nakedkv_memory.*` | **On** | `gnatprove` | Disjoint physical page frames, no double-free |
| KV Storage Engine | `engine/nakedkv_engine.*` | **On** | `gnatprove` + Differential Redis tests | `Model_Lookup` functional proofs & slot zeroization |
| RESP2 Wire Protocol | `protocol/nakedkv_resp.*` | **On** | `gnatprove` + 2,000-case Fuzzer | Streaming parser & encoder, zero buffer overflow |
| Worker Ring Queues | `workers/nakedkv_workers.*` | **On** | `gnatprove` + `ShardOwnership.tla` | Bounded backpressure, tenant attribution, command exec |
| Provider Mgmt Plane | `management/nakedkv_mgmt.*` | **On** | `gnatprove` | Atomic tenant provisioning, rollback, deletion purge |
| Replication Fencing | `replication/nakedkv_replication.*` | **On** | `gnatprove` | Split-brain fencing token & epoch gate |
| Minimal ZFP Runtime | `runtime/adainclude/*` | Off (Trusted) | Audited (~200 LOC) + Compiler checks | `System`, `Interfaces`, panic handler, `memcpy`/`memset` |
| x86-64 Boot & SMP | `boot/*`, `arch/x86_64/*` | Off (Trusted) | QEMU 4-core SMP boot & barrier test | Multiboot2, 4GiB page tables, IDT, ACPI MADT, Local APIC |
| VirtIO-Net & TCP/IP | `drivers/*`, `network/*` | Off (Trusted) | Live bare-metal TCP & `redis-cli` tests | PCI config, VirtIO split DMA rings, ARP/IPv4/ICMP/TCP |
| Compilers & Provers | `gnat`, `gnatprove`, `z3`, `cvc5`, `tlc` | External Build TCB | Multi-prover cross-checking + empirical tests | Soundness of code generation and VC generation |
