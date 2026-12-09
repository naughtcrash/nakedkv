------------------------------------------------------------------------------
--  NakedKV RESP2 Stdio Oracle Harness (Experiment E2 / Differential Test)  --
--  Reads raw RESP2 byte stream from stdin, executes against the exact      --
--  verified SPARK NakedKV_Instance, and writes raw RESP2 replies to stdout.--
------------------------------------------------------------------------------
with Ada.Streams;         use Ada.Streams;
with Ada.Streams.Stream_IO;
with Ada.Text_IO.Text_Streams;
with Ada.Text_IO;
with Interfaces;          use Interfaces;
with NakedKV_Types;       use NakedKV_Types;
with NakedKV_Tenancy;     use NakedKV_Tenancy;
with NakedKV_Auth;        use NakedKV_Auth;
with NakedKV_RESP;        use NakedKV_RESP;
with NakedKV_Workers;     use NakedKV_Workers;
with NakedKV_Mgmt;        use NakedKV_Mgmt;

procedure NakedKV_RESP_Stdio is
   Inst      : NakedKV_Instance;
   Mgmt      : Mgmt_State;
   Prov_Sess : Session_Context;
   Client_S  : Session_Context := Unauthenticated_Session;
   St        : Op_Status;

   function To_Bytes (S : String) return Byte_Array is
      Res : Byte_Array (1 .. S'Length) := (others => 0);
   begin
      for I in 0 .. S'Length - 1 loop
         Res (I + 1) := Byte (Character'Pos (S (S'First + I)));
      end loop;
      return Res;
   end To_Bytes;

   In_Stream  : constant Ada.Text_IO.Text_Streams.Stream_Access :=
     Ada.Text_IO.Text_Streams.Stream (Ada.Text_IO.Standard_Input);
   Out_Stream : constant Ada.Text_IO.Text_Streams.Stream_Access :=
     Ada.Text_IO.Text_Streams.Stream (Ada.Text_IO.Standard_Output);

   Rx_Buf : Byte_Array (1 .. 16_384) := (others => 0);
   Rx_Len : Natural := 0;
   Raw_In : Stream_Element_Array (1 .. 4096);
   Last   : Stream_Element_Offset;
begin
   Init_Instance (Inst, Num_Shards => 4, Num_Cores => 4);
   Install_Provider_Credential (Inst.Auth, To_Bytes ("provider_secret"));
   Authenticate_Provider_Session (Inst.Auth, To_Bytes ("provider_secret"), Prov_Sess, St);

   --  Pre-provision Tenant 1 for single-tenant Redis differential parity testing
   Provision_Tenant_Atomic
     (Inst, Mgmt, Prov_Sess, 1, 1, 256, Mode_A_Shared, Policy_No_Eviction,
      To_Bytes ("diff_ro"), To_Bytes ("diff_rw"), To_Bytes ("diff_adm"), St);
   Inst.Tenants.Tenants (1).Rate_Burst_Cap    := 1_000_000;
   Inst.Tenants.Tenants (1).Rate_Limit_Tokens := 1_000_000;
   Inst.Tenants.Tenants (1).CPU_Work_Budget   := 1_000_000_000;

   Authenticate_Tenant_Session
     (Inst.Auth, Inst.Tenants, 1, To_Bytes ("diff_adm"), Client_S, St);

   loop
      In_Stream.Read (Raw_In, Last);
      exit when Last < Raw_In'First;

      for I in Raw_In'First .. Last loop
         if Rx_Len < Rx_Buf'Length then
            Rx_Len          := Rx_Len + 1;
            Rx_Buf (Rx_Len) := Byte (Raw_In (I));
         end if;
      end loop;

      while Rx_Len > 0 loop
         declare
            P_Stat   : Parse_Status;
            Consumed : Natural;
            Cmd      : Parsed_Command;
            Resp     : Encoded_Response;
         begin
            Parse_Next_Frame (Rx_Buf (1 .. Rx_Len), P_Stat, Consumed, Cmd);
            exit when P_Stat = Parse_Incomplete;

            if P_Stat /= Parse_OK then
               Encode_Error ("ERR Protocol error", Resp);
               Rx_Len := 0;
            else
               Execute_Command (Inst, Client_S, Cmd, 10_000, Consumed, Resp);
               if Consumed < Rx_Len then
                  declare
                     Rem_Bytes : constant Natural := Rx_Len - Consumed;
                  begin
                     for K in 1 .. Rem_Bytes loop
                        Rx_Buf (K) := Rx_Buf (Consumed + K);
                     end loop;
                     Rx_Len := Rem_Bytes;
                  end;
               else
                  Rx_Len := 0;
               end if;
            end if;

            declare
               Out_Raw : Stream_Element_Array (1 .. Stream_Element_Offset (Resp.Len));
            begin
               for K in 1 .. Resp.Len loop
                  Out_Raw (Stream_Element_Offset (K)) := Stream_Element (Resp.Bytes (K));
               end loop;
               Out_Stream.Write (Out_Raw);
            end;
         end;
      end loop;
   end loop;
exception
   when Ada.Streams.Stream_IO.End_Error =>
      null;
end NakedKV_RESP_Stdio;
