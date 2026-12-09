------------------------------------------------------------------------------
--  NakedKV_Host_TCP_Server — Experiment E2 Native Host TCP Server          --
--  Wraps the exact formally verified SPARK NakedKV_Instance engine in a    --
--  minimal host TCP socket loop (TCP_NODELAY, pipelining-capable) so E0    --
--  (Redis on OS) and E2 (NakedKV SPARK engine on OS) can be compared under --
--  identical TCP loopback client workloads (Section 28, Milestone M12).    --
------------------------------------------------------------------------------
with Ada.Command_Line; use Ada.Command_Line;
with Ada.Real_Time;    use Ada.Real_Time;
with Ada.Streams;      use Ada.Streams;
with Ada.Text_IO;      use Ada.Text_IO;
with GNAT.Sockets;     use GNAT.Sockets;
with Interfaces;       use Interfaces;
with NakedKV_Types;    use NakedKV_Types;
with NakedKV_Tenancy;  use NakedKV_Tenancy;
with NakedKV_Auth;     use NakedKV_Auth;
with NakedKV_RESP;     use NakedKV_RESP;
with NakedKV_Workers;  use NakedKV_Workers;
with NakedKV_Mgmt;     use NakedKV_Mgmt;

procedure NakedKV_Host_TCP_Server is

   function To_Bytes (S : String) return Byte_Array is
      Res : Byte_Array (1 .. S'Length) := (others => 0);
   begin
      for I in 0 .. S'Length - 1 loop
         Res (I + 1) := Byte (Character'Pos (S (S'First + I)));
      end loop;
      return Res;
   end To_Bytes;

   Inst       : NakedKV_Instance;
   Mgmt       : Mgmt_State;
   Prov_Sess  : Session_Context;
   St         : Op_Status;
   Boot_Clock : constant Time := Clock;

   Listen_Port : Port_Type := 16_399;
   Server_Sock : Socket_Type;
   Client_Sock : Socket_Type;
   Bind_Addr   : Sock_Addr_Type;
   Peer_Addr   : Sock_Addr_Type;

   Rx_Buf      : Byte_Array (1 .. 32_768) := (others => 0);
   Rx_Len      : Natural := 0;
   Tx_Stream   : Stream_Element_Array (1 .. 65_536) := (others => 0);
   Tx_Len      : Stream_Element_Offset := 0;
   Quit_Server : Boolean := False;

begin
   if Argument_Count >= 1 then
      Listen_Port := Port_Type'Value (Argument (1));
   end if;

   Init_Instance (Inst, Num_Shards => 16, Num_Cores => 4);
   Install_Provider_Credential (Inst.Auth, To_Bytes ("e2-bench-provider-key"));
   Authenticate_Provider_Session
     (Inst.Auth, To_Bytes ("e2-bench-provider-key"), Prov_Sess, St);

   --  Pre-provision Tenant 1 with generous benchmark quota & unthrottled budget
   --  for controlled apples-to-apples E0 vs E2 engine+protocol TCP comparison.
   Provision_Tenant_Atomic
     (Inst, Mgmt, Prov_Sess, 1, 1, 800,
      Mode_A_Shared, Policy_Tenant_Local_Evict,
      To_Bytes ("bench_ro"), To_Bytes ("bench_rw"), To_Bytes ("bench_adm"), St);
   Inst.Tenants.Tenants (1).Rate_Burst_Cap    := 1_000_000_000;
   Inst.Tenants.Tenants (1).Rate_Limit_Tokens := 1_000_000_000;
   Inst.Tenants.Tenants (1).Net_Byte_Burst_Cap := 2_000_000_000;
   Inst.Tenants.Tenants (1).Net_Byte_Tokens    := 2_000_000_000;
   Inst.Tenants.Tenants (1).CPU_Work_Budget   := Unsigned_64'Last / 2;

   Create_Socket (Server_Sock);
   Set_Socket_Option (Server_Sock, Socket_Level, (Reuse_Address, True));
   Bind_Addr.Addr := Inet_Addr ("127.0.0.1");
   Bind_Addr.Port := Listen_Port;
   Bind_Socket (Server_Sock, Bind_Addr);
   Listen_Socket (Server_Sock, Length => 16);

   Put_Line ("READY E2 NakedKV Host TCP Server on 127.0.0.1:" &
             Port_Type'Image (Listen_Port));
   Flush;

   while not Quit_Server loop
      Accept_Socket (Server_Sock, Client_Sock, Peer_Addr);
      Set_Socket_Option
        (Client_Sock, IP_Protocol_For_TCP_Level, (No_Delay, True));

      declare
         Sess : Session_Context := Unauthenticated_Session;
      begin
         Rx_Len := 0;
         Client_Loop :
         loop
            declare
               Chunk : Stream_Element_Array (1 .. 16_384);
               Last  : Stream_Element_Offset;
            begin
               Receive_Socket (Client_Sock, Chunk, Last);
               exit Client_Loop when Last < 1;

               if Rx_Len + Natural (Last) > Rx_Buf'Length then
                  Rx_Len := 0;
               end if;
               for I in 1 .. Natural (Last) loop
                  Rx_Len := Rx_Len + 1;
                  Rx_Buf (Rx_Len) := Byte (Chunk (Stream_Element_Offset (I)));
               end loop;
            exception
               when Socket_Error =>
                  exit Client_Loop;
            end;

            Tx_Len := 0;
            declare
               Offset : Natural := 0;
            begin
               Parse_Loop :
               while Offset < Rx_Len loop
                  declare
                     P_Stat   : Parse_Status;
                     Consumed : Natural;
                     Cmd      : Parsed_Command;
                     Resp     : Encoded_Response;
                     Now_Ms   : constant Tick_Type :=
                       Tick_Type (To_Duration (Clock - Boot_Clock) * 1_000.0);
                  begin
                     Parse_Next_Frame
                       (Rx_Buf (Offset + 1 .. Rx_Len), P_Stat, Consumed, Cmd);
                     exit Parse_Loop when P_Stat = Parse_Incomplete;

                     if P_Stat /= Parse_OK then
                        Encode_Error ("ERR Protocol error", Resp);
                        Offset := Rx_Len;
                     elsif Arg_Equals_Upper (Cmd.Args (1), "SHUTDOWN") then
                        Encode_Simple_String ("OK", Resp);
                        Quit_Server := True;
                        Offset := Offset + Consumed;
                     else
                        Execute_Command
                          (Inst, Sess, Cmd, Now_Ms, Consumed, Resp);
                        Offset := Offset + Consumed;
                     end if;

                     if Natural (Tx_Len) + Resp.Len > Tx_Stream'Length then
                        declare
                           Sent : Stream_Element_Offset := 0;
                           L_Out : Stream_Element_Offset;
                        begin
                           while Sent < Tx_Len loop
                              Send_Socket (Client_Sock, Tx_Stream (Sent + 1 .. Tx_Len), L_Out);
                              Sent := L_Out;
                           end loop;
                           Tx_Len := 0;
                        end;
                     end if;

                     for B in 1 .. Resp.Len loop
                        Tx_Len := Tx_Len + 1;
                        Tx_Stream (Tx_Len) := Stream_Element (Resp.Bytes (B));
                     end loop;
                  end;
               end loop Parse_Loop;

               if Offset > 0 then
                  if Offset < Rx_Len then
                     declare
                        Rem_Bytes : constant Natural := Rx_Len - Offset;
                     begin
                        for I in 1 .. Rem_Bytes loop
                           Rx_Buf (I) := Rx_Buf (Offset + I);
                        end loop;
                        Rx_Len := Rem_Bytes;
                     end;
                  else
                     Rx_Len := 0;
                  end if;
               end if;
            end;

            if Tx_Len > 0 then
               declare
                  Sent  : Stream_Element_Offset := 0;
                  L_Out : Stream_Element_Offset;
               begin
                  while Sent < Tx_Len loop
                     Send_Socket (Client_Sock, Tx_Stream (Sent + 1 .. Tx_Len), L_Out);
                     exit when L_Out <= Sent;
                     Sent := L_Out;
                  end loop;
               exception
                  when Socket_Error =>
                     exit Client_Loop;
               end;
            end if;

            exit Client_Loop when Quit_Server;
         end loop Client_Loop;
      end;

      Close_Socket (Client_Sock);
   end loop;

   Close_Socket (Server_Sock);
end NakedKV_Host_TCP_Server;
