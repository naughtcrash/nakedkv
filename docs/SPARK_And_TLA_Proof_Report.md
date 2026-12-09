# NakedKV Mandatory Formal Verification & Model-Checking Proof Report

Per Sections 18, 19, 20, 34, and 36, this report documents the exact machine-checked proof obligations, TLA+ state-space results, verified functional properties, non-SPARK hardware TCB components, and explicitly excluded properties.

---

## 1. SPARK Implementation-Level Proof Summary (`gnatprove` 14.1.1)

- **Project File:** `verification/spark/nakedkv_spark.gpr`
- **Provers Used:** Z3 `4.13.0`, cvc5 `1.1.2`, Alt-Ergo `2.4.0` (`--level=2`)
- **Units Analyzed:** `13` (`140` subprograms and packages, 100% `SPARK_Mode => On`)
- **`pragma Assume` Count:** **`0`**
- **Suppressed / Justified Proof Failures (`pragma Annotate`):** **`0`**
- **Unproved Verification Conditions:** **`0`**

| Proof Category | Total Obligations | Flow Analysis | SMT Provers (Z3 / cvc5 / Alt-Ergo) | Justified | Unproved |
| :--- | :---: | :---: | :---: | :---: | :---: |
| Initialization | `143` | `143` | `0` | `0` | **`0`** |
| Non-Aliasing | `11` | `11` | `0` | `0` | **`0`** |
| Run-time Checks (bounds, overflow, range, division) | `414` | `0` | `414` (Z3 93%, cvc5 5%, Alt-Ergo 2%) | `0` | **`0`** |
| Assertions & Loop Invariants | `101` | `0` | `101` (Z3 88%, Trivial 8%, cvc5 4%, Alt-Ergo 1%) | `0` | **`0`** |
| Functional Contracts (`Pre`/`Post`/`Subprogram_Variant`) | `270` | `0` | `270` (Z3 86%, Trivial 12%, cvc5 2%) | `0` | **`0`** |
| Termination (`Always_Terminates` / `Loop_Variant`) | `45` | `43` | `2` (Z3 100%) | `0` | **`0`** |
| **Total** | **`984`** | **`197` (20%)** | **`787` (80%)** | **`0`** | **`0`** |

---

## 2. Verified Functional & Security Properties (`SPARK_Mode => On`)

1. **Abstract Mathematical Database Model (`NakedKV_Engine.Model_Lookup`):**
   - `Model_Lookup : Shard_Store × Tenant_ID × Key_Type -> Optional_Value` specifies observable database contents.
   - **`Engine_Set` (29/29 checks proved):** Proves that on `Status_OK`, `Model_Lookup (Store, Tenant, Key)` equals `(Present => True, Val => Val, Expire_At => Expire_At)`, `Store_Well_Formed` and `Registry_Well_Formed` are preserved, `Charged_Slots <= Quota_Slots`, and no other tenant's slots or quota descriptors are modified.
   - **`Engine_Get` (9/9 checks proved) & `Engine_Exists` (5/5 checks proved):** Proves returned values come exclusively from `Model_Lookup (Store, Tenant, Key)` in the authenticated tenant's namespace, honoring `Is_Expired (Expire_At, Now_Ticks)`.
   - **`Engine_Del` (9/9 checks proved) & `Engine_Get_Del` (6/6 checks proved):** Proves `not Model_Lookup (Store, Tenant, Key).Present` on return, immediate byte-level zeroization of freed slot memory, and exact frame preservation of all non-matching slots.
   - **Universal Ghost Non-Interference Theorems (`Theorem_Single_Slot_Non_Interference`, `Theorem_Cross_Tenant_Non_Interference` — 31/31 checks proved):** Proves $\forall (t', k') \neq (t, k), \text{Model\_Lookup}(S', t', k') = \text{Model\_Lookup}(S, t', k')$ for single-key updates/deletes, and $\forall t' \neq t, \forall k', \text{Model\_Lookup}(S', t', k') = \text{Model\_Lookup}(S, t', k')$ across evictions, `FLUSHDB`, and tenant deletion purges.
2. **Quota, System-Reserve & Eviction Isolation (`NakedKV_Tenancy`):**
   - Proves `Charged_Slots <= Quota_Slots` for every tenant, `Reserved_Total = Sum_Quotas_Up_To (Tenants, 16)`, and `Reserved_Total + System_Reserve_Slots <= Total_System_Slots` across provisioning, activation, rollback, quota resizing, suspension, resumption, and deletion.
   - Proves `Evict_One_Tenant_Local` only evicts slots where `Owner = Tenant` and never alters any `Other /= Tenant`.
3. **Memory Reuse & Physical Frame Isolation (`NakedKV_Types`, `NakedKV_Memory`, `NakedKV_Engine`):**
   - Proves canonical zero-padding of unused key/value tail bytes (`Is_Canonical_Key`, `Is_Canonical_Value`), full byte-array zeroization of every freed storage slot (`Slot_Is_Zeroized_Free`), and rejection of double-frees and cross-tenant frees in `Physical_Frame_Allocator`.
4. **Authentication, RBAC Domain Separation & Lifecycle Epochs (`NakedKV_Auth`, `NakedKV_Mgmt`):**
   - Proves `Authorize_Customer_Request` succeeds only when `Session.Authenticated`, `Reg.Tenants (T).State = State_Active`, `Session.Epoch = Reg.Tenants (T).Epoch` (blocking stale/deleted tenant epochs), `Session.Cred_Gen = Mgr.Tenants (T).Cred_Gen` (enforcing immediate credential rotation/revocation), and `Session.Role` satisfies read/write/admin requirements while strictly separating `Role_Tenant_Admin` from `Role_Provider_Admin`.
   - Proves `Delete_Tenant_Atomic` leaves zero occupied slots owned by deleted tenant `T` across all shards (`Shard_ID`), zero charged memory, and revoked credentials.
5. **Logical Shard Routing, Queue Attribution & RESP2 Safety (`NakedKV_Sharding`, `NakedKV_Workers`, `NakedKV_RESP`):**
   - Proves `Resolve_Logical_Shard` and `Resolve_Owner_Core` map deterministically within active shard/core bounds.
   - Proves `Enqueue_Request` and `Dequeue_Request` enforce bounded capacity (`Status_Queue_Full` backpressure), preserve exact `(Conn_ID, Tenant_ID, Seq_Num)` attribution, and zeroize dequeued ring entries.
   - Proves `Parse_Next_Frame` and all RESP2 encoders free of buffer overruns, integer overflows, and division-by-zero over arbitrary malformed byte streams.

---

## 3. System-Level Concurrency & Lifecycle Verification (`TLA+` / `TLC` 2026.10.06)

| TLA+ Specification | States Generated | Distinct States | Max Depth | Verified Invariants & Temporal Properties | Result |
| :--- | :---: | :---: | :---: | :--- | :---: |
| `verification/tla/TenantIsolation.tla` | `61,931,339` | `4,654,377` | `31` | `TypeOK`, `ResourceIsolationInvariant`, `MemoryReuseIsolationInvariant`, `ResponseIsolationInvariant`, `FunctionalNonInterferenceInvariant`, `LifecycleDeletionInvariant`, Deadlock Freedom | **PASS (`0` errors)** |
| `verification/tla/ShardOwnership.tla` | `2,079,702` | `545,297` (`3,271,782` temporal) | `17` | `TypeOK`, `SingleAuthoritativeOwnerInvariant` (zero split-brain writes during shard migration), `BoundedQueuesInvariant`, `QueueTenantAttributionInvariant`, `ConnectionOrderingInvariant`, `ShardKeyLocalityInvariant`, `AllAdmittedEventuallyDelivered`, `MigrationsEventuallyComplete` | **PASS (`0` errors)** |

---

## 4. Non-SPARK Components, Excluded Properties & Known Limitations

1. **Non-SPARK Hardware & Transport Components (`SPARK_Mode => Off`):**
   - `boot/multiboot2_entry.S` (~350 LOC x86-64 assembly: Multiboot2 entry, 4 GiB page tables, 64-bit GDT, SMP AP `0x8000` trampoline, ISR stubs).
   - `runtime/adainclude/*` (~220 LOC Zero-Footprint `x86_64-elf` Ada runtime: `System`, `Interfaces`, panic handler, `memcpy`/`memmove`/`memset`/`memcmp`).
   - `arch/x86_64/*` (`nakedkv_x86_io`, `nakedkv_serial`, `nakedkv_platform`: port/MMIO registers, IDT, ACPI RSDP/RSDT/XSDT/MADT parser, Local APIC `INIT-SIPI-SIPI` and cache-line worker mailboxes).
   - `drivers/*` (`nakedkv_pci`, `nakedkv_virtio_net`: PCI config space & VirtIO split DMA descriptor rings).
   - `network/*` (`nakedkv_bare_net`: Ethernet/ARP/IPv4/ICMP/TCP state machine on port `6379`).
2. **Excluded Properties & Limitations:**
   - **Refinement Gap:** Correspondence between TLA+ actions (`TenantIsolation.tla`, `ShardOwnership.tla`) and SPARK procedures is maintained via architectural traceability and empirical testing, not mechanically linked refinement proofs.
   - **Bare-Metal Concurrency Boundary:** `gnatprove` verifies sequential and contract properties of all 13 SPARK packages; hardware memory-ordering (`mfence`, `lock xaddq`, `xchgb`) in `arch/x86_64/` and DMA coherency in `drivers/nakedkv_virtio_net.adb` are validated via QEMU `-smp 4` execution rather than deductive x86-TSO assembly proof.
   - **Microarchitectural Side Channels & TLS:** Logical/memory non-interference does not cover CPU cache timing or DRAM bus bandwidth side channels; bare-metal TLS 1.3 transport encryption and IOMMU DMA Remapping are scheduled for Milestone M10.
   - **Physical Hardware Validation:** Bare-metal execution is verified inside 4-core `qemu-system-x86_64` without any guest OS; deployment and power/latency benchmarking on physical x86-64 server hardware remain Milestone M11/M12 work.
