# NakedKV Mandatory Formal Verification & Model-Checking Proof Report

Per Sections 18, 19, 20, 34, and 36, this report documents the exact machine-checked proof obligations, TLA+ state-space results, verified functional properties, non-SPARK hardware TCB components, and explicitly excluded properties across Milestones `M0` – `M15`.

---

## 1. SPARK Implementation-Level Proof Summary (`gnatprove` 14.1.1)

- **Project File:** `verification/spark/nakedkv_spark.gpr` (verified against `SPARKNaCl 4.0.1` contracts via `sparknacl_extern.gpr`)
- **Provers Used:** Z3 `4.13.0`, cvc5 `1.1.2`, Alt-Ergo `2.4.0` (`--level=2`)
- **Units Analyzed:** **`15`** (**`173` out of `173`** subprograms and packages analyzed, 100% `SPARK_Mode => On`)
- **`pragma Assume` Count:** **`0`**
- **Suppressed / Justified Proof Failures (`pragma Annotate`):** **`0`**
- **Unproved Verification Conditions:** **`0`**

| Proof Category | Total Obligations | Flow Analysis | SMT Provers (Z3 / cvc5 / Alt-Ergo) | Justified | Unproved |
| :--- | :---: | :---: | :---: | :---: | :---: |
| Initialization | `303` | `303` | `0` | `0` | **`0`** |
| Non-Aliasing | `20` | `20` | `0` | `0` | **`0`** |
| Run-time Checks (bounds, overflow, range, division) | `647` | `0` | `647` (Z3 96%, cvc5 3%, Trivial 1%, Alt-Ergo 1%) | `0` | **`0`** |
| Assertions & Loop Invariants | `107` | `0` | `107` (Z3 90%, Trivial 7%, cvc5 3%, Alt-Ergo 1%) | `0` | **`0`** |
| Functional Contracts (`Pre`/`Post`/`Subprogram_Variant`) | `412` | `0` | `412` (Z3 88%, Trivial 10%, cvc5 2%) | `0` | **`0`** |
| Termination (`Always_Terminates` / `Loop_Variant`) | `51` | `49` | `2` (Z3 100%) | `0` | **`0`** |
| **Total** | **`1,540`** | **`372` (24%)** | **`1,168` (76%)** | **`0`** | **`0`** |

---

## 2. Verified Functional & Security Properties (`SPARK_Mode => On`)

1. **Abstract Mathematical Database Model (`NakedKV_Engine.Model_Lookup`):**
   - `Model_Lookup : Shard_Store × Tenant_ID × Key_Type -> Optional_Value` specifies observable database contents.
   - **`Engine_Set` (29/29 checks proved):** Proves that on `Status_OK`, `Model_Lookup (Store, Tenant, Key)` equals `(Present => True, Val => Val, Expire_At => Expire_At)`, `Store_Well_Formed` and `Registry_Well_Formed` are preserved, `Charged_Slots <= Quota_Slots`, and no other tenant's slots or quota descriptors are modified.
   - **`Engine_Get` (9/9 checks proved) & `Engine_Exists` (5/5 checks proved):** Proves returned values come exclusively from `Model_Lookup (Store, Tenant, Key)` in the authenticated tenant's namespace, honoring `Is_Expired (Expire_At, Now_Ticks)`.
   - **`Engine_Del` (9/9 checks proved) & `Engine_Get_Del` (6/6 checks proved):** Proves `not Model_Lookup (Store, Tenant, Key).Present` on return, immediate byte-level zeroization of freed slot memory, and exact frame preservation of all non-matching slots.
   - **Universal Ghost Non-Interference Theorems (`Theorem_Single_Slot_Non_Interference`, `Theorem_Cross_Tenant_Non_Interference` — 31/31 checks proved):** Proves $\forall (t', k') \neq (t, k), \text{Model\_Lookup}(S', t', k') = \text{Model\_Lookup}(S, t', k')$ for single-key updates/deletes, and $\forall t' \neq t, \forall k', \text{Model\_Lookup}(S', t', k') = \text{Model\_Lookup}(S, t', k')$ across evictions, `FLUSHDB`, live migration purges, and tenant deletion purges.
2. **Quota, System-Reserve, Weighted DRR & Bandwidth Isolation (`NakedKV_Tenancy`, `NakedKV_Scheduler`):**
   - Proves `Charged_Slots <= Quota_Slots`, `Active_Connections <= Max_Connections`, `Net_Byte_Tokens <= Net_Byte_Burst_Cap`, `Reserved_Total = Sum_Quotas_Up_To (Tenants, 16)`, and `Reserved_Total + System_Reserve_Slots <= Total_System_Slots` across all lifecycle and resize operations.
   - Proves Shreedhar-Varghese Weighted DRR (`Schedule_Next_DRR`) selects only active tenants (`Pending >= 1`), preserves `DRR_Well_Formed` (`Pending = 0 => Deficit = 0` so idle tenants never accumulate unbounded burst credits), and never overflows deficit counters.
3. **Cryptographic Transport, Anti-Replay & Credential Domain Separation (`NakedKV_Crypto`, `NakedKV_Auth`, `NakedKV_Mgmt`):**
   - Proves `Verify_Signed_Management_Request` advances `Last_Nonce` (`Last_Nonce > Last_Nonce'Old`) iff Ed25519 signature verification against `Provider_PK` AND monotonic anti-replay check (`Frame_Nonce > Last_Nonce`) succeed, and zeroizes `Payload_Out` on any verification failure.
   - Proves `AEAD_Seal_Record` and `AEAD_Open_Next_Record` increment directional 64-bit sequence numbers strictly on authenticated encryption/decryption and zeroize `Plain_Out` whenever Poly1305 MAC authentication fails.
   - Proves `Authorize_Customer_Request` enforces salted SHA-256 session authentication, `State_Active`, monotonic `Epoch`, `Cred_Gen` rotation, `Expires_At` session TTL, and strict RBAC separation between `Role_Tenant_Admin` and `Role_Provider_Admin`.
4. **High-Availability Fencing & Cross-Node Placement (`NakedKV_Replication`, `NakedKV_Placement`):**
   - Proves `Min_Fencing_Token` never decreases (`Ctrl.Min_Fencing_Token >= Ctrl'Old.Min_Fencing_Token`), `Fence_Deposed_Node (Higher_Token)` guarantees `not Can_Accept_Client_Write (Ctrl)` (eliminating split-brain writes on deposed primaries), and `Validate_And_Advance_Replica` accepts strictly sequential (`Seq_No = Applied_Seq_No + 1`) records with valid epoch and fencing token.
   - Proves `Check_Node_Ownership`, `Freeze_Tenant_For_Migration`, and `Complete_Tenant_Migration_Source` preserve all unrelated tenants' placement descriptors and enforce `Target_Node = P.Local_Node` whenever `Decision = Route_Execute_Local`.
5. **Memory Reuse, Queue Attribution & RESP2 Safety (`NakedKV_Types`, `NakedKV_Memory`, `NakedKV_Workers`, `NakedKV_RESP`):**
   - Proves canonical zero-padding of unused key/value tail bytes, full zeroization of freed storage slots and physical 4 KiB page frames, bounded worker queue attribution, and absence of bounds/overflow errors in streaming RESP2 parsing.

---

## 3. System-Level Concurrency, Lifecycle & HA Verification (`TLA+` / `TLC` 2026.10.06)

| TLA+ Specification | States Generated | Distinct States | Max Depth | Verified Invariants & Temporal Properties | Result |
| :--- | :---: | :---: | :---: | :--- | :---: |
| `verification/tla/TenantIsolation.tla` | `61,931,339` | `4,654,377` | `31` | `TypeOK`, `ResourceIsolationInvariant`, `MemoryReuseIsolationInvariant`, `ResponseIsolationInvariant`, `FunctionalNonInterferenceInvariant`, `LifecycleDeletionInvariant`, Deadlock Freedom | **PASS (`0` errors)** |
| `verification/tla/ShardOwnership.tla` | `2,079,702` | `545,297` (`3,271,782` temporal) | `17` | `TypeOK`, `SingleAuthoritativeOwnerInvariant`, `BoundedQueuesInvariant`, `QueueTenantAttributionInvariant`, `ConnectionOrderingInvariant`, `ShardKeyLocalityInvariant`, `AllAdmittedEventuallyDelivered`, `MigrationsEventuallyComplete` | **PASS (`0` errors)** |
| `verification/tla/ReplicationFailover.tla` | `5,509` | `3,581` | `11` | `TypeOK`, `NoSplitBrainInvariant` ($\le 1$ unfenced primary across partitions), `NoLostCommittedWritesInvariant` (every acknowledged write survives failover), `ReplicaConvergenceInvariant` | **PASS (`0` errors)** |

---

## 4. Non-SPARK Components, Excluded Properties & Known Limitations

1. **Non-SPARK Hardware & Transport Components (`SPARK_Mode => Off`):**
   - `boot/multiboot2_entry.S` (~475 LOC x86-64 assembly: Multiboot2 entry, 4 KiB `W^X` + 2 MiB NX page tables, unmapped NULL & stack guard pages, 64-bit GDT, SMP AP `0x8000` trampoline, ISR stubs).
   - `runtime/adainclude/*` (~300 LOC Zero-Footprint `x86_64-elf` Ada runtime + static zeroized `System.Secondary_Stack`).
   - `arch/x86_64/*` (`nakedkv_x86_io`, `nakedkv_serial`, `nakedkv_platform`: port/MMIO registers, IDT, ACPI RSDP/RSDT/XSDT/MADT parser, Local APIC `INIT-SIPI-SIPI` and cache-line worker mailboxes).
   - `drivers/*` (`nakedkv_pci`, `nakedkv_virtio_net`, `nakedkv_watchdog`: PCI config space, VirtIO split DMA descriptor rings, IB700 watchdog).
   - `network/*` (`nakedkv_bare_net`: Ethernet/ARP/IPv4/ICMP/TCP state machine across `:6379`, `:6380`, and `:6381`).
2. **Excluded Properties & Limitations:**
   - **Refinement Gap:** Correspondence between TLA+ actions (`TenantIsolation.tla`, `ShardOwnership.tla`, `ReplicationFailover.tla`) and SPARK procedures is maintained via architectural traceability and empirical testing, not mechanically linked refinement proofs.
   - **Bare-Metal Concurrency & Hardware Boundary:** `gnatprove` verifies sequential and contract properties of all 15 SPARK packages against `SPARKNaCl 4.0.1` contracts; hardware memory-ordering (`mfence`, `lock xaddq`, `xchgb`), `W^X` PTE enforcement, and VirtIO DMA coherency are validated via single-node and two-node 4-core QEMU execution.
   - **Microarchitectural Side Channels:** Logical/memory non-interference and constant-time crypto primitives do not eliminate shared CPU cache timing or DRAM controller bandwidth contention across co-hosted tenants (use Mode C dedicated servers where hardware isolation is required).
   - **Physical Silicon Scope (`M11`):** Bare-metal execution is verified on emulated 4-core `x86-64` appliances (`qemu-system-x86_64`) on an Apple M1 (`arm64`) development host; physical x86-64 server silicon boot and physical RAPL/NIC benchmarks (`E3–E12`) follow the runbook in `docs/Physical_Hardware_Deployment_M11.md`.
