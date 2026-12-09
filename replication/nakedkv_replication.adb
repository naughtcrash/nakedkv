pragma SPARK_Mode (On);

package body NakedKV_Replication is

   procedure Apply_Replication_Header
     (State    : in out Replication_State;
      Rec      : Replication_Record;
      Accepted : out Boolean)
   is
   begin
      if State.Role /= Role_Replica
        or else Rec.Leader_Epoch < State.Leadership_Epoch
        or else Rec.Fencing_Tok < State.Fencing_Token
        or else State.Applied_Seq_No = Unsigned_64'Last
        or else Rec.Seq_No /= State.Applied_Seq_No + 1
      then
         Accepted := False;
         return;
      end if;

      State.Leadership_Epoch := Rec.Leader_Epoch;
      State.Fencing_Token    := Rec.Fencing_Tok;
      State.Applied_Seq_No   := State.Applied_Seq_No + 1;
      Accepted               := True;
   end Apply_Replication_Header;

end NakedKV_Replication;
