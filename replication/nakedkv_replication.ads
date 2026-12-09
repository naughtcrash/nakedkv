------------------------------------------------------------------------------
--  NakedKV_Replication — Verified Fencing Tokens & Split-Brain Prevention  --
--  Implements Section 24 Foundational Safety Contracts (SPARK_Mode => On)  --
--  Note: NakedKV v0.1 is an explicitly volatile single-node appliance;     --
--  this package establishes the verified epoch/fencing state machine for   --
--  M13 primary-replica replication without inventing ad-hoc consensus.     --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;    use Interfaces;
with NakedKV_Types; use NakedKV_Types;

package NakedKV_Replication is
   pragma Pure;

   type Node_Role is (Role_Standalone_Volatile, Role_Primary, Role_Replica, Role_Fenced_Off);

   type Replication_State is record
      Role             : Node_Role   := Role_Standalone_Volatile;
      Leadership_Epoch : Unsigned_64 := 0;
      Fencing_Token    : Unsigned_64 := 0;
      Applied_Seq_No   : Unsigned_64 := 0;
   end record;

   type Replication_Record is record
      Leader_Epoch : Unsigned_64 := 0;
      Fencing_Tok  : Unsigned_64 := 0;
      Seq_No       : Unsigned_64 := 0;
      Tenant       : Tenant_ID   := 1;
   end record;

   --  Split-Brain Write Gate:
   --    A node may accept direct client mutations ONLY when Standalone_Volatile
   --    or Primary with Fencing_Token >= Min_Required_Token.
   function Can_Accept_Client_Write
     (State              : Replication_State;
      Min_Required_Token : Unsigned_64) return Boolean
   is
     (State.Role = Role_Standalone_Volatile
      or else (State.Role = Role_Primary
               and then State.Fencing_Token >= Min_Required_Token));

   --  Replica Stream Ordering & Fencing Validation:
   --    Rejects stale leaders (Leader_Epoch < State.Leadership_Epoch) and
   --    out-of-order sequence numbers (Seq_No /= Applied_Seq_No + 1).
   procedure Apply_Replication_Header
     (State    : in out Replication_State;
      Rec      : Replication_Record;
      Accepted : out Boolean)
     with Post =>
       (if Accepted then
          State.Role = Role_Replica
          and then Rec.Leader_Epoch >= State'Old.Leadership_Epoch
          and then State.Leadership_Epoch = Rec.Leader_Epoch
          and then State.Fencing_Token = Rec.Fencing_Tok
          and then State.Applied_Seq_No = State'Old.Applied_Seq_No + 1
        else
          State = State'Old);

end NakedKV_Replication;
