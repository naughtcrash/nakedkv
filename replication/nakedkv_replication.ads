------------------------------------------------------------------------------
--  NakedKV_Replication — Verified Primary-Replica Stream, Fencing & HA     --
--  Implements Section 24 & Milestone M13 (SPARK_Mode => On)                --
--  Corresponds directly to verification/tla/ReplicationFailover.tla        --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;    use Interfaces;
with NakedKV_Types; use NakedKV_Types;

package NakedKV_Replication is
   pragma Pure;

   type Node_Role is
     (Role_Standalone_Volatile,
      Role_Primary,
      Role_Replica,
      Role_Fenced_Off);

   type Repl_Op_Kind is
     (ROp_None,
      ROp_Set,
      ROp_Del,
      ROp_Flush_Tenant);

   Max_Repl_Log_Entries : constant := 128;
   subtype Repl_Slot_Index is Positive range 1 .. Max_Repl_Log_Entries;

   type Replication_Record is record
      Valid        : Boolean      := False;
      Leader_Epoch : Unsigned_64  := 0;
      Fencing_Tok  : Unsigned_64  := 0;
      Seq_No       : Unsigned_64  := 0;
      Tenant       : Tenant_ID    := 1;
      Op           : Repl_Op_Kind := ROp_None;
      Key          : Key_Type     := Zero_Key_Record;
      Val          : Value_Type   := Empty_Value;
      Expire_At    : Tick_Type    := No_Expiration;
   end record;

   Empty_Repl_Record : constant Replication_Record :=
     (Valid        => False,
      Leader_Epoch => 0,
      Fencing_Tok  => 0,
      Seq_No       => 0,
      Tenant       => 1,
      Op           => ROp_None,
      Key          => (Bytes => (others => 0), Len => 1),
      Val          => (Bytes => (others => 0), Len => 0),
      Expire_At    => No_Expiration);

   type Repl_Ring_Array is array (Repl_Slot_Index) of Replication_Record;

   type Replication_Controller is record
      Role              : Node_Role       := Role_Standalone_Volatile;
      Leadership_Epoch  : Unsigned_64     := 1;
      Fencing_Token     : Unsigned_64     := 1;
      Min_Fencing_Token : Unsigned_64     := 1;
      Next_Primary_Seq  : Unsigned_64     := 1;
      Applied_Seq_No    : Unsigned_64     := 0;
      Log_Ring          : Repl_Ring_Array := (others => Empty_Repl_Record);
   end record;

   --  Split-Brain Write Gate (matches CanAcceptWrite in ReplicationFailover.tla):
   --    Rejects writes if Replica, Fenced_Off, or Fencing_Token < Min_Fencing_Token.
   function Can_Accept_Client_Write
     (Ctrl : Replication_Controller) return Boolean
   is
     (Ctrl.Role = Role_Standalone_Volatile
      or else (Ctrl.Role = Role_Primary
               and then Ctrl.Fencing_Token >= Ctrl.Min_Fencing_Token));

   --  Administrative Role & Fencing Configuration:
   --    Never permits Min_Fencing_Token to move backward!
   procedure Configure_Replication_Role
     (Ctrl      : in out Replication_Controller;
      New_Role  : Node_Role;
      New_Epoch : Unsigned_64;
      New_Token : Unsigned_64;
      Accepted  : out Boolean)
     with Post =>
       Ctrl.Min_Fencing_Token >= Ctrl'Old.Min_Fencing_Token
       and then (if Accepted then
                   Ctrl.Role = New_Role
                   and then Ctrl.Leadership_Epoch = New_Epoch
                   and then Ctrl.Fencing_Token = New_Token
                   and then Ctrl.Min_Fencing_Token = New_Token
                 else
                   Ctrl = Ctrl'Old);

   --  Immediate Fencing Action: strips deposed primary of write authority
   procedure Fence_Deposed_Node
     (Ctrl         : in out Replication_Controller;
      Higher_Token : Unsigned_64)
     with Post =>
       Ctrl.Min_Fencing_Token >= Ctrl'Old.Min_Fencing_Token
       and then (if Higher_Token > Ctrl'Old.Fencing_Token then
                   not Can_Accept_Client_Write (Ctrl));

   --  Append committed primary mutation to bounded circular replication stream
   procedure Append_Primary_Log
     (Ctrl      : in out Replication_Controller;
      Tenant    : Tenant_ID;
      Op        : Repl_Op_Kind;
      Key       : Key_Type;
      Val       : Value_Type;
      Expire_At : Tick_Type)
     with Pre  => Op /= ROp_None,
          Post => Ctrl.Role = Ctrl'Old.Role
                  and then Ctrl.Fencing_Token = Ctrl'Old.Fencing_Token
                  and then Ctrl.Min_Fencing_Token = Ctrl'Old.Min_Fencing_Token;

   --  Lookup buffered replication entry by monotonic Seq_No
   procedure Fetch_Log_By_Seq
     (Ctrl   : Replication_Controller;
      Seq_No : Unsigned_64;
      Found  : out Boolean;
      Rec    : out Replication_Record)
     with Post => (if Found then Rec.Valid and then Rec.Seq_No = Seq_No);

   --  Replica Stream Ordering & Fencing Gate:
   --    Accepts iff Role = Role_Replica, Leader_Epoch >= Leadership_Epoch,
   --    Fencing_Tok >= Min_Fencing_Token, and Seq_No = Applied_Seq_No + 1.
   procedure Validate_And_Advance_Replica
     (Ctrl     : in out Replication_Controller;
      Epoch    : Unsigned_64;
      Token    : Unsigned_64;
      Seq_No   : Unsigned_64;
      Accepted : out Boolean)
     with Post =>
       (if Accepted then
          Ctrl.Role = Role_Replica
          and then Epoch >= Ctrl'Old.Leadership_Epoch
          and then Token >= Ctrl'Old.Min_Fencing_Token
          and then Ctrl.Leadership_Epoch = Epoch
          and then Ctrl.Fencing_Token = Token
          and then Ctrl.Min_Fencing_Token = Token
          and then Ctrl.Applied_Seq_No = Ctrl'Old.Applied_Seq_No + 1
        else
          Ctrl = Ctrl'Old);

end NakedKV_Replication;
