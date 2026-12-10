# NakedKV Mandatory Formal Verification & Model-Checking Proof Report

Per Sections 18, 19, 20, 34, and 36, this report documents the exact machine-checked proof obligations, TLA+ state-space results, verified functional properties, non-SPARK hardware TCB components, and explicitly excluded properties across Milestones `M0` – `M15`.

---

## 1. SPARK Implementation-Level Proof Summary (`gnatprove` 14.1.1)

- **Project File:** `verification/spark/nakedkv_spark.gpr` (verified against `SPARKNaCl 4.0.1` contracts via `sparknacl_extern.gpr`)
- **Provers Used:** Z3 `4.13.0`, cvc5 `1.1.2`, Alt-Ergo `2.4.0` (`--level=2`)
- **Units Analyzed:** **`17`** (**`222` out of `222`** subprograms and packages analyzed, 100% `SPARK_Mode => On`)
- **`pragma Assume` Count:** **`0`**
- **Suppressed / Justified Proof Failures (`pragma Annotate`):** **`0`**
- **Unproved Verification Conditions:** **`0`**

| Proof Category | Total Obligations | Flow Analysis | SMT Provers (Z3 / cvc5 / Alt-Ergo) | Justified | Unproved |
| :--- | :---: | :---: | :---: | :---: | :---: |
| Initialization | `480` | `480` | `0` | `0` | **`0`** |
| Non-Aliasing | `37` | `37` | `0` | `0` | **`0`** |
| Run-time Checks (bounds, overflow, range, division) | `875` | `0` | `875` (Z3 96%, cvc5 3%, Trivial 1%, Alt-Ergo 1%) | `0` | **`0`** |
| Assertions & Loop Invariants | `143` | `0` | `143` (Z3 87%, Trivial 8%, cvc5 5%, Alt-Ergo 1%) | `0` | **`0`** |
| Functional Contracts (`Pre`/`Post`/`Subprogram_Variant`) | `671` | `0` | `671` (Z3 87%, Trivial 7%, cvc5 5%, Alt-Ergo <1%) | `0` | **`0`** |
| Termination (`Always_Terminates` / `Loop_Variant`) | `61` | `59` | `2` (Z3 100%) | `0` | **`0`** |
| **Total** | **`2,267`** | **`576` (25%)** | **`1,691` (75%)** | **`0`** | **`0`** |

---

## 2. Verified Functional & Security Properties (`SPARK_Mode => On`)

1. **Abstract Mathematical Database Model (`NakedKV_Engine.Model_Lookup`):**
   - `Model_Lookup : Shard_Store × Tenant_ID × Key_Type -> Optional_Value` specifies observable database contents.
   - **`Engine_Set`, `Engine_Get`, `Engine_Exists`, `Engine_Del`, `Engine_Get_Del`:** Proves exact functional correspondence against `Model_Lookup`, lazy TTL expiration (`Is_Expired`), `Store_Well_Formed` & `Registry_Well_Formed` preservation, `Charged_Slots <= Quota_Slots`, and immediate byte-level zeroization of freed slot memory.
   - **Universal Ghost Non-Interference Theorems (`Theorem_Single_Slot_Non_Interference`, `Theorem_Cross_Tenant_Non_Interference`):** Proves $\forall (t', k') \neq (t, k), \text{Model\_Lookup}(S', t', k') = \text{Model\_Lookup}(S, t', k')$ for single-key updates/deletes, and $\forall t' \neq t, \forall k', \text{Model\_Lookup}(S', t', k') = \text{Model\_Lookup}(S, t', k')$ across evictions, `FLUSHDB`, live migration purges, and tenant deletion purges.
2. **Structured Data Types & Cross-Tenant Pub/Sub (`NakedKV_Structures`, `NakedKV_PubSub`):**
   - Proves quota-charged, zeroized-on-free multi-tenant **Hashes** (`HSET`, `HGET`, `HDEL`, `HEXISTS`, `HLEN`), **Lists** (`LPUSH`, `RPUSH`, `LPOP`, `RPOP`, `LLEN`), **Sets** (`SADD`, `SREM`, `SISMEMBER`, `SCARD`), and **Sorted Sets** (`ZADD`, `ZREM`, `ZSCORE`, `ZCARD`, `ZRANK` with lexicographical score-tie ordering), preserving `Charged_Slots <= Quota_Slots` and tenant lifecycle states across all mutations.
   - Proves tenant-isolated **Pub/Sub** (`PubSub_Subscribe`, `PubSub_Unsubscribe`, `PubSub_Publish`, `PubSub_Poll`, `PubSub_Purge_Tenant`), formally establishing that publishing, polling, or purging in Tenant $A$'s domain never delivers to or modifies any mailbox belonging to Tenant $B$ ($B \neq A$).
3. **Cross-Shard Atomic Multi-Key & Per-Connection Transactions (`NakedKV_Workers`):**
   - Proves cross-shard all-or-nothing `MSET` (pre-validating free/existing capacity and tenant quota headroom across all target shards before committing) and cross-shard `MGET`, plus bounded per-connection `MULTI`/`EXEC`/`DISCARD` command queuing without integer/buffer overflow or cross-tenant leakage.
4. **Quota, System-Reserve, Weighted DRR & Bandwidth Isolation (`NakedKV_Tenancy`, `NakedKV_Scheduler`):**
   - Proves `Charged_Slots <= Quota_Slots`, `Active_Connections <= Max_Connections`, `Net_Byte_Tokens <= Net_Byte_Burst_Cap`, `Reserved_Total = Sum_Quotas_Up_To (Tenants, 16)`, and `Reserved_Total + System_Reserve_Slots <= Total_System_Slots`.
   - Proves Shreedhar-Varghese Weighted DRR (`Schedule_Next_DRR`) selects only active tenants (`Pending >= 1`), preserves `DRR_Well_Formed` (`Pending = 0 => Deficit = 0`), and never overflows deficit counters.
5. **Cryptographic Transport, Signed Firmware Updates & RBAC (`NakedKV_Crypto`, `NakedKV_Auth`, `NakedKV_Mgmt`):**
   - Proves `Verify_Signed_Management_Request` advances `Last_Nonce` iff Ed25519 signature verification and monotonic anti-replay check succeed, zeroizing `Payload_Out` on failure.
   - Proves `Verify_Signed_Update_Manifest` accepts an Ed25519-signed SHA-256 ELF appliance update manifest iff the signature verifies against `Provider_PK` AND `Build_Seq > Installed_Seq` (strict anti-rollback protection).
   - Proves `AEAD_Seal_Record` / `AEAD_Open_Next_Record` increment directional 64-bit sequence numbers strictly on valid RFC 8439 Poly1305 authentication and zeroize plaintext buffers on failure.
   - Proves `Authorize_Customer_Request` enforces salted SHA-256 authentication, `State_Active`, `Epoch`, `Cred_Gen`, `Expires_At`, and strict RBAC separation between `Role_Tenant_Admin` and `Role_Provider_Admin`.
6. **High-Availability Fencing, Cross-Node Placement & RESP2/RESP3 (`NakedKV_Replication`, `NakedKV_Placement`, `NakedKV_RESP`, `NakedKV_Memory`, `NakedKV_Types`):**
   - Proves monotonic `Min_Fencing_Token`, deposed-primary write blocking (`not Can_Accept_Client_Write`), sequential replica log application, cross-node `-MOVED` / `-TRYAGAIN` placement preservation, disjoint zeroized 4 KiB physical page allocation, and zero-overflow streaming `RESP2`/`RESP3` parsing and encoding (`HELLO 2` / `HELLO 3`).

---

## 3. System-Level Concurrency, Lifecycle, HA & Multi-Key Verification (`TLA+` / `TLC` 2026.10.06)

| TLA+ Specification | States Generated | Distinct States | Max Depth | Verified Invariants & Temporal Properties | Result |
| :--- | :---: | :---: | :---: | :--- | :---: |
| `verification/tla/TenantIsolation.tla` | `61,931,339` | `4,654,377` | `31` | `TypeOK`, `ResourceIsolationInvariant`, `MemoryReuseIsolationInvariant`, `ResponseIsolationInvariant`, `FunctionalNonInterferenceInvariant`, `LifecycleDeletionInvariant`, Deadlock Freedom | **PASS (`0` errors)** |
| `verification/tla/ShardOwnership.tla` | `2,079,702` | `545,297` (`3,271,782` temporal) | `17` | `TypeOK`, `SingleAuthoritativeOwnerInvariant`, `BoundedQueuesInvariant`, `QueueTenantAttributionInvariant`, `ConnectionOrderingInvariant`, `ShardKeyLocalityInvariant`, `AllAdmittedEventuallyDelivered`, `MigrationsEventuallyComplete` | **PASS (`0` errors)** |
| `verification/tla/MultiKeyTransactions.tla` | `1,806,593` | `168,960` | `14` | `TypeOK`, `QuotaNeverExceededInvariant`, `AtomicAllOrNothingBatchInvariant` (no partial cross-shard `MSET` writes on quota exhaustion), `CrossTenantTxnIsolationInvariant`, `QueuedBeforeExecNoSideEffectInvariant` | **PASS (`0` errors)** |
| `verification/tla/ReplicationFailover.tla` | `5,509` | `3,581` | `11` | `TypeOK`, `NoSplitBrainInvariant` ($\le 1$ unfenced primary across partitions), `NoLostCommittedWritesInvariant` (every acknowledged write survives failover), `ReplicaConvergenceInvariant` | **PASS (`0` errors)** |

---

## 4. Non-SPARK Components, Excluded Properties & Known Limitations

1. **Non-SPARK Hardware & Transport Components (`SPARK_Mode => Off`):**
   - `boot/multiboot2_entry.S` (~477 LOC x86-64 assembly: Multiboot2 entry, 4 KiB `W^X` + 2 MiB NX/UC-MMIO page tables, unmapped NULL & stack guard pages, 64-bit GDT, SMP AP `0x8000` trampoline, ISR stubs).
   - `runtime/adainclude/*` (~300 LOC Zero-Footprint `x86_64-elf` Ada runtime + static zeroized `System.Secondary_Stack`).
   - `arch/x86_64/*` (`nakedkv_x86_io`, `nakedkv_serial`, `nakedkv_platform`: port/MMIO registers, IDT, ACPI RSDP/RSDT/XSDT/MADT/SRAT-NUMA/DMAR-VT-d parser, Local APIC `INIT-SIPI-SIPI` and cache-line worker mailboxes).
   - `drivers/*` (`nakedkv_pci`, `nakedkv_nic`, `nakedkv_e1000`, `nakedkv_virtio_net`, `nakedkv_watchdog`: PCI config space, physical Intel `8254x`/`82574L` `e1000` MMIO DMA rings, VirtIO split DMA rings, IB700 watchdog).
   - `network/*` (`nakedkv_bare_net`: Ethernet/ARP/IPv4/ICMP/TCP state machine with RTO retransmission & idle timeout sweep across `:6379`, `:6380`, and `:6381`).
2. **Excluded Properties & Limitations:**
   - **Refinement Gap:** Correspondence between TLA+ actions (`TenantIsolation.tla`, `ShardOwnership.tla`, `MultiKeyTransactions.tla`, `ReplicationFailover.tla`) and SPARK procedures is maintained via architectural traceability and differential/integration testing, not mechanically linked refinement proofs.
   - **Bare-Metal Concurrency & Hardware Boundary:** `gnatprove` verifies sequential and contract properties of all 17 SPARK packages against `SPARKNaCl 4.0.1` contracts; hardware memory-ordering (`mfence`, `lock xaddq`, `xchgb`), `W^X` PTE enforcement, and `VirtIO-Net` / `Intel e1000` DMA coherency are validated via 4-core QEMU SMP execution.
   - **Microarchitectural Side Channels:** Logical/memory non-interference and constant-time crypto primitives do not eliminate shared CPU cache timing or DRAM controller bandwidth contention across co-hosted tenants (use Mode C dedicated servers where hardware isolation is required).
   - **Physical Silicon Scope (`M11`):** Bare-metal execution is verified on emulated 4-core `x86-64` appliances (`qemu-system-x86_64` on `pc` + `VirtIO-Net` and `q35` + `Intel e1000` + 2-NUMA + Intel VT-d) on an Apple M1 (`arm64`) development host; physical x86-64 server silicon boot and physical RAPL/NIC benchmarks (`E3–E12`) follow `docs/Physical_Hardware_Deployment_M11.md`.
