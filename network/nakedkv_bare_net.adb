with NakedCore;
with NakedCore.Boot;
with NakedCore.CPU;
with NakedCore.Networking;
with NakedCore.Networking.TCP;
with NakedCore.Networking.Stack;
with NakedKV_Tenancy;  use NakedKV_Tenancy;
with NakedKV_Auth;     use NakedKV_Auth;
with NakedKV_Sharding; use NakedKV_Sharding;
with NakedKV_RESP;     use NakedKV_RESP;
with NakedKV_NIC;      use NakedKV_NIC;

package body NakedKV_Bare_Net is

   package NC    renames NakedCore;
   package NCNet renames NakedCore.Networking;
   package NCTCP renames NakedCore.Networking.TCP;
   package NCStk renames NakedCore.Networking.Stack;

   Net_Ctx         : NCStk.Network_Context;
   Our_Ident_Seed  : Bytes_32_Array := (others => 0);
   Entropy_Counter : Unsigned_64    := 1;

   Max_App_Rx_Stream   : constant := 4_096;
   Max_App_Tx_Pending  : constant := 8_192;
   Max_Frames_Per_Poll : constant := 4;

   type Port_Role is (Port_Unknown, Port_Data_Plain, Port_Mgmt_Signed, Port_Data_AEAD);

   type App_Connection_State is record
      Bound         : Boolean              := False;
      Aborted       : Boolean              := False;
      Role          : Port_Role            := Port_Unknown;
      Local_Port    : NC.Word_16           := 0;
      Remote_Port   : NC.Word_16           := 0;
      Remote_IP     : NCNet.IPv4_Address   := NCNet.Zero_IPv4;
      Session       : Session_Context      := Unauthenticated_Session;
      AEAD_Chan     : AEAD_Channel_Context := Empty_AEAD_Channel;
      Rx_Buf        : Byte_Array (1 .. Max_App_Rx_Stream)  := (others => 0);
      Rx_Len        : Natural              := 0;
      Tx_Buf        : Byte_Array (1 .. Max_App_Tx_Pending) := (others => 0);
      Tx_Len        : Natural              := 0;
   end record;

   App_Conns : array (NCTCP.Connection_ID) of App_Connection_State;

   ---------------------------------------------------------------------------
   --  Portable Multicore AP Shard Execution Mailbox (via NakedCore.CPU)    --
   ---------------------------------------------------------------------------
   type AP_Mailbox_Record is record
      State        : aliased NC.Word_64 := 0; --  0=Idle, 1=Pending, 2=Done
      Is_Ping_Only : Boolean            := False;
      Ops_Done     : aliased NC.Word_64 := 0;
      Pad          : Byte_Array (1 .. 39) := (others => 0);
   end record with Alignment => 64;

   Mailboxes : array (Core_ID) of AP_Mailbox_Record;

   Pending_Inst_Ptr : access NakedKV_Instance := null;
   Pending_Sess     : Session_Context         := Unauthenticated_Session;
   Pending_Cmd      : Parsed_Command;
   Pending_Ticks    : Tick_Type               := 0;
   Pending_Wire     : Natural                 := 0;
   Pending_Resp     : Encoded_Response;

   procedure AP_Worker_Step (C : NC.Core_ID) is
      KC   : constant Core_ID := Core_ID (C);
      Prev : NC.Word_64;
   begin
      if NakedCore.CPU.Atomic_Load_64 (Mailboxes (KC).State'Address) = 1 then
         NakedCore.CPU.Full_Memory_Barrier;
         if not Mailboxes (KC).Is_Ping_Only and then Pending_Inst_Ptr /= null then
            Execute_Command
              (Inst       => Pending_Inst_Ptr.all,
               Session    => Pending_Sess,
               Cmd        => Pending_Cmd,
               Now_Ticks  => Pending_Ticks,
               Wire_Bytes => Pending_Wire,
               Resp       => Pending_Resp);
         end if;
         Prev := NakedCore.CPU.Atomic_Fetch_Add_64
           (Mailboxes (KC).Ops_Done'Address, 1);
         pragma Unreferenced (Prev);
         NakedCore.CPU.Full_Memory_Barrier;
         declare
            Old_St : constant NC.Word_64 :=
              NakedCore.CPU.Atomic_Fetch_Add_64 (Mailboxes (KC).State'Address, 1);
         begin
            pragma Unreferenced (Old_St);
         end;
      end if;
   end AP_Worker_Step;

   procedure Register_SMP_Workers is
   begin
      for C in Core_ID loop
         Mailboxes (C).State        := 0;
         Mailboxes (C).Is_Ping_Only := False;
         Mailboxes (C).Ops_Done     := 0;
      end loop;
      NakedCore.CPU.Register_Worker (AP_Worker_Step'Access);
   end Register_SMP_Workers;

   procedure Verify_Simultaneous_Multicore
     (Online_Count : Positive;
      Verified     : out Boolean)
   is
      Done_All : Boolean := False;
   begin
      if Online_Count <= 1 then
         Verified := True;
         return;
      end if;

      --  Launch simultaneous parallel barrier jobs across all online APs
      for C in 1 .. Online_Count - 1 loop
         if C < Max_Cores then
            Mailboxes (Core_ID (C)).Is_Ping_Only := True;
            Mailboxes (Core_ID (C)).State        := 1;
         end if;
      end loop;
      NakedCore.CPU.Full_Memory_Barrier;

      for C in 1 .. Online_Count - 1 loop
         if C < Max_Cores then
            NakedCore.CPU.Send_IPI (NC.Core_ID (C));
         end if;
      end loop;

      for Spin in 1 .. 500_000 loop
         pragma Unreferenced (Spin);
         Done_All := True;
         for C in 1 .. Online_Count - 1 loop
            if C < Max_Cores then
               if NakedCore.CPU.Atomic_Load_64
                    (Mailboxes (Core_ID (C)).State'Address) /= 2
               then
                  Done_All := False;
               end if;
            end if;
         end loop;
         exit when Done_All;
         NakedCore.CPU.Pause;
      end loop;

      for C in 1 .. Online_Count - 1 loop
         if C < Max_Cores then
            Mailboxes (Core_ID (C)).Is_Ping_Only := False;
            Mailboxes (Core_ID (C)).State        := 0;
            --  Reset Ops_Done after boot barrier so telemetry counts database ops
            Mailboxes (Core_ID (C)).Ops_Done     := 0;
         end if;
      end loop;
      NakedCore.CPU.Full_Memory_Barrier;
      Verified := Done_All;
   end Verify_Simultaneous_Multicore;

   function Core_Executed_Ops (C : Core_ID) return Unsigned_64 is
   begin
      return Unsigned_64 (NakedCore.CPU.Atomic_Load_64 (Mailboxes (C).Ops_Done'Address));
   end Core_Executed_Ops;

   procedure Increment_BSP_Ops is
      Prev : NC.Word_64;
   begin
      Prev := NakedCore.CPU.Atomic_Fetch_Add_64 (Mailboxes (0).Ops_Done'Address, 1);
      pragma Unreferenced (Prev);
   end Increment_BSP_Ops;

   ---------------------------------------------------------------------------
   --  NIC <-> NakedCore.Networking Frame Conversion & Transmission         --
   ---------------------------------------------------------------------------
   procedure Send_NC_Frame_On_NIC
     (Frame : NCNet.Frame_Buffer;
      Len   : NCNet.Frame_Length)
   is
      Raw_Out : Byte_Array (1 .. Max_Eth_Frame_Size);
      Sent_OK : Boolean;
   begin
      if Len = 0 then
         return;
      end if;
      for I in 1 .. Len loop
         Raw_Out (I) := Frame (I);
      end loop;
      NIC_Transmit_Frame (Raw_Out (1 .. Len), Len, Sent_OK);
   end Send_NC_Frame_On_NIC;

   procedure Init_Network_Stack
     (Local_MAC         : MAC_Address;
      Server_Ident_Seed : Bytes_32_Array;
      Local_IP          : IPv4_Addr := Default_Appliance_IP)
   is
      NC_MAC : NCNet.MAC_Address;
      NC_IP  : NCNet.IPv4_Address;
      St     : NC.Status_Code;
   begin
      for I in 1 .. 6 loop
         NC_MAC (I) := Local_MAC (I);
      end loop;
      for I in 1 .. 4 loop
         NC_IP (I) := Local_IP (I);
      end loop;

      Our_Ident_Seed := Server_Ident_Seed;
      App_Conns      := (others => (others => <>));

      NCStk.Initialize
        (Ctx       => Net_Ctx,
         Local_MAC => NC_MAC,
         Local_IP  => NC_IP);

      NCTCP.Listen (Net_Ctx.TCP, NCNet.Port_Number (Default_RESP_Port), St);
      NCTCP.Listen (Net_Ctx.TCP, NCNet.Port_Number (Default_Mgmt_Port), St);
      NCTCP.Listen (Net_Ctx.TCP, NCNet.Port_Number (Default_TLS_AEAD_Port), St);
   end Init_Network_Stack;

   procedure Release_App_Conn
     (Inst : in out NakedKV_Instance;
      CID  : NCTCP.Connection_ID)
   is
   begin
      if App_Conns (CID).Bound then
         if App_Conns (CID).Session.Authenticated
           and then App_Conns (CID).Session.Tenant in Tenant_ID
         then
            Close_Connection (Inst.Tenants, App_Conns (CID).Session.Tenant);
         end if;
         Sanitize_AEAD_Channel (App_Conns (CID).AEAD_Chan);
         App_Conns (CID) := (others => <>);
      end if;
   end Release_App_Conn;

   procedure Sync_Conn_Lifecycle
     (Inst : in out NakedKV_Instance;
      CID  : NCTCP.Connection_ID)
   is
      use type NC.Word_16;
      use type NCNet.IPv4_Address;
      use type NCTCP.TCP_State;
      TC : NCTCP.TCP_Connection renames Net_Ctx.TCP.Conns (CID);
   begin
      if TC.State in NCTCP.TCP_Closed | NCTCP.TCP_Listen | NCTCP.TCP_Time_Wait then
         if App_Conns (CID).Bound then
            Release_App_Conn (Inst, CID);
         end if;
         return;
      end if;

      if App_Conns (CID).Bound then
         if App_Conns (CID).Local_Port /= TC.Local_Port
           or else App_Conns (CID).Remote_Port /= TC.Remote_Port
           or else App_Conns (CID).Remote_IP /= TC.Remote_IP
         then
            Release_App_Conn (Inst, CID);
         end if;
      end if;

      if not App_Conns (CID).Bound
        and then TC.State in NCTCP.TCP_Established | NCTCP.TCP_Close_Wait
      then
         App_Conns (CID)             := (others => <>);
         App_Conns (CID).Bound       := True;
         App_Conns (CID).Local_Port  := TC.Local_Port;
         App_Conns (CID).Remote_Port := TC.Remote_Port;
         App_Conns (CID).Remote_IP   := TC.Remote_IP;
         App_Conns (CID).Session.Conn_ID := Natural (CID);
         if TC.Local_Port = NC.Word_16 (Default_RESP_Port) then
            App_Conns (CID).Role := Port_Data_Plain;
         elsif TC.Local_Port = NC.Word_16 (Default_Mgmt_Port) then
            App_Conns (CID).Role := Port_Mgmt_Signed;
         elsif TC.Local_Port = NC.Word_16 (Default_TLS_AEAD_Port) then
            App_Conns (CID).Role := Port_Data_AEAD;
         else
            App_Conns (CID).Role := Port_Unknown;
         end if;
      end if;
   end Sync_Conn_Lifecycle;

   procedure Generate_Ephemeral_Entropy (Out_32 : out Bytes_32_Array) is
      T1  : constant Unsigned_64 := Unsigned_64 (NakedCore.Boot.Clock_Nanoseconds);
      Ok  : Boolean;
      Rnd : Unsigned_64;
   begin
      Out_32 := (others => 0);
      Entropy_Counter := Entropy_Counter + 1;
      Try_Hardware_Entropy (Ok, Rnd);
      if not Ok then
         Rnd := T1 * 16#9E37_79B9_7F4A_7C15#;
      end if;
      for B in 0 .. 7 loop
         Out_32 (1 + B)  := Byte (Shift_Right (T1, B * 8) and 16#FF#);
         Out_32 (9 + B)  := Byte (Shift_Right (Rnd, B * 8) and 16#FF#);
         Out_32 (17 + B) := Byte (Shift_Right (Entropy_Counter, B * 8) and 16#FF#);
         Out_32 (25 + B) := Byte (Shift_Right (T1 xor Rnd, B * 8) and 16#FF#);
      end loop;
   end Generate_Ephemeral_Entropy;

   procedure Shift_Rx_Buffer (CID : NCTCP.Connection_ID; Consumed : Natural) is
   begin
      if Consumed < App_Conns (CID).Rx_Len then
         declare
            Rem_B : constant Natural := App_Conns (CID).Rx_Len - Consumed;
         begin
            for K in 1 .. Rem_B loop
               App_Conns (CID).Rx_Buf (K) := App_Conns (CID).Rx_Buf (Consumed + K);
            end loop;
            for K in Rem_B + 1 .. App_Conns (CID).Rx_Len loop
               App_Conns (CID).Rx_Buf (K) := 0;
            end loop;
            App_Conns (CID).Rx_Len := Rem_B;
         end;
      else
         App_Conns (CID).Rx_Buf := (others => 0);
         App_Conns (CID).Rx_Len := 0;
      end if;
   end Shift_Rx_Buffer;

   procedure Shift_Tx_Buffer (CID : NCTCP.Connection_ID; Sent : Natural) is
   begin
      if Sent < App_Conns (CID).Tx_Len then
         declare
            Rem_B : constant Natural := App_Conns (CID).Tx_Len - Sent;
         begin
            for K in 1 .. Rem_B loop
               App_Conns (CID).Tx_Buf (K) := App_Conns (CID).Tx_Buf (Sent + K);
            end loop;
            for K in Rem_B + 1 .. App_Conns (CID).Tx_Len loop
               App_Conns (CID).Tx_Buf (K) := 0;
            end loop;
            App_Conns (CID).Tx_Len := Rem_B;
         end;
      else
         App_Conns (CID).Tx_Buf := (others => 0);
         App_Conns (CID).Tx_Len := 0;
      end if;
   end Shift_Tx_Buffer;

   procedure Queue_Tx_Bytes (CID : NCTCP.Connection_ID; Bytes : Byte_Array) is
   begin
      if Bytes'Length = 0 then
         return;
      end if;
      if App_Conns (CID).Tx_Len + Bytes'Length <= Max_App_Tx_Pending then
         for I in 0 .. Bytes'Length - 1 loop
            App_Conns (CID).Tx_Buf (App_Conns (CID).Tx_Len + 1 + I) :=
              Bytes (Bytes'First + I);
         end loop;
         App_Conns (CID).Tx_Len := App_Conns (CID).Tx_Len + Bytes'Length;
      end if;
   end Queue_Tx_Bytes;

   procedure Flush_Conn_TX (CID : NCTCP.Connection_ID; Now_Ms : NC.Word_64) is
      use type NC.Status_Code;
   begin
      if not App_Conns (CID).Bound or else App_Conns (CID).Tx_Len = 0 then
         return;
      end if;

      declare
         Chunk_Len : constant Natural :=
           (if App_Conns (CID).Tx_Len <= NCNet.Max_TCP_MSS
            then App_Conns (CID).Tx_Len
            else NCNet.Max_TCP_MSS);
         NC_Pay    : NC.Byte_Array (1 .. Chunk_Len);
         Out_Frame : NCNet.Frame_Buffer;
         Out_Len   : NCNet.Frame_Length;
         Has_Frame : Boolean;
         St        : NC.Status_Code;
      begin
         for I in 1 .. Chunk_Len loop
            NC_Pay (I) := App_Conns (CID).Tx_Buf (I);
         end loop;
         NCTCP.Send
           (Eng       => Net_Ctx.TCP,
            Cfg       => Net_Ctx.Config,
            Conn      => CID,
            Payload   => NC_Pay,
            Now_Ms    => Now_Ms,
            Out_Frame => Out_Frame,
            Out_Len   => Out_Len,
            Has_Frame => Has_Frame,
            Status    => St);
         if St = NC.Status_OK and then Has_Frame and then Out_Len > 0 then
            Send_NC_Frame_On_NIC (Out_Frame, Out_Len);
            Shift_Tx_Buffer (CID, Chunk_Len);
         end if;
      end;
   end Flush_Conn_TX;

   ---------------------------------------------------------------------------
   --  Multicore Shard Routing Coordinator                                  --
   ---------------------------------------------------------------------------
   procedure Execute_Routed_On_Owner_Core
     (Inst       : aliased in out NakedKV_Instance;
      Sess       : in out Session_Context;
      Cmd        : Parsed_Command;
      Now_Ticks  : Tick_Type;
      Wire_Bytes : Natural;
      Resp       : out Encoded_Response)
   is
      Target_Core : Core_ID := 0;
   begin
      if Arg_Equals_Upper (Cmd.Args (1), "NAKEDINFO") then
         Encode_Simple_String ("NakedKV-BareMetal-NakedCore-WX-AEAD-SMP-OK", Resp);
         return;
      elsif Arg_Equals_Upper (Cmd.Args (1), "CORESTATS") then
         declare
            Active_AP_Ops : Unsigned_64 := 0;
         begin
            for C in Core_ID range 1 .. Core_ID'Last loop
               Active_AP_Ops := Active_AP_Ops + Core_Executed_Ops (C);
            end loop;
            Encode_Integer (Integer_64 (Active_AP_Ops and 16#7FFF_FFFF#), Resp);
            return;
         end;
      elsif Arg_Equals_Upper (Cmd.Args (1), "QUIT") then
         Encode_Simple_String ("OK", Resp);
         return;
      end if;

      if Sess.Authenticated
        and then Sess.Tenant in Tenant_ID
        and then Cmd.Argc >= 2
        and then Cmd.Args (2).Len in 1 .. Max_Key_Len
        and then not Arg_Equals_Upper (Cmd.Args (1), "AUTH")
        and then not Arg_Equals_Upper (Cmd.Args (1), "HELLO")
        and then not Arg_Equals_Upper (Cmd.Args (1), "PING")
      then
         declare
            K   : constant Key_Type :=
              Make_Key (Cmd.Args (2).Bytes (1 .. Cmd.Args (2).Len));
            Shd : constant Shard_ID :=
              Resolve_Logical_Shard (Inst.Routing, Sess.Tenant, K);
         begin
            Target_Core := Resolve_Owner_Core (Inst.Routing, Shd);
         end;
      end if;

      if Target_Core = 0
        or else not NakedCore.CPU.Core_Is_Online (NC.Core_ID (Target_Core))
      then
         Execute_Command (Inst, Sess, Cmd, Now_Ticks, Wire_Bytes, Resp);
         Increment_BSP_Ops;
      else
         Pending_Inst_Ptr := Inst'Unchecked_Access;
         Pending_Sess     := Sess;
         Pending_Cmd      := Cmd;
         Pending_Ticks    := Now_Ticks;
         Pending_Wire     := Wire_Bytes;
         Mailboxes (Target_Core).Is_Ping_Only := False;
         NakedCore.CPU.Full_Memory_Barrier;
         Mailboxes (Target_Core).State := 1;
         NakedCore.CPU.Full_Memory_Barrier;
         NakedCore.CPU.Send_IPI (NC.Core_ID (Target_Core));

         for Spin in 1 .. 2_000_000 loop
            pragma Unreferenced (Spin);
            exit when NakedCore.CPU.Atomic_Load_64
              (Mailboxes (Target_Core).State'Address) = 2;
            NakedCore.CPU.Pause;
         end loop;

         NakedCore.CPU.Full_Memory_Barrier;
         Mailboxes (Target_Core).State := 0;
         Sess := Pending_Sess;
         Resp := Pending_Resp;
         Pending_Inst_Ptr := null;
      end if;
   end Execute_Routed_On_Owner_Core;

   ---------------------------------------------------------------------------
   --  Protocol Stream Processors (:6379, :6380, :6381)                     --
   ---------------------------------------------------------------------------
   procedure Process_Plain_RESP_Stream
     (Inst      : aliased in out NakedKV_Instance;
      CID       : NCTCP.Connection_ID;
      Now_Ticks : Tick_Type)
   is
      Frames_Done : Natural := 0;
   begin
      while App_Conns (CID).Rx_Len > 0
        and then Frames_Done < Max_Frames_Per_Poll
        and then App_Conns (CID).Tx_Len + Max_Wire_Resp <= Max_App_Tx_Pending
      loop
         declare
            P_Stat   : Parse_Status;
            Consumed : Natural;
            Cmd      : Parsed_Command;
            Resp     : Encoded_Response;
         begin
            Parse_Next_Frame
              (App_Conns (CID).Rx_Buf (1 .. App_Conns (CID).Rx_Len),
               P_Stat, Consumed, Cmd);
            exit when P_Stat = Parse_Incomplete;

            if P_Stat /= Parse_OK then
               Encode_Error ("ERR Protocol error in RESP frame", Resp);
               App_Conns (CID).Rx_Buf := (others => 0);
               App_Conns (CID).Rx_Len := 0;
            else
               Execute_Routed_On_Owner_Core
                 (Inst, App_Conns (CID).Session, Cmd, Now_Ticks, Consumed, Resp);
               Zeroize_Command (Cmd);
               Shift_Rx_Buffer (CID, Consumed);
            end if;

            Frames_Done := Frames_Done + 1;
            Queue_Tx_Bytes (CID, Resp.Bytes (1 .. Resp.Len));
         end;
      end loop;
   end Process_Plain_RESP_Stream;

   procedure Process_Signed_Mgmt_Stream
     (Inst : in out NakedKV_Instance;
      Mgmt : in out Mgmt_State;
      CID  : NCTCP.Connection_ID)
   is
   begin
      while App_Conns (CID).Rx_Len >= 2
        and then App_Conns (CID).Tx_Len + Max_Wire_Resp <= Max_App_Tx_Pending
      loop
         declare
            F_Len : constant Natural :=
              Natural (App_Conns (CID).Rx_Buf (1)) * 256 +
              Natural (App_Conns (CID).Rx_Buf (2));
            Resp  : Encoded_Response;
         begin
            if F_Len not in 73 .. 584 then
               Encode_Error ("ERR Invalid signed management frame length", Resp);
               App_Conns (CID).Rx_Buf := (others => 0);
               App_Conns (CID).Rx_Len := 0;
               Queue_Tx_Bytes (CID, Resp.Bytes (1 .. Resp.Len));
               exit;
            end if;

            exit when App_Conns (CID).Rx_Len < 2 + F_Len;

            Execute_Signed_Management_Frame
              (Inst         => Inst,
               Mgmt         => Mgmt,
               Signed_Frame => App_Conns (CID).Rx_Buf (3 .. 2 + F_Len),
               Resp         => Resp);

            Shift_Rx_Buffer (CID, 2 + F_Len);
            Queue_Tx_Bytes (CID, Resp.Bytes (1 .. Resp.Len));
         end;
      end loop;
   end Process_Signed_Mgmt_Stream;

   procedure Process_AEAD_Encrypted_Stream
     (Inst        : aliased in out NakedKV_Instance;
      CID         : NCTCP.Connection_ID;
      Now_Ticks   : Tick_Type;
      Abort_Close : out Boolean)
   is
      Frames_Done : Natural := 0;
   begin
      Abort_Close := False;

      if not App_Conns (CID).AEAD_Chan.Established then
         if App_Conns (CID).Rx_Len < 32 then
            return;
         end if;

         declare
            Cli_PK       : constant Bytes_32_Array := App_Conns (CID).Rx_Buf (1 .. 32);
            Eph_Entropy  : Bytes_32_Array;
            Server_Hello : Bytes_96_Array;
         begin
            Generate_Ephemeral_Entropy (Eph_Entropy);
            Server_Accept_Encrypted_Handshake
              (Client_Eph_PK     => Cli_PK,
               Ephemeral_Entropy => Eph_Entropy,
               Server_Ident_Seed => Our_Ident_Seed,
               Server_Hello_Out  => Server_Hello,
               Channel_Out       => App_Conns (CID).AEAD_Chan);
            Zeroize_Bytes_32 (Eph_Entropy);
            Shift_Rx_Buffer (CID, 32);
            Queue_Tx_Bytes (CID, Server_Hello);
         end;
      end if;

      while App_Conns (CID).Rx_Len > 0
        and then Frames_Done < Max_Frames_Per_Poll
        and then App_Conns (CID).Tx_Len + Max_AEAD_Wire_Len <= Max_App_Tx_Pending
      loop
         declare
            Complete    : Boolean;
            Auth_Failed : Boolean;
            Consumed    : Natural;
            Plain_Buf   : Byte_Array (1 .. Max_AEAD_Plain_Len) := (others => 0);
            Plain_Len   : Natural;
            P_Stat      : Parse_Status;
            P_Cons      : Natural;
            Cmd         : Parsed_Command;
            Resp        : Encoded_Response;
            Sealed_Buf  : Byte_Array (1 .. Max_AEAD_Wire_Len) := (others => 0);
            Sealed_Len  : Natural;
            Seal_OK     : Boolean;
         begin
            AEAD_Open_Next_Record
              (Channel     => App_Conns (CID).AEAD_Chan,
               Wire_In     => App_Conns (CID).Rx_Buf (1 .. App_Conns (CID).Rx_Len),
               Complete    => Complete,
               Auth_Failed => Auth_Failed,
               Consumed    => Consumed,
               Plain_Out   => Plain_Buf,
               Plain_Len   => Plain_Len);

            if Auth_Failed then
               Plain_Buf               := (others => 0);
               App_Conns (CID).Aborted := True;
               Abort_Close             := True;
               return;
            end if;

            exit when not Complete;

            Shift_Rx_Buffer (CID, Consumed);

            Parse_Next_Frame (Plain_Buf (1 .. Plain_Len), P_Stat, P_Cons, Cmd);
            Plain_Buf := (others => 0);

            if P_Stat /= Parse_OK then
               Encode_Error ("ERR Encrypted RESP syntax error", Resp);
            else
               Execute_Routed_On_Owner_Core
                 (Inst, App_Conns (CID).Session, Cmd, Now_Ticks, Plain_Len, Resp);
               Zeroize_Command (Cmd);
            end if;

            AEAD_Seal_Record
              (Channel   => App_Conns (CID).AEAD_Chan,
               Plain     => Resp.Bytes (1 .. Resp.Len),
               Wire_Out  => Sealed_Buf,
               Wire_Len  => Sealed_Len,
               Status_OK => Seal_OK);

            Frames_Done := Frames_Done + 1;
            if Seal_OK then
               Queue_Tx_Bytes (CID, Sealed_Buf (1 .. Sealed_Len));
            end if;
         end;
      end loop;
   end Process_AEAD_Encrypted_Stream;

   procedure Service_Connection_Data
     (Inst      : aliased in out NakedKV_Instance;
      Mgmt      : in out Mgmt_State;
      CID       : NCTCP.Connection_ID;
      Now_Ticks : Tick_Type)
   is
      use type NC.Status_Code;
      use type NCTCP.TCP_State;
      Now_Ms      : constant NC.Word_64 := NC.Word_64 (Now_Ticks);
      Space       : Natural;
      Bytes_Read  : Natural := 0;
      EOF_Seen    : Boolean := False;
      St          : NC.Status_Code;
      Abort_Close : Boolean := False;
      Close_Frame : NCNet.Frame_Buffer;
      Close_Len   : NCNet.Frame_Length;
      Has_Close   : Boolean;
   begin
      Sync_Conn_Lifecycle (Inst, CID);
      if not App_Conns (CID).Bound then
         return;
      end if;

      Space := Max_App_Rx_Stream - App_Conns (CID).Rx_Len;
      if Space > 0 then
         declare
            Pull_Buf : NC.Byte_Array (1 .. Space);
         begin
            NCTCP.Receive
              (Eng         => Net_Ctx.TCP,
               Conn        => CID,
               Dst_Buf     => Pull_Buf,
               Bytes_Read  => Bytes_Read,
               EOF_Reached => EOF_Seen,
               Status      => St);
            if St = NC.Status_OK and then Bytes_Read > 0 then
               for I in 1 .. Bytes_Read loop
                  App_Conns (CID).Rx_Buf (App_Conns (CID).Rx_Len + I) := Pull_Buf (I);
               end loop;
               App_Conns (CID).Rx_Len := App_Conns (CID).Rx_Len + Bytes_Read;
            end if;
         end;
      else
         EOF_Seen := Net_Ctx.TCP.Conns (CID).Peer_FIN_Seen;
      end if;

      if App_Conns (CID).Rx_Len > 0 then
         case App_Conns (CID).Role is
            when Port_Data_Plain =>
               Process_Plain_RESP_Stream (Inst, CID, Now_Ticks);
            when Port_Mgmt_Signed =>
               Process_Signed_Mgmt_Stream (Inst, Mgmt, CID);
            when Port_Data_AEAD =>
               Process_AEAD_Encrypted_Stream (Inst, CID, Now_Ticks, Abort_Close);
            when Port_Unknown =>
               App_Conns (CID).Rx_Len := 0;
         end case;
      end if;

      if Abort_Close then
         NCTCP.Close
            (Net_Ctx.TCP, Net_Ctx.Config, CID, Now_Ms,
             Close_Frame, Close_Len, Has_Close, St);
         if Has_Close and then Close_Len > 0 then
            Send_NC_Frame_On_NIC (Close_Frame, Close_Len);
         end if;
         Release_App_Conn (Inst, CID);
         return;
      end if;

      Flush_Conn_TX (CID, Now_Ms);

      if (EOF_Seen or else Net_Ctx.TCP.Conns (CID).State = NCTCP.TCP_Close_Wait)
        and then App_Conns (CID).Rx_Len = 0
        and then App_Conns (CID).Tx_Len = 0
        and then Net_Ctx.TCP.Conns (CID).State = NCTCP.TCP_Close_Wait
      then
         NCTCP.Close
           (Net_Ctx.TCP, Net_Ctx.Config, CID, Now_Ms,
            Close_Frame, Close_Len, Has_Close, St);
         if Has_Close and then Close_Len > 0 then
            Send_NC_Frame_On_NIC (Close_Frame, Close_Len);
         end if;
         Release_App_Conn (Inst, CID);
      end if;
   end Service_Connection_Data;

   ---------------------------------------------------------------------------
   --  Main Packet Poll & Verified RFC 9293 Timer Sweep                     --
   ---------------------------------------------------------------------------
   procedure Poll_And_Process_Packet
     (Inst      : aliased in out NakedKV_Instance;
      Mgmt      : in out Mgmt_State;
      Now_Ticks : Tick_Type;
      Did_Work  : out Boolean)
   is
      use type NCStk.Network_Event_Kind;
      Raw_Rx    : Byte_Array (1 .. Max_Eth_Frame_Size);
      Rx_Len    : Natural;
      Got_Frame : Boolean;
      NC_Rx     : NCNet.Frame_Buffer := (others => 0);
      NC_Tx     : NCNet.Frame_Buffer;
      Tx_Len    : NCNet.Frame_Length;
      Has_Tx    : Boolean;
      Ev        : NCStk.Network_Event;
      Now_Ms    : constant NC.Word_64 := NC.Word_64 (Now_Ticks);
   begin
      Did_Work := False;
      NIC_Poll_Receive_Frame (Raw_Rx, Rx_Len, Got_Frame);

      if Got_Frame and then Rx_Len > 0 and then Rx_Len <= NCNet.Max_Frame_Bytes then
         Did_Work := True;
         for I in 1 .. Rx_Len loop
            NC_Rx (I) := Raw_Rx (I);
         end loop;

         NCStk.Process_Inbound_Frame
           (Ctx      => Net_Ctx,
            Rx_Frame => NC_Rx,
            Rx_Len   => Rx_Len,
            Now_Ms   => Now_Ms,
            Tx_Frame => NC_Tx,
            Tx_Len   => Tx_Len,
            Has_Tx   => Has_Tx,
            Event    => Ev);

         if Has_Tx and then Tx_Len > 0 then
            Send_NC_Frame_On_NIC (NC_Tx, Tx_Len);
         end if;

         if Ev.Kind = NCStk.Event_TCP_Activity
           and then Ev.TCP_Conn /= NCTCP.No_Connection
         then
            Service_Connection_Data (Inst, Mgmt, Ev.TCP_Conn, Now_Ticks);
         end if;
      end if;

      --  Drain any multi-command pipelined RX/TX queues across active connections
      for CID in NCTCP.Connection_ID loop
         Sync_Conn_Lifecycle (Inst, CID);
         if App_Conns (CID).Bound then
            if App_Conns (CID).Tx_Len > 0 then
               Flush_Conn_TX (CID, Now_Ms);
            end if;
            if App_Conns (CID).Rx_Len > 0 and then App_Conns (CID).Tx_Len = 0 then
               Did_Work := True;
               Service_Connection_Data (Inst, Mgmt, CID, Now_Ticks);
            end if;
         end if;
      end loop;
   end Poll_And_Process_Packet;

   procedure Sweep_Network_Timers
     (Inst      : in out NakedKV_Instance;
      Now_Ticks : Tick_Type)
   is
      Out_Frame : NCNet.Frame_Buffer;
      Out_Len   : NCNet.Frame_Length;
      Has_Retx  : Boolean;
   begin
      NCTCP.Sweep_Timers
        (Eng            => Net_Ctx.TCP,
         Cfg            => Net_Ctx.Config,
         Now_Ms         => NC.Word_64 (Now_Ticks),
         Out_Frame      => Out_Frame,
         Out_Len        => Out_Len,
         Has_Retransmit => Has_Retx);
      if Has_Retx and then Out_Len > 0 then
         Send_NC_Frame_On_NIC (Out_Frame, Out_Len);
      end if;

      for CID in NCTCP.Connection_ID loop
         Sync_Conn_Lifecycle (Inst, CID);
      end loop;
   end Sweep_Network_Timers;

end NakedKV_Bare_Net;
