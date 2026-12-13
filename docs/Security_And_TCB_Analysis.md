# NakedKV Threat Model, Tenant Isolation Analysis, and Trusted Computing Base (TCB)

Per Sections 9, 16, 17, 19, and 36, NakedKV makes explicit, verifiable security claims bounded by a clearly documented threat model and Trusted Computing Base.

---

## 1. Attacker & Threat Model

### In-Scope Adversaries
1. **Malicious Co-Hosted Customer Tenant (Mode A / Mode B):**
   - Possesses valid credentials for Tenant $A$ (`Role_Read_Only`, `Role_Read_Write`, or `Role_Tenant_Admin`).
   - Attempts to read, overwrite, delete, export, receive Pub/Sub messages from, or evict records/structures owned by Tenant $B$ ($B \neq A$) using identical key or channel names, `MSET`/`MGET`, `MULTI`/`EXEC`, Hashes/Lists/Sets/ZSets, `FLUSHDB`, `DBSIZE`, live migration, or quota exhaustion.
   - Attempts to exceed Tenant $A$'s admitted memory quota (including partial cross-shard `MSET` batch exhaustion), connection cap (`Max_Connections`), network bandwidth budget (`Net_Byte_Tokens`), or weighted DRR CPU work share (`Weight`).
   - Attempts to escalate privileges from `Role_Tenant_Admin` to `Role_Provider_Admin` or continue using expired sessions (`Session_TTL_Ms`), rotated/revoked credentials (`Cred_Gen`), or deleted tenant lifecycle epochs (`Epoch`).
   - Attempts to read residual memory bytes previously written by Tenant $B$ after slot/container reclamation, `DEL`, eviction, secondary-stack release, NIC RX DMA recycling, or tenant deletion.
2. **Network, Supply-Chain & Man-in-the-Middle Adversary:**
   - Sniffs, replays, or modifies packets on the management plane (`:6380`) or encrypted customer data plane (`:6381`), or attempts to install an unsigned or downgraded appliance ELF image (`VERIFYUPDATE`).
   - Mitigated by **Ed25519 signatures + strict 64-bit monotonic anti-replay nonces** on `:6380` (`Verify_Signed_Management_Request`), **Ed25519-signed SHA-256 ELF software update manifests with monotonic `Build_Seq > Installed_Seq` anti-rollback** (`Verify_Signed_Update_Manifest`, `tools/nakedkv_image_signer.adb`), and **X25519 ECDH + Ed25519 Server Identity Signature + HKDF-SHA256 + RFC 8439 `ChaCha20-Poly1305` AEAD** with directional 64-bit sequence numbers and immediate fail-closed TCP reset on Poly1305 MAC failure on `:6381`.
   - Sends malformed, truncated, oversized, or fuzzed Ethernet/ARP/IPv4/TCP/RESP2/RESP3/AEAD packets attempting buffer overflow, integer overflow, or unauthenticated key access — parsed through `NakedCore`'s `SPARK_Mode => On` Ethernet/ARP/IPv4/ICMP/RFC 9293 TCP stack (`NakedCore.Networking.Stack` & `TCP`) and NakedKV's `SPARK_Mode => On` `RESP2`/`RESP3` streaming parser.
3. **Split-Brain / Stale Primary Node:**
   - A partitioned or deposed primary node attempts to accept stale client writes or replicate stale records after failover.
   - Mitigated by formally verified monotonic `Min_Fencing_Token` and `Leadership_Epoch` gates (`NakedKV_Replication` + `ReplicationFailover.tla`).

### Explicitly Out-of-Scope / Non-Claims
1. **Microarchitectural & Timing Side Channels (Section 19):**
   - Functional non-interference (`Theorem_Cross_Tenant_Non_Interference`, `TenantIsolation.tla`, `MultiKeyTransactions.tla`) and constant-time digest comparison (`Constant_Time_Eq_32`, constant-time `SPARKNaCl` primitives) prove **logical state, memory-content, and cryptographic secret safety**, NOT absence of shared L1/L2/LLC CPU cache timing, DRAM controller bandwidth contention, or speculative execution side channels. Customers requiring hardware address-space or physical failure-domain separation must use **Mode C (Physically Dedicated Server)**.
2. **Plaintext Testing Port (`:6379`):**
   - Port `:6379` remains enabled alongside `:6381` AEAD solely for isolated private-network compatibility testing (`redis-cli`) per Section 3 (`Default data-plane port: 6379 for isolated testing; Production connections: authenticated TLS`). Production deployments must firewall `:6379` and expose only `:6381` (customer AEAD) and `:6380` (private control-plane VLAN).
3. **Physical Hardware, Firmware & Active IOMMU Page-Table Enforcement:**
   - `NakedCore` parses the ACPI `DMAR` table (`Parse_DMAR`) on `x86-64`, discovers the Intel VT-d `DRHD` hardware unit (`0xFED90000`), and safely quiesces stale pre-boot UEFI DMA remapping tables during Ring-0 handoff; full per-device IOMMU (`VT-d` / `ARM SMMUv3`) second-level DMA page tables on physical server chipsets remain part of the M11 physical hardware hardening phase.

---

## 2. Hardware Memory & Watchdog Protections (`M10` via `NakedCore`)

- **Strict Multi-Architecture Hardware `W^X` & Uncached MMIO Page Tables (`vendor/nakedcore/src/arch/{x86_64,aarch64}/`):**
  - Mechanically audited on every build by `vendor/nakedcore/tools/audit_baremetal_elf.py` (`3 PT_LOAD` segments with zero `R+W+X` overlap, zero OS syscall instructions, and valid Multiboot2/PVH or ARM64 Image headers):
    - `.boot` + `.text`: **Read-Only + Executable** (`IA32_EFER.NXE=1, CR0.WP=1, RW=0, NX=0` on `x86-64`; `AP=RO, UXN=1, PXN=0, SCTLR_EL1.WXN=1` on `ARM64`).
    - `.rodata`: **Read-Only + Non-Executable**.
    - `.data` + `.bss` + stacks + RAM: **Read-Write + Non-Executable** (`NX=1` / `PXN=1, UXN=1`).
    - MMIO BARs (such as `Intel e1000` PCIe BAR0 `0x81040000`, Local APIC, `PL011` UART, and `VirtIO-MMIO`): **Uncached / Device-nGnRnE + Non-Executable** (`Ensure_Physical_Mapped (..., Is_MMIO => True)`).
- **Unmapped Guard Pages:** Physical page `0x0000_0000` (`x86-64` NULL trap), `__bsp_guard_page` (below 256 KiB BSP stack), and `__ap_guard_page` (below AP stack arena) are unmapped.
- **Per-Core Zeroized Static Secondary Stack (`vendor/nakedcore/runtime*/adainclude/s-secsta.adb`):** Zero dynamic heap; per-CPU static slices eliminate SMP secondary-stack races, and every released frame is scrubbed to `0x00`.
- **Hardware Watchdog (`arch/x86_64/nakedkv_watchdog.*`):** IB700 watchdog (`0x443`/`0x441`) armed at boot and petted from the main appliance health loop.

---

## 3. Trusted Computing Base (TCB) Inventory

NakedKV eliminates the ~30-million-line Linux kernel, systemd, container runtime, OpenSSL C heap, and POSIX libc from the appliance TCB (`x86-64` `nakedkv.elf` = **`229 KiB`**, `ARM64` `nakedkv.elf` = **`276 KiB`**), and delegates its bare-metal runtime, VirtIO split-ring math, and RFC 9293 TCP/IP protocol engine to **`NakedCore`** (`vendor/nakedcore`).

| Component | Location | `SPARK_Mode` | Verification Method | TCB Role |
| :--- | :--- | :---: | :--- | :--- |
| Core Types & Zeroization | `tenancy/nakedkv_types.*` | **On** | `gnatprove` (`100%` proved) | Canonical zero-padded keys/values, `RESP2`/`RESP3` types |
| Keyed SipHash-2-4 | `crypto/nakedkv_hash.*` | **On** | `gnatprove` (`100%` proved) | Collision-resistant shard & partition hashing |
| Vetted Cryptographic Primitives | `crypto/sparknacl/*` | **On** | Vetted `SPARKNaCl 4.0.1` (BSD-2-Clause, zero heap) | Constant-time Ed25519, X25519, SHA-256/512, HKDF, RFC 8439 ChaCha20-Poly1305 |
| Transport, Update & Mgmt Crypto | `crypto/nakedkv_crypto.*` | **On** | `gnatprove` (`100%` proved) + tamper/rollback tests | Salted SHA-256 auth, Ed25519 mgmt & signed ELF update manifests, AEAD `:6381` |
| Multi-Tenancy & Quotas | `tenancy/nakedkv_tenancy.*` | **On** | `gnatprove` + `TenantIsolation.tla` | Lifecycle epochs, quota/connection/byte bounds, system reserve |
| RBAC & Session Auth | `auth/nakedkv_auth.*` | **On** | `gnatprove` + `TenantIsolation.tla` | Salted SHA-256 RBAC, domain separation, lockout, session TTL, `Proto_Ver` |
| Logical Core Sharding | `sharding/nakedkv_sharding.*` | **On** | `gnatprove` + `ShardOwnership.tla` | Authoritative shard-to-core routing & two-phase migration |
| Cross-Node Placement | `sharding/nakedkv_placement.*` | **On** | `gnatprove` + 2-node QEMU pilot | Cross-node partitioning (`-MOVED`) & live tenant migration (`-TRYAGAIN`) |
| Weighted DRR Scheduler | `scheduler/nakedkv_scheduler.*` | **On** | `gnatprove` + `101`-tenant noisy-neighbor bench | Shreedhar-Varghese Weighted DRR, CPU work & network byte admission |
| Metrics & Cloud Billing | `metrics/nakedkv_metrics.*` | **On** | `gnatprove` (`100%` proved) | Saturating per-tenant & per-core attributable usage counters |
| Page Frame Allocator | `memory/nakedkv_memory.*` | **On** | `gnatprove` (`100%` proved) | Disjoint physical page frames, zeroize-on-free, no double-free |
| String KV Storage Engine | `engine/nakedkv_engine.*` | **On** | `gnatprove` + `86/86` Redis differential oracle | `Model_Lookup` functional proofs & universal non-interference theorems |
| Structured Data Engine | `engine/nakedkv_structures.*` | **On** | `gnatprove` + `86/86` Redis differential oracle | Quota-charged, zeroized Hashes, Lists, Sets, and Sorted Sets |
| Multi-Tenant Pub/Sub Broker | `engine/nakedkv_pubsub.*` | **On** | `gnatprove` + cross-tenant isolation tests | Formally non-interfering `(Tenant_ID, Channel)` subscription mailboxes |
| `RESP2` / `RESP3` Protocol | `protocol/nakedkv_resp.*` | **On** | `gnatprove` + 2,000-case fuzzer + Redis diff | Streaming parser & `RESP2`/`RESP3` encoder, zero buffer/integer overflow |
| HA Replication & Fencing | `replication/nakedkv_replication.*` | **On** | `gnatprove` + `ReplicationFailover.tla` | Circular primary log, monotonic fencing tokens, split-brain prevention |
| Worker Queues & Transactions | `workers/nakedkv_workers.*` | **On** | `gnatprove` + `MultiKeyTransactions.tla` | Atomic cross-shard `MSET`/`MGET`, `MULTI`/`EXEC`/`DISCARD`, command coordinator |
| Signed Mgmt & Update Plane | `management/nakedkv_mgmt.*` | **On** | `gnatprove` + 2-node QEMU & `e1000` tests | Ed25519-verified provisioning, `VERIFYUPDATE`, HA failover, live migration |
| `NakedCore` TCP/IP & Split-Ring | `vendor/nakedcore/src/{networking,drivers/virtio}/*` | **On** | `NakedCore` `gnatprove` (`1,394 / 1,394` VCs proved) | Verified Ethernet/ARP/IPv4/ICMP/11-state RFC 9293 TCP & VirtIO `Split_Ring` |
| `NakedCore` ZFP Runtimes & Boot/SMP | `vendor/nakedcore/{runtime*,src/arch,src/boot,src/cpu}` | Off (Trusted) | ELF Zero-OS audit + 4-core `x86-64` & `ARM64` QEMU suites | Per-core zeroized sec-stack, `x86-64` & `ARM64` `W^X` boot, ACPI/FDT, APIC/PSCI SMP |
| Intel `e1000` & Multi-Port Net Glue | `arch/*`, `drivers/*`, `network/*` | Off (Trusted) | Live `e1000` & `VirtIO` (`x86-64` & `ARM64`) `:6379/:6380/:6381` suites | Intel `8254x`/`82574L` MMIO DMA, IB700 watchdog, ACK-clocked `:6379/:6380/:6381` glue |
