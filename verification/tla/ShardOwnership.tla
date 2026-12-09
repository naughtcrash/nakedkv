-------------------------- MODULE ShardOwnership --------------------------
(***************************************************************************)
(* System-level formal specification of NakedKV Multicore Shared-Nothing   *)
(* Logical Sharding, Bounded Request/Response Queues, Backpressure,        *)
(* Connection-Level Pipelined Command Ordering, and Controlled Shard       *)
(* Migration with Ownership-Transfer Invariants (Zero Split-Brain Writes). *)
(*                                                                         *)
(* Corresponds to NakedKV Ada/SPARK packages:                              *)
(*   - NakedKV.Sharding      (Keyed_Hash routing & logical shard table)    *)
(*   - NakedKV.Workers       (Bounded SPSC queues & per-core execution)    *)
(*   - NakedKV.Engine        (Per-shard authoritative key-value store)     *)
(***************************************************************************)

EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
    Tenants,        \* e.g., {1, 2}
    Keys,           \* e.g., {1, 2}
    Values,         \* e.g., {"A", "B"}
    Shards,         \* Logical shards, e.g., {0, 1}
    Workers,        \* Physical CPU core workers, e.g., {1, 2}
    Connections,    \* Client connections, e.g., {1, 2}
    MaxQueueLen,    \* Bounded queue capacity per worker/connection
    MaxCmdsPerConn, \* Bound on pipelined commands per connection for model checking
    MaxMigEpoch     \* Bound on shard migration epochs

ASSUME
    /\ Cardinality(Shards) >= 1
    /\ Cardinality(Workers) >= 1
    /\ MaxQueueLen >= 1
    /\ MaxCmdsPerConn >= 1
    /\ MaxMigEpoch >= 1

NoValue  == "NIL"
NoWorker == 0

\* Deterministic keyed hash mapping (Tenant_ID, Key) -> Logical Shard_ID
ShardOf(t, k) ==
    LET N == Cardinality(Shards)
        idx == ((t * 31) + k) % N
    IN idx

VARIABLES
    shardOwner,     \* [Shards -> Workers] current authoritative worker
    migState,       \* [Shards -> {"Stable", "Draining"}]
    migTarget,      \* [Shards -> Workers \cup {NoWorker}]
    migEpoch,       \* [Shards -> 0..MaxMigEpoch]
    shardDb,        \* [Shards -> [Tenants -> [Keys -> Values \cup {NoValue}]]]
    connTenant,     \* [Connections -> Tenants] immutable authenticated tenant per connection
    connNextSeq,    \* [Connections -> 1..(MaxCmdsPerConn + 1)] next command sequence number
    connExecSeq,    \* [Connections -> 0..MaxCmdsPerConn] highest executed sequence number!
    connDelivered,  \* [Connections -> Seq(Nat)] sequence numbers delivered back to client
    workerInQ,      \* [Workers -> Seq(Request)] bounded per-worker incoming queue
    connOutQ        \* [Connections -> Seq(Response)] bounded per-connection response queue

vars == <<shardOwner, migState, migTarget, migEpoch, shardDb,
          connTenant, connNextSeq, connExecSeq, connDelivered,
          workerInQ, connOutQ>>

ChooseInitialWorker(s) ==
    LET W == Cardinality(Workers)
        \* Map shard 0..N-1 across Workers 1..W
    IN (s % W) + 1

ChooseConnTenant(c) ==
    LET T == Cardinality(Tenants)
    IN ((c - 1) % T) + 1

\* True iff worker w's incoming queue has any pending requests targeting shard s
HasInFlightForShard(w, s) ==
    \E i \in 1..Len(workerInQ[w]) : workerInQ[w][i].shard = s

\* True iff connection c currently has an uncompleted pipelined command ahead in flight
\* (Preserves strict per-connection command execution semantics & prevents pipelined overtaking!)
ConnHasInFlight(c) ==
    connExecSeq[c] < (connNextSeq[c] - 1)

\* Predicate defining whether worker w is currently permitted to mutate/read shard s
CanExecuteOnShard(w, s) ==
    /\ shardOwner[s] = w
    /\ (migState[s] = "Stable" \/ (migState[s] = "Draining" /\ HasInFlightForShard(w, s)))

-----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ shardOwner    = [s \in Shards |-> ChooseInitialWorker(s)]
    /\ migState      = [s \in Shards |-> "Stable"]
    /\ migTarget     = [s \in Shards |-> NoWorker]
    /\ migEpoch      = [s \in Shards |-> 0]
    /\ shardDb       = [s \in Shards |-> [t \in Tenants |-> [k \in Keys |-> NoValue]]]
    /\ connTenant    = [c \in Connections |-> ChooseConnTenant(c)]
    /\ connNextSeq   = [c \in Connections |-> 1]
    /\ connExecSeq   = [c \in Connections |-> 0]
    /\ connDelivered = [c \in Connections |-> <<>>]
    /\ workerInQ     = [w \in Workers |-> <<>>]
    /\ connOutQ      = [c \in Connections |-> <<>>]

-----------------------------------------------------------------------------
(* Request Admission, Routing, Backpressure, and Pipelined Ordering *)

\* Dispatch a command from connection c to the authoritative worker for ShardOf(t, k).
\* Notice:
\*   1. Bounded queue backpressure: admitted ONLY when Len(workerInQ[w]) < MaxQueueLen
\*      and Len(connOutQ[c]) < MaxQueueLen.
\*   2. Migration safety: while shard s is "Draining", new admissions pause (backpressure)
\*      until ownership transfer completes cleanly.
\*   3. Connection pipelined ordering: to prevent cross-worker pipelined commands on the
\*      same connection from overtaking an earlier command, dispatch waits if an earlier
\*      command on c has not yet linearized (or targets the same FIFO worker queue).
AdmitRequest(c, op, k, val) ==
    /\ connNextSeq[c] <= MaxCmdsPerConn
    /\ LET t   == connTenant[c]
           s   == ShardOf(t, k)
           w   == shardOwner[s]
           seq == connNextSeq[c]
           req == [conn   |-> c,
                   tenant |-> t,
                   seq    |-> seq,
                   shard  |-> s,
                   epoch  |-> migEpoch[s],
                   op     |-> op,
                   key    |-> k,
                   val    |-> val]
       IN /\ migState[s] = "Stable"
          /\ ~ConnHasInFlight(c)
          /\ Len(workerInQ[w]) < MaxQueueLen
          /\ Len(connOutQ[c]) < MaxQueueLen
          /\ workerInQ'   = [workerInQ EXCEPT ![w] = Append(@, req)]
          /\ connNextSeq' = [connNextSeq EXCEPT ![c] = @ + 1]
    /\ UNCHANGED <<shardOwner, migState, migTarget, migEpoch, shardDb,
                   connTenant, connExecSeq, connDelivered, connOutQ>>

-----------------------------------------------------------------------------
(* Worker Local Execution (Linearization Point) *)

ExecuteWorkerHead(w) ==
    /\ Len(workerInQ[w]) > 0
    /\ LET req == Head(workerInQ[w])
           c   == req.conn
           t   == req.tenant
           s   == req.shard
           k   == req.key
       IN /\ shardOwner[s] = w
          /\ req.epoch = migEpoch[s]
          /\ req.seq = connExecSeq[c] + 1
          /\ Len(connOutQ[c]) < MaxQueueLen
          /\ LET newVal == IF req.op = "SET" THEN req.val
                           ELSE IF req.op = "DEL" THEN NoValue
                           ELSE shardDb[s][t][k]
                 outVal == IF req.op = "GET" THEN shardDb[s][t][k] ELSE newVal
                 resp   == [conn   |-> c,
                            tenant |-> t,
                            seq    |-> req.seq,
                            shard  |-> s,
                            op     |-> req.op,
                            res    |-> outVal]
             IN /\ shardDb'     = [shardDb EXCEPT ![s][t][k] = newVal]
                /\ workerInQ'   = [workerInQ EXCEPT ![w] = Tail(@)]
                /\ connExecSeq' = [connExecSeq EXCEPT ![c] = req.seq]
                /\ connOutQ'    = [connOutQ EXCEPT ![c] = Append(@, resp)]
    /\ UNCHANGED <<shardOwner, migState, migTarget, migEpoch, connTenant, connNextSeq, connDelivered>>

-----------------------------------------------------------------------------
(* Client Response Delivery *)

DeliverResponse(c) ==
    /\ Len(connOutQ[c]) > 0
    /\ LET resp == Head(connOutQ[c])
       IN /\ resp.conn = c
          /\ resp.tenant = connTenant[c]
          /\ connOutQ'      = [connOutQ EXCEPT ![c] = Tail(@)]
          /\ connDelivered' = [connDelivered EXCEPT ![c] = Append(@, resp.seq)]
    /\ UNCHANGED <<shardOwner, migState, migTarget, migEpoch, shardDb,
                   connTenant, connNextSeq, connExecSeq, workerInQ>>

-----------------------------------------------------------------------------
(* Controlled Shard Migration Protocol (Section 7 & 20) *)

\* Phase 1: Put shard s into Draining state so old owner drains queued requests
BeginShardMigration(s, newW) ==
    /\ migState[s] = "Stable"
    /\ migEpoch[s] < MaxMigEpoch
    /\ newW # shardOwner[s]
    /\ migState'  = [migState EXCEPT ![s] = "Draining"]
    /\ migTarget' = [migTarget EXCEPT ![s] = newW]
    /\ UNCHANGED <<shardOwner, migEpoch, shardDb, connTenant, connNextSeq,
                   connExecSeq, connDelivered, workerInQ, connOutQ>>

\* Phase 2: Once old owner has zero in-flight requests for s, atomically transfer ownership
CompleteShardMigration(s) ==
    /\ migState[s] = "Draining"
    /\ LET oldW == shardOwner[s]
           newW == migTarget[s]
       IN /\ ~HasInFlightForShard(oldW, s)
          /\ shardOwner' = [shardOwner EXCEPT ![s] = newW]
          /\ migState'   = [migState EXCEPT ![s] = "Stable"]
          /\ migTarget'  = [migTarget EXCEPT ![s] = NoWorker]
          /\ migEpoch'   = [migEpoch EXCEPT ![s] = @ + 1]
    /\ UNCHANGED <<shardDb, connTenant, connNextSeq, connExecSeq,
                   connDelivered, workerInQ, connOutQ>>

-----------------------------------------------------------------------------
(* Next-State Relation & Fairness *)

\* Explicit finite-model quiescent termination ONLY when all admitted commands
\* have been delivered, all queues are drained, all shards are Stable, and bounds reached.
\* Any intermediate queue or migration wedge will STILL trigger TLC deadlock detection!
WorkloadQuiescentAtBound ==
    /\ \A c \in Connections :
        /\ connNextSeq[c] = MaxCmdsPerConn + 1
        /\ Len(connDelivered[c]) = MaxCmdsPerConn
        /\ Len(connOutQ[c]) = 0
    /\ \A w \in Workers : Len(workerInQ[w]) = 0
    /\ \A s \in Shards : migState[s] = "Stable" /\ migEpoch[s] = MaxMigEpoch
    /\ UNCHANGED vars

Next ==
    \/ \E c \in Connections, k \in Keys, v \in Values : AdmitRequest(c, "SET", k, v)
    \/ \E c \in Connections, k \in Keys : AdmitRequest(c, "GET", k, NoValue)
    \/ \E c \in Connections, k \in Keys : AdmitRequest(c, "DEL", k, NoValue)
    \/ \E w \in Workers : ExecuteWorkerHead(w)
    \/ \E c \in Connections : DeliverResponse(c)
    \/ \E s \in Shards, w \in Workers : BeginShardMigration(s, w)
    \/ \E s \in Shards : CompleteShardMigration(s)
    \/ WorkloadQuiescentAtBound

Fairness ==
    /\ \A w \in Workers : WF_vars(ExecuteWorkerHead(w))
    /\ \A c \in Connections : WF_vars(DeliverResponse(c))
    /\ \A s \in Shards : WF_vars(CompleteShardMigration(s))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Safety Invariants *)

TypeOK ==
    /\ shardOwner  \in [Shards -> Workers]
    /\ migState    \in [Shards -> {"Stable", "Draining"}]
    /\ migTarget   \in [Shards -> Workers \cup {NoWorker}]
    /\ migEpoch    \in [Shards -> 0..MaxMigEpoch]
    /\ connTenant  \in [Connections -> Tenants]
    /\ connNextSeq \in [Connections -> 1..(MaxCmdsPerConn + 1)]
    /\ connExecSeq \in [Connections -> 0..MaxCmdsPerConn]

\* 1. Single Authoritative Owner (Zero Split-Brain):
\*    At most ONE physical worker can ever execute operations on logical shard s,
\*    and no queued request for shard s ever sits in a non-owner worker's queue!
SingleAuthoritativeOwnerInvariant ==
    /\ \A s \in Shards :
        Cardinality({w \in Workers : CanExecuteOnShard(w, s)}) <= 1
    /\ \A w \in Workers :
        \A i \in 1..Len(workerInQ[w]) :
            LET req == workerInQ[w][i]
            IN /\ shardOwner[req.shard] = w
               /\ req.epoch = migEpoch[req.shard]
               /\ req.shard = ShardOf(req.tenant, req.key)

\* 2. Bounded Queues (Explicit Backpressure, Zero Overflow):
BoundedQueuesInvariant ==
    /\ \A w \in Workers : Len(workerInQ[w]) <= MaxQueueLen
    /\ \A c \in Connections : Len(connOutQ[c]) <= MaxQueueLen

\* 3. Tenant Attribution & Response Isolation across Queues:
\*    Requests and responses are never misattributed to another connection or tenant.
QueueTenantAttributionInvariant ==
    /\ \A w \in Workers :
        \A i \in 1..Len(workerInQ[w]) :
            workerInQ[w][i].tenant = connTenant[workerInQ[w][i].conn]
    /\ \A c \in Connections :
        \A i \in 1..Len(connOutQ[c]) :
            /\ connOutQ[c][i].conn = c
            /\ connOutQ[c][i].tenant = connTenant[c]

\* 4. Connection-Level Strict Ordering (No Pipelined Overtaking):
\*    Delivered sequence numbers on every connection c are strictly 1, 2, ..., k.
ConnectionOrderingInvariant ==
    \A c \in Connections :
        \A i \in 1..Len(connDelivered[c]) :
            connDelivered[c][i] = i

\* 5. Shard Key Locality:
\*    Key (t, k) is ONLY ever stored in its designated logical shard ShardOf(t, k).
ShardKeyLocalityInvariant ==
    \A s \in Shards, t \in Tenants, k \in Keys :
        (shardDb[s][t][k] # NoValue) => (s = ShardOf(t, k))

-----------------------------------------------------------------------------
(* Liveness Properties (under Weak Fairness) *)

\* Every admitted command eventually completes and delivers its response,
\* and every initiated shard migration eventually completes!
AllAdmittedEventuallyDelivered ==
    \A c \in Connections, n \in 1..MaxCmdsPerConn :
        (connNextSeq[c] > n) ~> (Len(connDelivered[c]) >= n)

MigrationsEventuallyComplete ==
    \A s \in Shards :
        (migState[s] = "Draining") ~> (migState[s] = "Stable")

=============================================================================
