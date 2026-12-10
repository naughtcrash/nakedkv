----------------------- MODULE MultiKeyTransactions -----------------------
(***************************************************************************)
(* NakedKV System-Level Specification: Cross-Shard Multi-Key Atomicity     *)
(* (MSET / MGET) and Session Transactions (MULTI / EXEC / DISCARD).        *)
(*                                                                         *)
(* Required by Section 12 & Section 20:                                    *)
(*   "Implement multi-key commands only after specifying their atomicity   *)
(*    and cross-shard behavior."                                           *)
(*                                                                         *)
(* Models:                                                                 *)
(*   - Multiple independent tenants (Tenants = {1, 2}) with strict quotas  *)
(*   - Keys partitioned across independent logical shards (ShardOf(t, k))  *)
(*   - Coordinator-serialized cross-shard MSET & MGET with pre-commit      *)
(*     net-new quota reservation verification (all-or-nothing atomicity!)  *)
(*   - Per-connection MULTI / QUEUE / DISCARD / EXEC transaction buffers   *)
(*                                                                         *)
(* Safety Invariants Checked Exhaustively by TLC:                          *)
(*   1. TypeOK                                                             *)
(*   2. QuotaNeverExceededInvariant                                        *)
(*   3. AtomicAllOrNothingBatchInvariant (no reader ever observes a torn   *)
(*      half-written MSET or EXEC batch across distinct shards)            *)
(*   4. CrossTenantTxnIsolationInvariant (tenant t1's MSET/EXEC/DISCARD    *)
(*      never alters tenant t2's logical database or charged quota)        *)
(*   5. QueuedBeforeExecNoSideEffectInvariant (queued MULTI commands do    *)
(*      not mutate shard state prior to EXEC, and DISCARD leaves 0 trace)  *)
(***************************************************************************)

EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
    Tenants,        \* e.g. {1, 2}
    Keys,           \* e.g. {"k1", "k2"}  (map to distinct shards 0 and 1)
    Values,         \* e.g. {"v1", "v2"}
    MaxQuota        \* e.g. 1 .. 2 per tenant

NoVal == "NIL"

VARIABLES
    db,             \* [Tenants -> [Keys -> Values \cup {NoVal}]]
    quota,          \* [Tenants -> 1..MaxQuota]
    charged,        \* [Tenants -> 0..MaxQuota]
    inMulti,        \* [Tenants -> BOOLEAN]
    txnQueue,       \* [Tenants -> Seq([k : Keys, v : Values])]
    batchTag,       \* [Tenants -> Values \cup {NoVal}] (tracks atomic pair writes)
    prevDb          \* Ghost snapshot of previous step's db for non-interference

vars == <<db, quota, charged, inMulti, txnQueue, batchTag, prevDb>>

LiveKeys(t) == {k \in Keys : db[t][k] /= NoVal}

-----------------------------------------------------------------------------
(* Initial State *)
-----------------------------------------------------------------------------
Init ==
    /\ db       = [t \in Tenants |-> [k \in Keys |-> NoVal]]
    /\ quota    = [t \in Tenants |-> 1]
    /\ charged  = [t \in Tenants |-> 0]
    /\ inMulti  = [t \in Tenants |-> FALSE]
    /\ txnQueue = [t \in Tenants |-> <<>>]
    /\ batchTag = [t \in Tenants |-> NoVal]
    /\ prevDb   = [t \in Tenants |-> [k \in Keys |-> NoVal]]

-----------------------------------------------------------------------------
(* Administrative Quota Resize (1 .. MaxQuota) *)
-----------------------------------------------------------------------------
ResizeQuota(t, newQ) ==
    /\ newQ \in 1..MaxQuota
    /\ newQ >= charged[t]
    /\ quota'   = [quota EXCEPT ![t] = newQ]
    /\ prevDb'  = db
    /\ UNCHANGED <<db, charged, inMulti, txnQueue, batchTag>>

-----------------------------------------------------------------------------
(* Single-Key SET (clears pair batchTag for t since a single key diverged) *)
-----------------------------------------------------------------------------
SingleSet(t, k, v) ==
    /\ ~inMulti[t]
    /\ LET isNew == (db[t][k] = NoVal)
           needed == IF isNew THEN 1 ELSE 0
       IN /\ charged[t] + needed <= quota[t]
          /\ prevDb'   = db
          /\ db'       = [db EXCEPT ![t][k] = v]
          /\ charged'  = [charged EXCEPT ![t] = @ + needed]
          /\ batchTag' = [batchTag EXCEPT ![t] = NoVal]
          /\ UNCHANGED <<quota, inMulti, txnQueue>>

-----------------------------------------------------------------------------
(* Cross-Shard Atomic MSET over ALL keys in Keys with uniform batch value v *)
(* Pre-validates net new slots across all target shards BEFORE committing! *)
-----------------------------------------------------------------------------
AtomicCrossShardMSet(t, v) ==
    /\ ~inMulti[t]
    /\ LET newKeysNeeded == Cardinality(Keys \ LiveKeys(t))
       IN IF charged[t] + newKeysNeeded <= quota[t]
          THEN /\ prevDb'   = db
               /\ db'       = [db EXCEPT ![t] = [k \in Keys |-> v]]
               /\ charged'  = [charged EXCEPT ![t] = Cardinality(Keys)]
               /\ batchTag' = [batchTag EXCEPT ![t] = v]
               /\ UNCHANGED <<quota, inMulti, txnQueue>>
          ELSE \* Atomic OOM Rollback / Pre-Check Rejection: ZERO shards mutated!
               /\ prevDb' = db
               /\ UNCHANGED <<db, quota, charged, inMulti, txnQueue, batchTag>>

-----------------------------------------------------------------------------
(* Cross-Shard Atomic MGET Snapshot Read *)
-----------------------------------------------------------------------------
AtomicCrossShardMGet(t) ==
    /\ ~inMulti[t]
    /\ prevDb' = db
    /\ UNCHANGED <<db, quota, charged, inMulti, txnQueue, batchTag>>

-----------------------------------------------------------------------------
(* Session Transactions: MULTI, QUEUE, DISCARD, EXEC                       *)
-----------------------------------------------------------------------------
BeginMulti(t) ==
    /\ ~inMulti[t]
    /\ inMulti'  = [inMulti EXCEPT ![t] = TRUE]
    /\ txnQueue' = [txnQueue EXCEPT ![t] = <<>>]
    /\ prevDb'   = db
    /\ UNCHANGED <<db, quota, charged, batchTag>>

QueueSetInMulti(t, k, v) ==
    /\ inMulti[t]
    /\ Len(txnQueue[t]) < 2
    /\ txnQueue' = [txnQueue EXCEPT ![t] = Append(@, [k |-> k, v |-> v])]
    /\ prevDb'   = db
    \* Queuing inside MULTI must NEVER mutate db or charged before EXEC!
    /\ UNCHANGED <<db, quota, charged, inMulti, batchTag>>

DiscardMulti(t) ==
    /\ inMulti[t]
    /\ inMulti'  = [inMulti EXCEPT ![t] = FALSE]
    /\ txnQueue' = [txnQueue EXCEPT ![t] = <<>>]
    /\ prevDb'   = db
    /\ UNCHANGED <<db, quota, charged, batchTag>>

RECURSIVE ApplySeq(_, _)
ApplySeq(map, q) ==
    IF Len(q) = 0 THEN map
    ELSE ApplySeq([map EXCEPT ![Head(q).k] = Head(q).v], Tail(q))

ExecMulti(t) ==
    /\ inMulti[t]
    /\ LET newMap   == ApplySeq(db[t], txnQueue[t])
           afterSet == {k \in Keys : newMap[k] /= NoVal}
           newCount == Cardinality(afterSet)
       IN /\ inMulti'  = [inMulti EXCEPT ![t] = FALSE]
          /\ txnQueue' = [txnQueue EXCEPT ![t] = <<>>]
          /\ prevDb'   = db
          /\ IF newCount <= quota[t]
             THEN /\ db'       = [db EXCEPT ![t] = newMap]
                  /\ charged'  = [charged EXCEPT ![t] = newCount]
                  /\ batchTag' = [batchTag EXCEPT ![t] = NoVal]
                  /\ UNCHANGED quota
             ELSE \* Pre-validated quota guard rejects over-quota EXEC cleanly
                  UNCHANGED <<db, quota, charged, batchTag>>

-----------------------------------------------------------------------------
(* Next-State Relation *)
-----------------------------------------------------------------------------
Next ==
    \/ \E t \in Tenants, q \in 1..MaxQuota : ResizeQuota(t, q)
    \/ \E t \in Tenants, k \in Keys, v \in Values : SingleSet(t, k, v)
    \/ \E t \in Tenants, v \in Values : AtomicCrossShardMSet(t, v)
    \/ \E t \in Tenants : AtomicCrossShardMGet(t)
    \/ \E t \in Tenants : BeginMulti(t)
    \/ \E t \in Tenants, k \in Keys, v \in Values : QueueSetInMulti(t, k, v)
    \/ \E t \in Tenants : DiscardMulti(t)
    \/ \E t \in Tenants : ExecMulti(t)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety Invariants *)
-----------------------------------------------------------------------------
TypeOK ==
    /\ \A t \in Tenants :
        /\ quota[t] \in 1..MaxQuota
        /\ charged[t] \in 0..MaxQuota
        /\ charged[t] = Cardinality(LiveKeys(t))
        /\ inMulti[t] \in BOOLEAN
        /\ Len(txnQueue[t]) <= 2

QuotaNeverExceededInvariant ==
    \A t \in Tenants : charged[t] <= quota[t]

\* Whenever AtomicCrossShardMSet(t, v) succeeded, ALL shards hold v simultaneously
\* (no torn partial MSET across shards even when quota=1 < Cardinality(Keys)=2!).
AtomicAllOrNothingBatchInvariant ==
    \A t \in Tenants :
        (batchTag[t] /= NoVal) =>
            (\A k \in Keys : db[t][k] = batchTag[t])

\* Every step touches at most ONE tenant's logical keyspace (cross-tenant isolation)
CrossTenantTxnIsolationInvariant ==
    Cardinality({t \in Tenants : db[t] /= prevDb[t]}) <= 1

\* While a tenant is inside MULTI (before EXEC), its database cannot change
QueuedBeforeExecNoSideEffectInvariant ==
    \A t \in Tenants :
        (inMulti[t] /\ Len(txnQueue[t]) > 0) => (db[t] = prevDb[t])

=============================================================================
