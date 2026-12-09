------------------------ MODULE ReplicationFailover ------------------------
(***************************************************************************)
(* System-level formal specification of NakedKV Multi-Node Primary-Replica *)
(* Replication, Monotonic Leadership Epochs, Fencing Tokens, Split-Brain   *)
(* Prevention, Ordered Tenant-Aware Streams, and Failover (M13 / Sec 24).  *)
(*                                                                         *)
(* Corresponds to NakedKV Ada/SPARK package:                               *)
(*   - NakedKV_Replication  (Replication log ring, fencing gate, failover) *)
(***************************************************************************)

EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
    Nodes,          \* Physical NakedKV bare-metal nodes, e.g., {1, 2}
    Tenants,        \* Customer tenants, e.g., {1, 2}
    Keys,           \* Keys, e.g., {"k1"}
    Values,         \* Values, e.g., {"v1", "v2"}
    MaxLogLen,      \* Bound on replication stream length for model checking
    MaxLeaderEpoch  \* Bound on leadership failovers

ASSUME
    /\ Cardinality(Nodes) >= 2
    /\ MaxLogLen >= 1
    /\ MaxLeaderEpoch >= 1

NoValue       == "NIL"
InitialLeader == CHOOSE n \in Nodes : TRUE

VARIABLES
    coordEpoch,     \* Authoritative control-plane leadership epoch
    coordToken,     \* Authoritative monotonic fencing token
    coordLeader,    \* Current authoritative primary Node_ID
    nodeRole,       \* [Nodes -> {"Primary", "Replica", "Fenced"}]
    nodeEpoch,      \* [Nodes -> 1..MaxLeaderEpoch]
    nodeToken,      \* [Nodes -> 1..MaxLeaderEpoch]
    nodeDb,         \* [Nodes -> [Tenants -> [Keys -> Values \cup {NoValue}]]]
    nodeLog,        \* [Nodes -> Seq(ReplRecord)]
    appliedSeq,     \* [Nodes -> 0..MaxLogLen]
    committedLog    \* Ghost history of acknowledged writes under synchronous fencing

vars == <<coordEpoch, coordToken, coordLeader, nodeRole, nodeEpoch,
          nodeToken, nodeDb, nodeLog, appliedSeq, committedLog>>

CanAcceptWrite(n) ==
    /\ nodeRole[n] = "Primary"
    /\ nodeToken[n] >= coordToken
    /\ nodeEpoch[n] = coordEpoch

-----------------------------------------------------------------------------
(* Initial State: Node InitialLeader is Primary at Epoch 1, Token 1 *)

Init ==
    /\ coordEpoch   = 1
    /\ coordToken   = 1
    /\ coordLeader  = InitialLeader
    /\ nodeRole     = [n \in Nodes |-> IF n = InitialLeader THEN "Primary" ELSE "Replica"]
    /\ nodeEpoch    = [n \in Nodes |-> 1]
    /\ nodeToken    = [n \in Nodes |-> 1]
    /\ nodeDb       = [n \in Nodes |-> [t \in Tenants |-> [k \in Keys |-> NoValue]]]
    /\ nodeLog      = [n \in Nodes |-> <<>>]
    /\ appliedSeq   = [n \in Nodes |-> 0]
    /\ committedLog = <<>>

-----------------------------------------------------------------------------
(* Primary Write Admission (Fenced against Split-Brain!) *)

PrimaryAcceptWrite(n, t, k, v) ==
    /\ CanAcceptWrite(n)
    /\ Len(nodeLog[n]) < MaxLogLen
    /\ LET nextSeq == Len(nodeLog[n]) + 1
           rec     == [epoch  |-> nodeEpoch[n],
                       token  |-> nodeToken[n],
                       seq    |-> nextSeq,
                       tenant |-> t,
                       key    |-> k,
                       val    |-> v]
       IN /\ nodeLog'      = [nodeLog EXCEPT ![n] = Append(@, rec)]
          /\ nodeDb'       = [nodeDb EXCEPT ![n][t][k] = v]
          /\ appliedSeq'   = [appliedSeq EXCEPT ![n] = nextSeq]
          /\ committedLog' = Append(committedLog, rec)
    /\ UNCHANGED <<coordEpoch, coordToken, coordLeader, nodeRole, nodeEpoch, nodeToken>>

-----------------------------------------------------------------------------
(* Ordered Tenant-Aware Replication Stream (Primary -> Replica) *)

ReplicateStep(src, dst) ==
    /\ src # dst
    /\ nodeRole[dst] = "Replica"
    /\ appliedSeq[dst] < Len(nodeLog[src])
    /\ LET nextIdx == appliedSeq[dst] + 1
           rec     == nodeLog[src][nextIdx]
       IN \* Replica fencing check: rejects any record from a stale leader/token!
          /\ rec.epoch >= nodeEpoch[dst]
          /\ rec.token >= nodeToken[dst]
          /\ rec.seq = nextIdx
          /\ nodeEpoch'  = [nodeEpoch EXCEPT ![dst] = rec.epoch]
          /\ nodeToken'  = [nodeToken EXCEPT ![dst] = rec.token]
          /\ nodeLog'    = [nodeLog EXCEPT ![dst] = Append(@, rec)]
          /\ nodeDb'     = [nodeDb EXCEPT ![dst][rec.tenant][rec.key] = rec.val]
          /\ appliedSeq' = [appliedSeq EXCEPT ![dst] = nextIdx]
    /\ UNCHANGED <<coordEpoch, coordToken, coordLeader, nodeRole, committedLog>>

-----------------------------------------------------------------------------
(* Fenced Failover & Old-Primary Demotion / Resync *)

\* Promote a caught-up replica to Primary with strictly higher Epoch & Fencing Token.
\* Notice: Even if oldLeader still temporarily thinks nodeRole[oldLeader] = "Primary"
\* during a network delay, coordToken' = coordToken + 1 IMMEDIATELY strips oldLeader
\* of CanAcceptWrite(oldLeader) and prevents replicas from accepting stale records!
PromoteReplicaFailover(newLeader) ==
    /\ newLeader # coordLeader
    /\ coordEpoch < MaxLeaderEpoch
    /\ nodeRole[newLeader] = "Replica"
    /\ appliedSeq[newLeader] = Len(committedLog)
    /\ LET newEp  == coordEpoch + 1
           newTok == coordToken + 1
       IN /\ coordEpoch'  = newEp
          /\ coordToken'  = newTok
          /\ coordLeader' = newLeader
          \* Note: old leader's local nodeRole may NOT yet be updated (simulating partition!),
          \* proving fencing token alone prevents split-brain writes!
          /\ nodeRole'    = [nodeRole EXCEPT ![newLeader] = "Primary"]
          /\ nodeEpoch'   = [nodeEpoch EXCEPT ![newLeader] = newEp]
          /\ nodeToken'   = [nodeToken EXCEPT ![newLeader] = newTok]
    /\ UNCHANGED <<nodeDb, nodeLog, appliedSeq, committedLog>>

\* Partition heals: deposed old primary discovers higher fencing token and transitions to Replica
FenceAndRejoinOldPrimary(n) ==
    /\ n # coordLeader
    /\ nodeToken[n] < coordToken
    /\ appliedSeq[n] = Len(nodeLog[n])
    /\ Len(nodeLog[n]) <= Len(nodeLog[coordLeader])
    /\ nodeRole'  = [nodeRole EXCEPT ![n] = "Replica"]
    /\ nodeEpoch' = [nodeEpoch EXCEPT ![n] = coordEpoch]
    /\ nodeToken' = [nodeToken EXCEPT ![n] = coordToken]
    /\ UNCHANGED <<coordEpoch, coordToken, coordLeader, nodeDb, nodeLog, appliedSeq, committedLog>>

\* Explicit finite-model quiescent termination once log & epoch bounds are exhausted
ReplicationBoundQuiescent ==
    /\ Len(committedLog) = MaxLogLen
    /\ coordEpoch = MaxLeaderEpoch
    /\ \A n \in Nodes :
        /\ appliedSeq[n] = MaxLogLen
        /\ nodeToken[n] = coordToken
        /\ (n = coordLeader => nodeRole[n] = "Primary")
        /\ (n # coordLeader => nodeRole[n] = "Replica")
    /\ UNCHANGED vars

Next ==
    \/ \E n \in Nodes, t \in Tenants, k \in Keys, v \in Values : PrimaryAcceptWrite(n, t, k, v)
    \/ \E s, d \in Nodes : ReplicateStep(s, d)
    \/ \E n \in Nodes : PromoteReplicaFailover(n)
    \/ \E n \in Nodes : FenceAndRejoinOldPrimary(n)
    \/ ReplicationBoundQuiescent

Fairness ==
    /\ \A s, d \in Nodes : WF_vars(ReplicateStep(s, d))
    /\ \A n \in Nodes : WF_vars(FenceAndRejoinOldPrimary(n))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Safety Invariants *)

TypeOK ==
    /\ coordEpoch  \in 1..MaxLeaderEpoch
    /\ coordToken  \in 1..MaxLeaderEpoch
    /\ coordLeader \in Nodes
    /\ nodeRole    \in [Nodes -> {"Primary", "Replica", "Fenced"}]
    /\ nodeEpoch   \in [Nodes -> 1..MaxLeaderEpoch]
    /\ nodeToken   \in [Nodes -> 1..MaxLeaderEpoch]

\* 1. Split-Brain Prevention: At most ONE node can ever accept client writes,
\*    even when an un-notified old primary still believes nodeRole[old] = "Primary"!
NoSplitBrainInvariant ==
    Cardinality({n \in Nodes : CanAcceptWrite(n)}) <= 1

\* 2. Monotonic Log & No Lost Committed Writes on Authoritative Leader:
NoLostCommittedWritesInvariant ==
    /\ nodeLog[coordLeader] = committedLog
    /\ \A n \in Nodes :
        \A i \in 1..Len(nodeLog[n]) :
            /\ nodeLog[n][i].seq = i
            /\ nodeLog[n][i] = committedLog[i]

\* 3. Replica State Convergence: Any node caught up to committedLog has identical
\*    multi-tenant key-value state to the authoritative Primary!
ReplicaConvergenceInvariant ==
    \A n \in Nodes :
        (appliedSeq[n] = Len(committedLog)) =>
            (nodeDb[n] = nodeDb[coordLeader])

=============================================================================
