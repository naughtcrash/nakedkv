------------------------------------------------------------------------------
--  NakedKV_Workers — Bounded Queues, RESP2/RESP3, Multi-Key & Transactions --
--  Implements Sections 3, 6, 7, 11, 12, 18, 20 (SPARK_Mode => On)          --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;          use Interfaces;
with NakedKV_Types;       use NakedKV_Types;
with NakedKV_Tenancy;     use NakedKV_Tenancy;
with NakedKV_Auth;        use NakedKV_Auth;
with NakedKV_Sharding;    use NakedKV_Sharding;
with NakedKV_Placement;   use NakedKV_Placement;
with NakedKV_Scheduler;   use NakedKV_Scheduler;
with NakedKV_Replication; use NakedKV_Replication;
with NakedKV_Metrics;     use NakedKV_Metrics;
with NakedKV_Engine;      use NakedKV_Engine;
with NakedKV_Structures;  use NakedKV_Structures;
with NakedKV_PubSub;      use NakedKV_PubSub;
with NakedKV_RESP;        use NakedKV_RESP;

package NakedKV_Workers is
   pragma Preelaborate;

   Max_Queue_Depth : constant := 32;
   subtype Queue_Count_Type is Natural range 0 .. Max_Queue_Depth;
   subtype Queue_Slot_Index is Positive range 1 .. Max_Queue_Depth;

   type Queued_Op_Kind is
     (QOp_Get,
      QOp_Set,
      QOp_Del,
      QOp_Exists,
      QOp_SetNX,
      QOp_GetDel,
      QOp_IncrBy);

   type Queued_Request is record
      Valid      : Boolean        := False;
      Conn_ID    : Natural        := 0;
      Seq_Num    : Unsigned_64    := 0;
      Tenant     : Tenant_ID      := 1;
      Epoch      : Epoch_Type     := 0;
      Target_Shd : Shard_ID       := 0;
      Kind       : Queued_Op_Kind := QOp_Get;
      Key        : Key_Type       := Zero_Key_Record;
      Val        : Value_Type     := Empty_Value;
      Delta_I64  : Integer_64     := 0;
      Expire_At  : Tick_Type      := No_Expiration;
   end record;

   Empty_Request : constant Queued_Request := (others => <>);

   type Request_Ring_Array is array (Queue_Slot_Index) of Queued_Request;

   --  Bounded FIFO Ring Queue per Worker Core (Section 7 & 18):
   --    Proves no silent overwrite, no out-of-bounds, and exact tenant attribution!
   type Bounded_Request_Queue is record
      Head  : Queue_Slot_Index   := 1;
      Tail  : Queue_Slot_Index   := 1;
      Count : Queue_Count_Type   := 0;
      Ring  : Request_Ring_Array := (others => Empty_Request);
   end record;

   function Next_Ring_Idx (Idx : Queue_Slot_Index) return Queue_Slot_Index is
     (if Idx = Max_Queue_Depth then 1 else Idx + 1);

   function Queue_Is_Full (Q : Bounded_Request_Queue) return Boolean is
     (Q.Count = Max_Queue_Depth);

   function Queue_Is_Empty (Q : Bounded_Request_Queue) return Boolean is
     (Q.Count = 0);

   --  Verified Enqueue with Explicit Backpressure (Status_Queue_Full)
   procedure Enqueue_Request
     (Q      : in out Bounded_Request_Queue;
      Req    : Queued_Request;
      Status : out Op_Status)
     with Pre  => Req.Valid,
          Post => (if Q'Old.Count = Max_Queue_Depth then
                     Status = Status_Queue_Full and then Q = Q'Old
                   else
                     Status = Status_OK
                     and then Q.Count = Q'Old.Count + 1
                     and then Q.Head = Q'Old.Head
                     and then Q.Ring (Q'Old.Tail) = Req
                     and then Q.Ring (Q'Old.Tail).Tenant = Req.Tenant
                     and then (for all I in Queue_Slot_Index =>
                                 (if I /= Q'Old.Tail then
                                    Q.Ring (I) = Q'Old.Ring (I))));

   --  Verified Dequeue with Immediate Slot Zeroization (Memory Reuse Isolation!)
   procedure Dequeue_Request
     (Q       : in out Bounded_Request_Queue;
      Has_Req : out Boolean;
      Req_Out : out Queued_Request)
     with Post => (if Q'Old.Count = 0 then
                     not Has_Req and then Q = Q'Old
                   else
                     Has_Req
                     and then Q.Count = Q'Old.Count - 1
                     and then Req_Out = Q'Old.Ring (Q'Old.Head)
                     and then Req_Out.Tenant = Q'Old.Ring (Q'Old.Head).Tenant
                     and then not Q.Ring (Q'Old.Head).Valid);

   ---------------------------------------------------------------------------
   --  Hardware-Independent Sharded Multicore Database Instance             --
   --  Shared verbatim by Host (E2) and Bare-Metal x86-64 (M3..M15)!        --
   ---------------------------------------------------------------------------
   type Shard_Store_Array is array (Shard_ID) of Shard_Store;
   type Worker_Queue_Array is array (Core_ID) of Bounded_Request_Queue;

   type NakedKV_Instance is record
      Tenants    : Tenant_Registry;
      Auth       : Auth_Manager;
      Routing    : Routing_Config;
      Placement  : Cluster_Placement;
      DRR        : DRR_Scheduler;
      Repl       : Replication_Controller;
      Metrics    : Metrics_Ledger;
      Shards     : Shard_Store_Array;
      Structures : Struct_Arena;
      PubSub     : PubSub_Bus;
      Queues     : Worker_Queue_Array;
   end record;

   function Instance_Well_Formed (Inst : NakedKV_Instance) return Boolean is
     (Registry_Well_Formed (Inst.Tenants)
      and then Config_Well_Formed (Inst.Routing)
      and then DRR_Well_Formed (Inst.DRR)
      and then Struct_Arena_Well_Formed (Inst.Structures)
      and then PubSub_Well_Formed (Inst.PubSub)
      and then (for all S in Shard_ID => Store_Well_Formed (Inst.Shards (S))));

   procedure Init_Instance
     (Inst       : in out NakedKV_Instance;
      Num_Shards : Active_Shard_Count := 4;
      Num_Cores  : Active_Core_Count  := 4;
      Local_Node : Node_ID            := 1)
     with Post => Instance_Well_Formed (Inst);

   --  Execute a parsed RESP2/RESP3 command under the connection's Session_Context,
   --  enforcing RBAC, Lifecycle Epoch, Token-Bucket/Work/Byte Quota, Logical Shard
   --  Routing, Cross-Shard MSET/MGET Atomicity, MULTI/EXEC/DISCARD, Structured
   --  Data Types, Tenant-Isolated Pub/Sub, and Verified Storage Engine Contracts.
   procedure Execute_Command
     (Inst       : in out NakedKV_Instance;
      Session    : in out Session_Context;
      Cmd        : Parsed_Command;
      Now_Ticks  : Tick_Type;
      Wire_Bytes : Natural;
      Resp       : out Encoded_Response)
     with Pre  => Instance_Well_Formed (Inst)
                  and then Cmd.Argc in 1 .. Max_Args
                  and then Wire_Bytes <= 65_536,
          Post => Instance_Well_Formed (Inst)
                  and then Resp.Len in 1 .. Max_Wire_Resp;

end NakedKV_Workers;
