pragma SPARK_Mode (On);

package body NakedKV_Replication is

   procedure Configure_Replication_Role
     (Ctrl      : in out Replication_Controller;
      New_Role  : Node_Role;
      New_Epoch : Unsigned_64;
      New_Token : Unsigned_64;
      Accepted  : out Boolean)
   is
   begin
      if New_Epoch < Ctrl.Leadership_Epoch
        or else New_Token < Ctrl.Min_Fencing_Token
      then
         Accepted := False;
         return;
      end if;

      Ctrl.Role              := New_Role;
      Ctrl.Leadership_Epoch  := New_Epoch;
      Ctrl.Fencing_Token     := New_Token;
      Ctrl.Min_Fencing_Token := New_Token;

      --  If promoted from Replica to Primary, continue sequence from Applied_Seq_No + 1
      if New_Role = Role_Primary
        and then Ctrl.Applied_Seq_No < Unsigned_64'Last
        and then Ctrl.Next_Primary_Seq <= Ctrl.Applied_Seq_No
      then
         Ctrl.Next_Primary_Seq := Ctrl.Applied_Seq_No + 1;
      end if;

      Accepted := True;
   end Configure_Replication_Role;

   procedure Fence_Deposed_Node
     (Ctrl         : in out Replication_Controller;
      Higher_Token : Unsigned_64)
   is
   begin
      if Higher_Token > Ctrl.Min_Fencing_Token then
         Ctrl.Min_Fencing_Token := Higher_Token;
      end if;
      if Higher_Token > Ctrl.Fencing_Token then
         Ctrl.Role := Role_Fenced_Off;
      end if;
   end Fence_Deposed_Node;

   procedure Append_Primary_Log
     (Ctrl      : in out Replication_Controller;
      Tenant    : Tenant_ID;
      Op        : Repl_Op_Kind;
      Key       : Key_Type;
      Val       : Value_Type;
      Expire_At : Tick_Type)
   is
      Seq  : Unsigned_64;
      Slot : Repl_Slot_Index;
   begin
      if Ctrl.Role /= Role_Primary
        or else Ctrl.Next_Primary_Seq = Unsigned_64'Last
      then
         return;
      end if;

      Seq  := Ctrl.Next_Primary_Seq;
      Slot := Repl_Slot_Index (Natural ((Seq - 1) mod Unsigned_64 (Max_Repl_Log_Entries)) + 1);

      Ctrl.Log_Ring (Slot) :=
        (Valid        => True,
         Leader_Epoch => Ctrl.Leadership_Epoch,
         Fencing_Tok  => Ctrl.Fencing_Token,
         Seq_No       => Seq,
         Tenant       => Tenant,
         Op           => Op,
         Key          => Key,
         Val          => Val,
         Expire_At    => Expire_At);

      Ctrl.Applied_Seq_No   := Seq;
      Ctrl.Next_Primary_Seq := Seq + 1;
   end Append_Primary_Log;

   procedure Fetch_Log_By_Seq
     (Ctrl   : Replication_Controller;
      Seq_No : Unsigned_64;
      Found  : out Boolean;
      Rec    : out Replication_Record)
   is
      Slot : Repl_Slot_Index;
   begin
      Found := False;
      Rec   := Empty_Repl_Record;
      if Seq_No = 0 then
         return;
      end if;

      Slot := Repl_Slot_Index (Natural ((Seq_No - 1) mod Unsigned_64 (Max_Repl_Log_Entries)) + 1);
      if Ctrl.Log_Ring (Slot).Valid
        and then Ctrl.Log_Ring (Slot).Seq_No = Seq_No
      then
         Rec   := Ctrl.Log_Ring (Slot);
         Found := True;
      end if;
   end Fetch_Log_By_Seq;

   procedure Validate_And_Advance_Replica
     (Ctrl     : in out Replication_Controller;
      Epoch    : Unsigned_64;
      Token    : Unsigned_64;
      Seq_No   : Unsigned_64;
      Accepted : out Boolean)
   is
   begin
      if Ctrl.Role /= Role_Replica
        or else Epoch < Ctrl.Leadership_Epoch
        or else Token < Ctrl.Min_Fencing_Token
        or else Ctrl.Applied_Seq_No = Unsigned_64'Last
        or else Seq_No /= Ctrl.Applied_Seq_No + 1
      then
         Accepted := False;
         return;
      end if;

      Ctrl.Leadership_Epoch  := Epoch;
      Ctrl.Fencing_Token     := Token;
      Ctrl.Min_Fencing_Token := Token;
      Ctrl.Applied_Seq_No    := Ctrl.Applied_Seq_No + 1;
      Accepted               := True;
   end Validate_And_Advance_Replica;

end NakedKV_Replication;
