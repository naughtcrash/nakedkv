-------------------------- MODULE TenantIsolation --------------------------
(***************************************************************************)
(* System-level formal specification of NakedKV Multi-Tenant Isolation,    *)
(* Tenant Lifecycle Epochs, Quota Accounting, Eviction Isolation,          *)
(* Credential Revocation, and Memory-Reuse Zeroization.                    *)
(*                                                                         *)
(* Corresponds to NakedKV Ada/SPARK packages:                              *)
(*   - NakedKV.Types         (Tenant_ID, Epoch_Type, Role_Type)            *)
(*   - NakedKV.Tenancy       (Lifecycle transitions, quota accounting)     *)
(*   - NakedKV.Auth          (Credential generation & session validation)  *)
(*   - NakedKV.Memory        (Arena slot allocation & zeroization)         *)
(*   - NakedKV.Engine        (Tenant-scoped SET, GET, DEL, Evict)          *)
(***************************************************************************)

EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
    Tenants,            \* Set of logical tenant slots, e.g., {1, 2}
    Keys,               \* Set of user keys, e.g., {"k1", "k2"}
    Values,             \* Set of user values, e.g., {"v1", "v2"}
    MemSlots,           \* Finite physical memory slots in arena, e.g., {1, 2, 3}
    MaxEpoch,           \* Bound on lifecycle epochs for finite model checking
    MaxCredGen,         \* Bound on credential rotation generations
    PhysicalCapacity,   \* Total physical memory slots usable
    SystemReserve       \* Mandatory control-plane / emergency reserve slots

ASSUME
    /\ PhysicalCapacity = Cardinality(MemSlots)
    /\ SystemReserve < PhysicalCapacity
    /\ MaxEpoch >= 1
    /\ MaxCredGen >= 1

NoTenant == 0
NoValue  == "NIL"
CleanTag == 0

LifecycleStates == {
    "Unallocated",
    "Provisioning",
    "Active",
    "Suspended",
    "Deleting",
    "Deleted"
}

VARIABLES
    tenantState,    \* [Tenants -> LifecycleStates]
    tenantEpoch,    \* [Tenants -> 0..MaxEpoch]
    credGen,        \* [Tenants -> 0..MaxCredGen]
    quotaMem,       \* [Tenants -> 0..PhysicalCapacity]
    chargedMem,     \* [Tenants -> 0..PhysicalCapacity]
    db,             \* [Tenants -> [Keys -> Values \cup {NoValue}]]
    keySlot,        \* [Tenants -> [Keys -> MemSlots \cup {0}]]
    slotOwner,      \* [MemSlots -> Tenants \cup {NoTenant}]
    slotDataTag,    \* [MemSlots -> Tenants \cup {CleanTag}] (tracks residual tenant data!)
    sessions,       \* Set of authenticated connection contexts [tenant, epoch, cgen]
    lastResp,       \* Last observable response [tenant, status, dataOwner]
    prevDb          \* Ghost snapshot of previous state's db for non-interference checks

vars == <<tenantState, tenantEpoch, credGen, quotaMem, chargedMem,
          db, keySlot, slotOwner, slotDataTag, sessions, lastResp, prevDb>>

SumQuotas(S) ==
    LET RECURSIVE Sum(_)
        Sum(T) == IF T = {} THEN 0
                  ELSE LET x == CHOOSE y \in T : TRUE
                       IN quotaMem[x] + Sum(T \ {x})
    IN Sum(S)

ReservedTenants ==
    {t \in Tenants : tenantState[t] \in {"Provisioning", "Active", "Suspended", "Deleting"}}

-----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ tenantState = [t \in Tenants |-> "Unallocated"]
    /\ tenantEpoch = [t \in Tenants |-> 0]
    /\ credGen     = [t \in Tenants |-> 0]
    /\ quotaMem    = [t \in Tenants |-> 0]
    /\ chargedMem  = [t \in Tenants |-> 0]
    /\ db          = [t \in Tenants |-> [k \in Keys |-> NoValue]]
    /\ keySlot     = [t \in Tenants |-> [k \in Keys |-> 0]]
    /\ slotOwner   = [m \in MemSlots |-> NoTenant]
    /\ slotDataTag = [m \in MemSlots |-> CleanTag]
    /\ sessions    = {}
    /\ lastResp    = [tenant |-> NoTenant, status |-> "NONE", dataOwner |-> CleanTag]
    /\ prevDb      = [t \in Tenants |-> [k \in Keys |-> NoValue]]

-----------------------------------------------------------------------------
(* Control-Plane Lifecycle Transitions (Section 21 & 23) *)

\* Begin provisioning a tenant (from Unallocated or re-provisioning a Deleted slot with strictly newer epoch)
BeginProvision(t, q) ==
    /\ tenantState[t] \in {"Unallocated", "Deleted"}
    /\ tenantEpoch[t] < MaxEpoch
    /\ q >= 1
    /\ SumQuotas(ReservedTenants) + q + SystemReserve <= PhysicalCapacity
    /\ tenantState' = [tenantState EXCEPT ![t] = "Provisioning"]
    /\ tenantEpoch' = [tenantEpoch EXCEPT ![t] = @ + 1]
    /\ credGen'     = [credGen EXCEPT ![t] = 1]
    /\ quotaMem'    = [quotaMem EXCEPT ![t] = q]
    /\ lastResp'    = [tenant |-> t, status |-> "CTRL_OP", dataOwner |-> CleanTag]
    /\ prevDb'      = db
    /\ UNCHANGED <<chargedMem, db, keySlot, slotOwner, slotDataTag, sessions>>

\* Activate a provisioned tenant only after resources and credentials are installed
ActivateTenant(t) ==
    /\ tenantState[t] = "Provisioning"
    /\ credGen[t] >= 1
    /\ quotaMem[t] >= 1
    /\ tenantState' = [tenantState EXCEPT ![t] = "Active"]
    /\ lastResp'    = [tenant |-> t, status |-> "CTRL_OP", dataOwner |-> CleanTag]
    /\ prevDb'      = db
    /\ UNCHANGED <<tenantEpoch, credGen, quotaMem, chargedMem, db, keySlot, slotOwner, slotDataTag, sessions>>

\* Rollback failed provisioning safely
RollbackProvision(t) ==
    /\ tenantState[t] = "Provisioning"
    /\ chargedMem[t] = 0
    /\ tenantState' = [tenantState EXCEPT ![t] = "Deleted"]
    /\ quotaMem'    = [quotaMem EXCEPT ![t] = 0]
    /\ lastResp'    = [tenant |-> t, status |-> "CTRL_OP", dataOwner |-> CleanTag]
    /\ prevDb'      = db
    /\ UNCHANGED <<tenantEpoch, credGen, chargedMem, db, keySlot, slotOwner, slotDataTag, sessions>>

\* Suspend an active tenant (blocks data-plane access without losing data)
SuspendTenant(t) ==
    /\ tenantState[t] = "Active"
    /\ tenantState' = [tenantState EXCEPT ![t] = "Suspended"]
    /\ lastResp'    = [tenant |-> t, status |-> "CTRL_OP", dataOwner |-> CleanTag]
    /\ prevDb'      = db
    /\ UNCHANGED <<tenantEpoch, credGen, quotaMem, chargedMem, db, keySlot, slotOwner, slotDataTag, sessions>>

\* Resume a suspended tenant
ResumeTenant(t) ==
    /\ tenantState[t] = "Suspended"
    /\ tenantState' = [tenantState EXCEPT ![t] = "Active"]
    /\ lastResp'    = [tenant |-> t, status |-> "CTRL_OP", dataOwner |-> CleanTag]
    /\ prevDb'      = db
    /\ UNCHANGED <<tenantEpoch, credGen, quotaMem, chargedMem, db, keySlot, slotOwner, slotDataTag, sessions>>

\* Rotate/revoke credentials: increments credGen, invalidating older sessions
RotateCredentials(t) ==
    /\ tenantState[t] \in {"Active", "Suspended"}
    /\ credGen[t] < MaxCredGen
    /\ credGen'  = [credGen EXCEPT ![t] = @ + 1]
    /\ lastResp' = [tenant |-> t, status |-> "CTRL_OP", dataOwner |-> CleanTag]
    /\ prevDb'   = db
    /\ UNCHANGED <<tenantState, tenantEpoch, quotaMem, chargedMem, db, keySlot, slotOwner, slotDataTag, sessions>>

\* Initiate deletion
BeginDeleteTenant(t) ==
    /\ tenantState[t] \in {"Active", "Suspended"}
    /\ tenantState' = [tenantState EXCEPT ![t] = "Deleting"]
    /\ lastResp'    = [tenant |-> t, status |-> "CTRL_OP", dataOwner |-> CleanTag]
    /\ prevDb'      = db
    /\ UNCHANGED <<tenantEpoch, credGen, quotaMem, chargedMem, db, keySlot, slotOwner, slotDataTag, sessions>>

\* Complete deletion: atomically releases and zeroizes all memory owned by t
CompleteDeleteTenant(t) ==
    /\ tenantState[t] = "Deleting"
    /\ LET ownedSlots == {m \in MemSlots : slotOwner[m] = t}
       IN /\ slotOwner'   = [m \in MemSlots |-> IF m \in ownedSlots THEN NoTenant ELSE slotOwner[m]]
          /\ slotDataTag' = [m \in MemSlots |-> IF m \in ownedSlots THEN CleanTag ELSE slotDataTag[m]]
    /\ db'          = [db EXCEPT ![t] = [k \in Keys |-> NoValue]]
    /\ keySlot'     = [keySlot EXCEPT ![t] = [k \in Keys |-> 0]]
    /\ chargedMem'  = [chargedMem EXCEPT ![t] = 0]
    /\ quotaMem'    = [quotaMem EXCEPT ![t] = 0]
    /\ tenantState' = [tenantState EXCEPT ![t] = "Deleted"]
    /\ lastResp'    = [tenant |-> t, status |-> "CTRL_OP", dataOwner |-> CleanTag]
    /\ prevDb'      = db
    /\ UNCHANGED <<tenantEpoch, credGen, sessions>>

-----------------------------------------------------------------------------
(* Connection Authentication & Session Validation *)

AuthenticateConnection(t) ==
    /\ tenantState[t] = "Active"
    /\ credGen[t] >= 1
    /\ sessions' = sessions \cup {[tenant |-> t, epoch |-> tenantEpoch[t], cgen |-> credGen[t]]}
    /\ lastResp' = [tenant |-> t, status |-> "AUTH_OK", dataOwner |-> CleanTag]
    /\ prevDb'   = db
    /\ UNCHANGED <<tenantState, tenantEpoch, credGen, quotaMem, chargedMem, db, keySlot, slotOwner, slotDataTag>>

SessionValid(s) ==
    /\ tenantState[s.tenant] = "Active"
    /\ tenantEpoch[s.tenant] = s.epoch
    /\ credGen[s.tenant]     = s.cgen

\* Stale session (revoked credentials, suspended, or deleted epoch) is deterministically rejected
RejectStaleSessionRequest(s) ==
    /\ s \in sessions
    /\ ~SessionValid(s)
    /\ lastResp' = [tenant |-> s.tenant, status |-> "ERR_AUTH_OR_EPOCH", dataOwner |-> CleanTag]
    /\ prevDb'   = db
    /\ UNCHANGED <<tenantState, tenantEpoch, credGen, quotaMem, chargedMem, db, keySlot, slotOwner, slotDataTag, sessions>>

-----------------------------------------------------------------------------
(* Data-Plane Database Operations (Section 12, 13, 18, 19) *)

\* SET existing key (in-place update within already owned slot)
SetUpdateExisting(s, k, v) ==
    /\ s \in sessions
    /\ SessionValid(s)
    /\ LET t == s.tenant
           m == keySlot[t][k]
       IN /\ db[t][k] # NoValue
          /\ m # 0
          /\ slotOwner[m] = t
          /\ db'          = [db EXCEPT ![t][k] = v]
          /\ slotDataTag' = [slotDataTag EXCEPT ![m] = t]
          /\ lastResp'    = [tenant |-> t, status |-> "OK", dataOwner |-> t]
          /\ prevDb'      = db
    /\ UNCHANGED <<tenantState, tenantEpoch, credGen, quotaMem, chargedMem, keySlot, slotOwner, sessions>>

\* SET new key when tenant has remaining quota and a zeroized free memory slot exists
SetInsertNew(s, k, v, m) ==
    /\ s \in sessions
    /\ SessionValid(s)
    /\ LET t == s.tenant
       IN /\ db[t][k] = NoValue
          /\ chargedMem[t] < quotaMem[t]
          /\ slotOwner[m] = NoTenant
          /\ slotDataTag[m] = CleanTag   \* Mandatory zeroization check before reuse!
          /\ slotOwner'   = [slotOwner EXCEPT ![m] = t]
          /\ slotDataTag' = [slotDataTag EXCEPT ![m] = t]
          /\ keySlot'     = [keySlot EXCEPT ![t][k] = m]
          /\ db'          = [db EXCEPT ![t][k] = v]
          /\ chargedMem'  = [chargedMem EXCEPT ![t] = @ + 1]
          /\ lastResp'    = [tenant |-> t, status |-> "OK", dataOwner |-> t]
          /\ prevDb'      = db
    /\ UNCHANGED <<tenantState, tenantEpoch, credGen, quotaMem, sessions>>

\* SET new key when tenant is at quota -> Tenant-local eviction OR OOM error (never evicts another tenant!)
SetQuotaExceededReject(s, k) ==
    /\ s \in sessions
    /\ SessionValid(s)
    /\ LET t == s.tenant
       IN /\ db[t][k] = NoValue
          /\ chargedMem[t] >= quotaMem[t]
          /\ lastResp' = [tenant |-> t, status |-> "ERR_OOM_QUOTA", dataOwner |-> CleanTag]
          /\ prevDb'   = db
    /\ UNCHANGED <<tenantState, tenantEpoch, credGen, quotaMem, chargedMem, db, keySlot, slotOwner, slotDataTag, sessions>>

\* Tenant-local eviction on memory pressure: evicts victimKey owned by SAME tenant t and zeroizes slot
TenantLocalEvict(s, victimKey) ==
    /\ s \in sessions
    /\ SessionValid(s)
    /\ LET t == s.tenant
           m == keySlot[t][victimKey]
       IN /\ chargedMem[t] = quotaMem[t]
          /\ db[t][victimKey] # NoValue
          /\ m # 0
          /\ slotOwner[m] = t
          /\ db'          = [db EXCEPT ![t][victimKey] = NoValue]
          /\ keySlot'     = [keySlot EXCEPT ![t][victimKey] = 0]
          /\ slotOwner'   = [slotOwner EXCEPT ![m] = NoTenant]
          /\ slotDataTag' = [slotDataTag EXCEPT ![m] = CleanTag] \* Zeroized upon reclamation!
          /\ chargedMem'  = [chargedMem EXCEPT ![t] = @ - 1]
          /\ lastResp'    = [tenant |-> t, status |-> "EVICTED_SELF", dataOwner |-> t]
          /\ prevDb'      = db
    /\ UNCHANGED <<tenantState, tenantEpoch, credGen, quotaMem, sessions>>

\* GET key in authenticated tenant's namespace
GetKey(s, k) ==
    /\ s \in sessions
    /\ SessionValid(s)
    /\ LET t == s.tenant
           m == keySlot[t][k]
       IN /\ lastResp' =
               IF db[t][k] = NoValue
               THEN [tenant |-> t, status |-> "MISS", dataOwner |-> CleanTag]
               ELSE [tenant |-> t, status |-> "HIT",  dataOwner |-> slotDataTag[m]]
          /\ prevDb' = db
    /\ UNCHANGED <<tenantState, tenantEpoch, credGen, quotaMem, chargedMem, db, keySlot, slotOwner, slotDataTag, sessions>>

\* DEL key in authenticated tenant's namespace, zeroizing freed memory slot immediately
DelKey(s, k) ==
    /\ s \in sessions
    /\ SessionValid(s)
    /\ LET t == s.tenant
           m == keySlot[t][k]
       IN /\ db[t][k] # NoValue
          /\ m # 0
          /\ slotOwner[m] = t
          /\ db'          = [db EXCEPT ![t][k] = NoValue]
          /\ keySlot'     = [keySlot EXCEPT ![t][k] = 0]
          /\ slotOwner'   = [slotOwner EXCEPT ![m] = NoTenant]
          /\ slotDataTag' = [slotDataTag EXCEPT ![m] = CleanTag] \* Secure erase before reuse!
          /\ chargedMem'  = [chargedMem EXCEPT ![t] = @ - 1]
          /\ lastResp'    = [tenant |-> t, status |-> "DELETED", dataOwner |-> t]
          /\ prevDb'      = db
    /\ UNCHANGED <<tenantState, tenantEpoch, credGen, quotaMem, sessions>>

-----------------------------------------------------------------------------
(* Next-State Relation *)

\* Explicit finite-model termination when monotonic MaxEpoch bound is exhausted
EpochBoundExhausted ==
    /\ \A t \in Tenants : tenantState[t] = "Deleted" /\ tenantEpoch[t] = MaxEpoch
    /\ sessions = {}
    /\ UNCHANGED vars

Next ==
    \/ \E t \in Tenants, q \in 1..PhysicalCapacity : BeginProvision(t, q)
    \/ \E t \in Tenants : ActivateTenant(t)
    \/ \E t \in Tenants : RollbackProvision(t)
    \/ \E t \in Tenants : SuspendTenant(t)
    \/ \E t \in Tenants : ResumeTenant(t)
    \/ \E t \in Tenants : RotateCredentials(t)
    \/ \E t \in Tenants : BeginDeleteTenant(t)
    \/ \E t \in Tenants : CompleteDeleteTenant(t)
    \/ \E t \in Tenants : AuthenticateConnection(t)
    \/ \E s \in sessions : RejectStaleSessionRequest(s)
    \/ \E s \in sessions, k \in Keys, v \in Values : SetUpdateExisting(s, k, v)
    \/ \E s \in sessions, k \in Keys, v \in Values, m \in MemSlots : SetInsertNew(s, k, v, m)
    \/ \E s \in sessions, k \in Keys : SetQuotaExceededReject(s, k)
    \/ \E s \in sessions, k \in Keys : TenantLocalEvict(s, k)
    \/ \E s \in sessions, k \in Keys : GetKey(s, k)
    \/ \E s \in sessions, k \in Keys : DelKey(s, k)
    \/ EpochBoundExhausted

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Formal Safety & Isolation Invariants (Section 18, 19, 23) *)

TypeOK ==
    /\ tenantState \in [Tenants -> LifecycleStates]
    /\ tenantEpoch \in [Tenants -> 0..MaxEpoch]
    /\ credGen     \in [Tenants -> 0..MaxCredGen]
    /\ quotaMem    \in [Tenants -> 0..PhysicalCapacity]
    /\ chargedMem  \in [Tenants -> 0..PhysicalCapacity]
    /\ db          \in [Tenants -> [Keys -> Values \cup {NoValue}]]
    /\ keySlot     \in [Tenants -> [Keys -> MemSlots \cup {0}]]
    /\ slotOwner   \in [MemSlots -> Tenants \cup {NoTenant}]
    /\ slotDataTag \in [MemSlots -> Tenants \cup {CleanTag}]

\* 1. Resource & Quota Isolation: No tenant exceeds its admitted budget; system reserve is always preserved
ResourceIsolationInvariant ==
    /\ \A t \in Tenants : chargedMem[t] <= quotaMem[t]
    /\ \A t \in Tenants : chargedMem[t] = Cardinality({m \in MemSlots : slotOwner[m] = t})
    /\ SumQuotas(ReservedTenants) + SystemReserve <= PhysicalCapacity

\* 2. Memory-Reuse Isolation: Every unowned slot is zeroized, and every owned slot carries ONLY its owner's data
MemoryReuseIsolationInvariant ==
    /\ \A m \in MemSlots :
        (slotOwner[m] = NoTenant => slotDataTag[m] = CleanTag)
        /\ (slotOwner[m] # NoTenant => slotDataTag[m] = slotOwner[m])
    /\ \A t1, t2 \in Tenants, k1, k2 \in Keys :
        (keySlot[t1][k1] # 0 /\ keySlot[t1][k1] = keySlot[t2][k2])
        => (t1 = t2 /\ k1 = k2)

\* 3. Response Isolation: A response to tenant t NEVER contains data tagged with another tenant
ResponseIsolationInvariant ==
    lastResp.tenant # NoTenant =>
        lastResp.dataOwner \in {lastResp.tenant, CleanTag}

\* 4. Functional & Lifecycle Non-Interference + Eviction Isolation:
\*    Whenever ANY data-plane OR control-plane operation executes on behalf of
\*    lastResp.tenant (t), every OTHER tenant t2 # t has an identical logical
\*    database state (db[t2] = prevDb[t2])!
FunctionalNonInterferenceInvariant ==
    (lastResp.tenant # NoTenant)
    => \A t2 \in Tenants : (t2 # lastResp.tenant => db[t2] = prevDb[t2])

\* 5. Lifecycle Deletion Isolation: Deleted or Unallocated tenants hold zero records and zero physical memory
LifecycleDeletionInvariant ==
    \A t \in Tenants :
        tenantState[t] \in {"Unallocated", "Deleted"} =>
            /\ chargedMem[t] = 0
            /\ quotaMem[t] = 0
            /\ \A k \in Keys : db[t][k] = NoValue /\ keySlot[t][k] = 0
            /\ \A m \in MemSlots : slotOwner[m] # t /\ slotDataTag[m] # t

=============================================================================
