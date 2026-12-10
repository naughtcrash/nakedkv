with NakedKV_Tenancy;  use NakedKV_Tenancy;
with NakedKV_Auth;     use NakedKV_Auth;
with NakedKV_Sharding; use NakedKV_Sharding;
with NakedKV_RESP;     use NakedKV_RESP;
with NakedKV_Platform; use NakedKV_Platform;
with NakedKV_X86_IO;   use NakedKV_X86_IO;

package body NakedKV_Bare_Net is

   Our_MAC          : MAC_Address    := (others => 0);
   Our_IP           : IPv4_Addr      := Default_Appliance_IP;
   Our_Ident_Seed   : Bytes_32_Array := (others => 0);
   IP_ID            : Unsigned_16    := 1;
   Entropy_Counter  : Unsigned_64    := 1;

   Max_TCP_Conns       : constant := 12;
   Max_Rx_Stream       : constant := 2048;
   Max_Frames_Per_Poll : constant := 4; --  M8 per-poll work quantum preventing TCP stream monopolization

   type TCP_State is (TCP_Closed, TCP_Established);

   type Port_Role is (Port_Data_Plain, Port_Mgmt_Signed, Port_Data_AEAD);

   type TCP_Connection is record
      State       : TCP_State            := TCP_Closed;
      Role        : Port_Role            := Port_Data_Plain;
      Local_Port  : Unsigned_16          := Default_RESP_Port;
      Peer_MAC    : MAC_Address          := (others => 0);
      Peer_IP     : IPv4_Addr            := (others => 0);
      Peer_Port   : Unsigned_16          := 0;
      Rcv_Nxt     : Unsigned_32          := 0;
      Snd_Nxt     : Unsigned_32          := 16#4E4B_5600#;
      Last_Active : Tick_Type            := 0;
      Unacked_Seq : Unsigned_32          := 0;
      Unacked_Len : Natural              := 0;
      RTO_Tick    : Tick_Type            := 0;
      Retries     : Natural              := 0;
      Unacked_Buf : Byte_Array (1 .. 1400) := (others => 0);
      Session     : Session_Context      := Unauthenticated_Session;
      AEAD_Chan   : AEAD_Channel_Context := Empty_AEAD_Channel;
      Rx_Buf      : Byte_Array (1 .. Max_Rx_Stream) := (others => 0);
      Rx_Len      : Natural              := 0;
   end record;

   Conns : array (1 .. Max_TCP_Conns) of TCP_Connection;

   --  Shared Staging Context for Inter-Core AP Shard Execution (M6)
   Pending_Inst_Ptr : access NakedKV_Instance := null;
   Pending_Sess     : Session_Context := Unauthenticated_Session;
   Pending_Cmd      : Parsed_Command;
   Pending_Ticks    : Tick_Type := 0;
   Pending_Wire     : Natural   := 0;
   Pending_Resp     : Encoded_Response;

   procedure AP_Shard_Executor (Core : Core_ID; Job_Arg : Unsigned_64) is
      pragma Unreferenced (Core, Job_Arg);
   begin
      if Pending_Inst_Ptr /= null then
         Execute_Command
           (Inst       => Pending_Inst_Ptr.all,
            Session    => Pending_Sess,
            Cmd        => Pending_Cmd,
            Now_Ticks  => Pending_Ticks,
            Wire_Bytes => Pending_Wire,
            Resp       => Pending_Resp);
      end if;
   end AP_Shard_Executor;

   procedure Init_Network_Stack
     (Local_MAC         : MAC_Address;
      Server_Ident_Seed : Bytes_32_Array;
      Local_IP          : IPv4_Addr := Default_Appliance_IP)
   is
   begin
      Our_MAC        := Local_MAC;
      Our_IP         := Local_IP;
      Our_Ident_Seed := Server_Ident_Seed;
      Conns          := (others => (others => <>));
      Register_AP_Job_Handler (AP_Shard_Executor'Access);
   end Init_Network_Stack;

   procedure Release_Conn_Slot
     (Inst : in out NakedKV_Instance;
      Slot : Positive)
   is
   begin
      if Conns (Slot).Session.Authenticated
        and then Conns (Slot).Session.Tenant in Tenant_ID
      then
         Close_Connection (Inst.Tenants, Conns (Slot).Session.Tenant);
      end if;
      Sanitize_AEAD_Channel (Conns (Slot).AEAD_Chan);
      Conns (Slot) := (others => <>);
   end Release_Conn_Slot;

   procedure Generate_Ephemeral_Entropy (Out_32 : out Bytes_32_Array) is
      T1               : constant Unsigned_64 := Read_TSC;
      EAX, EBX, ECX, D : Unsigned_32;
      Has_RR           : Boolean;
      Ok               : Boolean;
      Rnd              : Unsigned_64;
   begin
      Out_32 := (others => 0);
      Entropy_Counter := Entropy_Counter + 1;
      CPUID (1, 0, EAX, EBX, ECX, D);
      Has_RR := (ECX and Shift_Left (1, 30)) /= 0;
      Try_Hardware_RdRand (Has_RR, Ok, Rnd);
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

   function Get_BE16 (B : Byte_Array; Off : Positive) return Unsigned_16 is
   begin
      return Shift_Left (Unsigned_16 (B (Off)), 8) or Unsigned_16 (B (Off + 1));
   end Get_BE16;

   function Get_BE32 (B : Byte_Array; Off : Positive) return Unsigned_32 is
   begin
      return Shift_Left (Unsigned_32 (Get_BE16 (B, Off)), 16)
        or Unsigned_32 (Get_BE16 (B, Off + 2));
   end Get_BE32;

   procedure Put_BE16 (B : in out Byte_Array; Off : Positive; Val : Unsigned_16) is
   begin
      B (Off)     := Byte (Shift_Right (Val, 8) and 16#FF#);
      B (Off + 1) := Byte (Val and 16#FF#);
   end Put_BE16;

   procedure Put_BE32 (B : in out Byte_Array; Off : Positive; Val : Unsigned_32) is
   begin
      Put_BE16 (B, Off,     Unsigned_16 (Shift_Right (Val, 16) and 16#FFFF#));
      Put_BE16 (B, Off + 2, Unsigned_16 (Val and 16#FFFF#));
   end Put_BE32;

   function IP_Equal (A, B : IPv4_Addr) return Boolean is
   begin
      return A (1) = B (1) and then A (2) = B (2)
        and then A (3) = B (3) and then A (4) = B (4);
   end IP_Equal;

   function Internet_Checksum (Buf : Byte_Array) return Unsigned_16 is
      Sum : Unsigned_32 := 0;
      Idx : Natural     := Buf'First;
   begin
      while Idx + 1 <= Buf'Last loop
         Sum := Sum + Unsigned_32 (Get_BE16 (Buf, Idx));
         Idx := Idx + 2;
      end loop;
      if Idx <= Buf'Last then
         Sum := Sum + Shift_Left (Unsigned_32 (Buf (Idx)), 8);
      end if;
      while Shift_Right (Sum, 16) /= 0 loop
         Sum := (Sum and 16#FFFF#) + Shift_Right (Sum, 16);
      end loop;
      return not Unsigned_16 (Sum and 16#FFFF#);
   end Internet_Checksum;

   function TCP_Checksum
     (Src_IP  : IPv4_Addr;
      Dst_IP  : IPv4_Addr;
      TCP_Seg : Byte_Array) return Unsigned_16
   is
      Sum     : Unsigned_32 := 0;
      Seg_Len : constant Unsigned_16 := Unsigned_16 (TCP_Seg'Length);
      Idx     : Natural := TCP_Seg'First;
   begin
      Sum := Sum + Unsigned_32 (Get_BE16 (Src_IP, 1));
      Sum := Sum + Unsigned_32 (Get_BE16 (Src_IP, 3));
      Sum := Sum + Unsigned_32 (Get_BE16 (Dst_IP, 1));
      Sum := Sum + Unsigned_32 (Get_BE16 (Dst_IP, 3));
      Sum := Sum + 6;
      Sum := Sum + Unsigned_32 (Seg_Len);

      while Idx + 1 <= TCP_Seg'Last loop
         Sum := Sum + Unsigned_32 (Get_BE16 (TCP_Seg, Idx));
         Idx := Idx + 2;
      end loop;
      if Idx <= TCP_Seg'Last then
         Sum := Sum + Shift_Left (Unsigned_32 (TCP_Seg (Idx)), 8);
      end if;

      while Shift_Right (Sum, 16) /= 0 loop
         Sum := (Sum and 16#FFFF#) + Shift_Right (Sum, 16);
      end loop;
      return not Unsigned_16 (Sum and 16#FFFF#);
   end TCP_Checksum;

   procedure Handle_ARP (Rx : Byte_Array; Rx_Len : Natural) is
      Tx   : Byte_Array (1 .. 42) := (others => 0);
      Sent : Boolean;
   begin
      if Rx_Len < 42 then
         return;
      end if;
      if Get_BE16 (Rx, 15) /= 1
        or else Get_BE16 (Rx, 17) /= 16#0800#
        or else Get_BE16 (Rx, 21) /= 1
      then
         return;
      end if;

      if not IP_Equal (Rx (39 .. 42), Our_IP) then
         return;
      end if;

      Tx (1 .. 6)  := Rx (23 .. 28);
      Tx (7 .. 12) := Our_MAC;
      Put_BE16 (Tx, 13, 16#0806#);

      Put_BE16 (Tx, 15, 1);
      Put_BE16 (Tx, 17, 16#0800#);
      Tx (19) := 6;
      Tx (20) := 4;
      Put_BE16 (Tx, 21, 2);
      Tx (23 .. 28) := Our_MAC;
      Tx (29 .. 32) := Our_IP;
      Tx (33 .. 38) := Rx (23 .. 28);
      Tx (39 .. 42) := Rx (29 .. 32);

      NIC_Transmit_Frame (Tx, 42, Sent);
   end Handle_ARP;

   procedure Send_IPv4_Packet
     (Dst_MAC : MAC_Address;
      Dst_IP  : IPv4_Addr;
      Proto   : Byte;
      Payload : Byte_Array;
      Pay_Len : Natural)
   is
      Total_IP : constant Natural := 20 + Pay_Len;
      Eth_Len  : constant Natural := 14 + Total_IP;
      Tx       : Byte_Array (1 .. Max_Eth_Frame_Size) := (others => 0);
      Csum     : Unsigned_16;
      Sent     : Boolean;
   begin
      if Eth_Len > Max_Eth_Frame_Size then
         return;
      end if;

      Tx (1 .. 6)  := Dst_MAC;
      Tx (7 .. 12) := Our_MAC;
      Put_BE16 (Tx, 13, 16#0800#);

      Tx (15) := 16#45#;
      Tx (16) := 0;
      Put_BE16 (Tx, 17, Unsigned_16 (Total_IP));
      Put_BE16 (Tx, 19, IP_ID);
      IP_ID := IP_ID + 1;
      Put_BE16 (Tx, 21, 16#4000#);
      Tx (23) := 64;
      Tx (24) := Proto;
      Put_BE16 (Tx, 25, 0);
      Tx (27 .. 30) := Our_IP;
      Tx (31 .. 34) := Dst_IP;

      Csum := Internet_Checksum (Tx (15 .. 34));
      Put_BE16 (Tx, 25, Csum);

      if Pay_Len > 0 then
         for I in 0 .. Pay_Len - 1 loop
            Tx (35 + I) := Payload (Payload'First + I);
         end loop;
      end if;

      NIC_Transmit_Frame (Tx (1 .. Eth_Len), Eth_Len, Sent);
   end Send_IPv4_Packet;

   procedure Send_TCP_Segment
     (Dst_MAC  : MAC_Address;
      Dst_IP   : IPv4_Addr;
      Src_Port : Unsigned_16;
      Dst_Port : Unsigned_16;
      Seq_Num  : Unsigned_32;
      Ack_Num  : Unsigned_32;
      Flags    : Byte;
      Data     : Byte_Array;
      Data_Len : Natural)
   is
      Seg_Len : constant Natural := 20 + Data_Len;
      Seg     : Byte_Array (1 .. 1460) := (others => 0);
      Csum    : Unsigned_16;
   begin
      if Seg_Len > Seg'Length then
         return;
      end if;

      Put_BE16 (Seg, 1, Src_Port);
      Put_BE16 (Seg, 3, Dst_Port);
      Put_BE32 (Seg, 5, Seq_Num);
      Put_BE32 (Seg, 9, Ack_Num);
      Seg (13) := 16#50#;
      Seg (14) := Flags;
      Put_BE16 (Seg, 15, 16_384);
      Put_BE16 (Seg, 17, 0);
      Put_BE16 (Seg, 19, 0);

      if Data_Len > 0 then
         for I in 0 .. Data_Len - 1 loop
            Seg (21 + I) := Data (Data'First + I);
         end loop;
      end if;

      Csum := TCP_Checksum (Our_IP, Dst_IP, Seg (1 .. Seg_Len));
      Put_BE16 (Seg, 17, Csum);

      Send_IPv4_Packet (Dst_MAC, Dst_IP, 6, Seg (1 .. Seg_Len), Seg_Len);
   end Send_TCP_Segment;

   procedure Shift_Rx_Buffer (Slot : Positive; Consumed : Natural) is
   begin
      if Consumed < Conns (Slot).Rx_Len then
         declare
            Rem_B : constant Natural := Conns (Slot).Rx_Len - Consumed;
         begin
            for K in 1 .. Rem_B loop
               Conns (Slot).Rx_Buf (K) := Conns (Slot).Rx_Buf (Consumed + K);
            end loop;
            for K in Rem_B + 1 .. Conns (Slot).Rx_Len loop
               Conns (Slot).Rx_Buf (K) := 0;
            end loop;
            Conns (Slot).Rx_Len := Rem_B;
         end;
      else
         Conns (Slot).Rx_Buf := (others => 0);
         Conns (Slot).Rx_Len := 0;
      end if;
   end Shift_Rx_Buffer;

   procedure Execute_Routed_On_Owner_Core
     (Inst       : aliased in out NakedKV_Instance;
      Sess       : in out Session_Context;
      Cmd        : Parsed_Command;
      Now_Ticks  : Tick_Type;
      Wire_Bytes : Natural;
      Resp       : out Encoded_Response)
   is
      Target_Core : Core_ID := 0;
      Exec_LAPIC  : Unsigned_8;
   begin
      if Arg_Equals_Upper (Cmd.Args (1), "NAKEDINFO") then
         Encode_Simple_String ("NakedKV-BareMetal-x86_64-WX-AEAD-SMP-OK", Resp);
         return;
      elsif Arg_Equals_Upper (Cmd.Args (1), "CORESTATS") then
         declare
            Active_AP_Ops : constant Unsigned_64 :=
              Core_Tasks_Exec (1) + Core_Tasks_Exec (2) + Core_Tasks_Exec (3);
         begin
            Encode_Integer (Integer_64 (Active_AP_Ops), Resp);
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

      if Target_Core = 0 or else Core_Online_Flag (Target_Core) = 0 then
         Execute_Command (Inst, Sess, Cmd, Now_Ticks, Wire_Bytes, Resp);
         Core_Tasks_Exec (0) := Core_Tasks_Exec (0) + 1;
      else
         Pending_Inst_Ptr := Inst'Unchecked_Access;
         Pending_Sess     := Sess;
         Pending_Cmd      := Cmd;
         Pending_Ticks    := Now_Ticks;
         Pending_Wire     := Wire_Bytes;
         Memory_Fence;

         Dispatch_And_Await_AP (Target_Core, Unsigned_64 (Target_Core), Exec_LAPIC);

         Sess := Pending_Sess;
         Resp := Pending_Resp;
         Pending_Inst_Ptr := null;
      end if;
   end Execute_Routed_On_Owner_Core;

   ---------------------------------------------------------------------------
   --  Protocol Processors per Port Role (:6379, :6380, :6381)              --
   ---------------------------------------------------------------------------
   procedure Process_Plain_RESP_Stream
     (Inst      : aliased in out NakedKV_Instance;
      Slot      : Positive;
      Now_Ticks : Tick_Type;
      Tx_Out    : in out Byte_Array;
      Tx_Len    : in out Natural)
   is
      Frames_Done : Natural := 0;
   begin
      while Conns (Slot).Rx_Len > 0 and then Frames_Done < Max_Frames_Per_Poll loop
         declare
            P_Stat   : Parse_Status;
            Consumed : Natural;
            Cmd      : Parsed_Command;
            Resp     : Encoded_Response;
         begin
            Parse_Next_Frame
              (Conns (Slot).Rx_Buf (1 .. Conns (Slot).Rx_Len),
               P_Stat, Consumed, Cmd);
            exit when P_Stat = Parse_Incomplete;

            if P_Stat /= Parse_OK then
               Encode_Error ("ERR Protocol error in RESP2 frame", Resp);
               Conns (Slot).Rx_Buf := (others => 0);
               Conns (Slot).Rx_Len := 0;
            else
               Execute_Routed_On_Owner_Core
                 (Inst, Conns (Slot).Session, Cmd, Now_Ticks, Consumed, Resp);
               Zeroize_Command (Cmd);
               Shift_Rx_Buffer (Slot, Consumed);
            end if;

            Frames_Done := Frames_Done + 1;
            if Tx_Len + Resp.Len <= Tx_Out'Length then
               for K in 1 .. Resp.Len loop
                  Tx_Out (Tx_Len + K) := Resp.Bytes (K);
               end loop;
               Tx_Len := Tx_Len + Resp.Len;
            end if;
         end;
      end loop;
   end Process_Plain_RESP_Stream;

   --  Port :6380 — Ed25519-Signed Management & Cluster Stream:
   --    Wire Frame: [2B BE Frame_Len || Signed_Frame (73..584 B)]
   procedure Process_Signed_Mgmt_Stream
     (Inst   : in out NakedKV_Instance;
      Mgmt   : in out Mgmt_State;
      Slot   : Positive;
      Tx_Out : in out Byte_Array;
      Tx_Len : in out Natural)
   is
   begin
      while Conns (Slot).Rx_Len >= 2 loop
         declare
            F_Len : constant Natural :=
              Natural (Conns (Slot).Rx_Buf (1)) * 256 +
              Natural (Conns (Slot).Rx_Buf (2));
            Resp  : Encoded_Response;
         begin
            if F_Len not in 73 .. 584 then
               Encode_Error ("ERR Invalid signed management frame length", Resp);
               Conns (Slot).Rx_Buf := (others => 0);
               Conns (Slot).Rx_Len := 0;
               if Tx_Len + Resp.Len <= Tx_Out'Length then
                  for K in 1 .. Resp.Len loop
                     Tx_Out (Tx_Len + K) := Resp.Bytes (K);
                  end loop;
                  Tx_Len := Tx_Len + Resp.Len;
               end if;
               exit;
            end if;

            exit when Conns (Slot).Rx_Len < 2 + F_Len;

            Execute_Signed_Management_Frame
              (Inst         => Inst,
               Mgmt         => Mgmt,
               Signed_Frame => Conns (Slot).Rx_Buf (3 .. 2 + F_Len),
               Resp         => Resp);

            Shift_Rx_Buffer (Slot, 2 + F_Len);

            if Tx_Len + Resp.Len <= Tx_Out'Length then
               for K in 1 .. Resp.Len loop
                  Tx_Out (Tx_Len + K) := Resp.Bytes (K);
               end loop;
               Tx_Len := Tx_Len + Resp.Len;
            end if;
         end;
      end loop;
   end Process_Signed_Mgmt_Stream;

   --  Port :6381 — X25519 + Ed25519 + HKDF-SHA256 + ChaCha20-Poly1305 AEAD
   procedure Process_AEAD_Encrypted_Stream
     (Inst        : aliased in out NakedKV_Instance;
      Slot        : Positive;
      Now_Ticks   : Tick_Type;
      Tx_Out      : in out Byte_Array;
      Tx_Len      : in out Natural;
      Abort_Close : out Boolean)
   is
      Frames_Done : Natural := 0;
   begin
      Abort_Close := False;

      --  Phase 1: X25519 + Ed25519 Authenticated Key Exchange
      if not Conns (Slot).AEAD_Chan.Established then
         if Conns (Slot).Rx_Len < 32 then
            return;
         end if;

         declare
            Cli_PK       : constant Bytes_32_Array := Conns (Slot).Rx_Buf (1 .. 32);
            Eph_Entropy  : Bytes_32_Array;
            Server_Hello : Bytes_96_Array;
         begin
            Generate_Ephemeral_Entropy (Eph_Entropy);
            Server_Accept_Encrypted_Handshake
              (Client_Eph_PK     => Cli_PK,
               Ephemeral_Entropy => Eph_Entropy,
               Server_Ident_Seed => Our_Ident_Seed,
               Server_Hello_Out  => Server_Hello,
               Channel_Out       => Conns (Slot).AEAD_Chan);
            Zeroize_Bytes_32 (Eph_Entropy);
            Shift_Rx_Buffer (Slot, 32);

            if Tx_Len + 96 <= Tx_Out'Length then
               for K in 1 .. 96 loop
                  Tx_Out (Tx_Len + K) := Server_Hello (K);
               end loop;
               Tx_Len := Tx_Len + 96;
            end if;
         end;
      end if;

      --  Phase 2: Decrypt RFC 8439 ChaCha20-Poly1305 AEAD Records -> RESP2 -> Seal
      while Conns (Slot).Rx_Len > 0 and then Frames_Done < Max_Frames_Per_Poll loop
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
              (Channel     => Conns (Slot).AEAD_Chan,
               Wire_In     => Conns (Slot).Rx_Buf (1 .. Conns (Slot).Rx_Len),
               Complete    => Complete,
               Auth_Failed => Auth_Failed,
               Consumed    => Consumed,
               Plain_Out   => Plain_Buf,
               Plain_Len   => Plain_Len);

            if Auth_Failed then
               --  Immediate cryptographic fail-closed disconnect on MAC tampering!
               Plain_Buf   := (others => 0);
               Abort_Close := True;
               return;
            end if;

            exit when not Complete;

            Shift_Rx_Buffer (Slot, Consumed);

            Parse_Next_Frame (Plain_Buf (1 .. Plain_Len), P_Stat, P_Cons, Cmd);
            Plain_Buf := (others => 0);

            if P_Stat /= Parse_OK then
               Encode_Error ("ERR Encrypted RESP2 syntax error", Resp);
            else
               Execute_Routed_On_Owner_Core
                 (Inst, Conns (Slot).Session, Cmd, Now_Ticks, Plain_Len, Resp);
               Zeroize_Command (Cmd);
            end if;

            AEAD_Seal_Record
              (Channel   => Conns (Slot).AEAD_Chan,
               Plain     => Resp.Bytes (1 .. Resp.Len),
               Wire_Out  => Sealed_Buf,
               Wire_Len  => Sealed_Len,
               Status_OK => Seal_OK);

            Frames_Done := Frames_Done + 1;
            if Seal_OK and then Tx_Len + Sealed_Len <= Tx_Out'Length then
               for K in 1 .. Sealed_Len loop
                  Tx_Out (Tx_Len + K) := Sealed_Buf (K);
               end loop;
               Tx_Len := Tx_Len + Sealed_Len;
            end if;
         end;
      end loop;
   end Process_AEAD_Encrypted_Stream;

   ---------------------------------------------------------------------------
   --  Multi-Port TCP Segment Handler (:6379, :6380, :6381)                 --
   ---------------------------------------------------------------------------
   procedure Handle_TCP
     (Inst      : aliased in out NakedKV_Instance;
      Mgmt      : in out Mgmt_State;
      Src_MAC   : MAC_Address;
      Src_IP    : IPv4_Addr;
      Seg       : Byte_Array;
      Now_Ticks : Tick_Type)
   is
      TCP_SYN : constant Byte := 16#02#;
      TCP_RST : constant Byte := 16#04#;
      TCP_PSH : constant Byte := 16#08#;
      TCP_ACK : constant Byte := 16#10#;
      TCP_FIN : constant Byte := 16#01#;

      Src_Port : Unsigned_16;
      Dst_Port : Unsigned_16;
      P_Role   : Port_Role;
      Seq_Num  : Unsigned_32;
      Ack_Num  : Unsigned_32;
      Hdr_Len  : Natural;
      Flags    : Byte;
      Slot     : Natural := 0;
      Empty_D  : constant Byte_Array (1 .. 1) := (others => 0);
   begin
      if Seg'Length < 20 then
         return;
      end if;

      Src_Port := Get_BE16 (Seg, Seg'First);
      Dst_Port := Get_BE16 (Seg, Seg'First + 2);

      if Dst_Port = Default_RESP_Port then
         P_Role := Port_Data_Plain;
      elsif Dst_Port = Default_Mgmt_Port then
         P_Role := Port_Mgmt_Signed;
      elsif Dst_Port = Default_TLS_AEAD_Port then
         P_Role := Port_Data_AEAD;
      else
         return;
      end if;

      Seq_Num := Get_BE32 (Seg, Seg'First + 4);
      Ack_Num := Get_BE32 (Seg, Seg'First + 8);
      Hdr_Len := Natural (Shift_Right (Seg (Seg'First + 12), 4)) * 4;
      Flags   := Seg (Seg'First + 13);

      if Hdr_Len < 20 or else Hdr_Len > Seg'Length then
         return;
      end if;

      for I in Conns'Range loop
         if Conns (I).State = TCP_Established
           and then Conns (I).Local_Port = Dst_Port
           and then Conns (I).Peer_Port = Src_Port
           and then IP_Equal (Conns (I).Peer_IP, Src_IP)
         then
            Slot := I;
            exit;
         end if;
      end loop;

      --  1. SYN Handshake
      if (Flags and TCP_SYN) /= 0 then
         if Slot /= 0 then
            Release_Conn_Slot (Inst, Slot);
         else
            for I in Conns'Range loop
               if Conns (I).State = TCP_Closed then
                  Slot := I;
                  exit;
               end if;
            end loop;
            if Slot = 0 then
               Slot := 1;
               Release_Conn_Slot (Inst, Slot);
            end if;
         end if;

         Conns (Slot) :=
           (State       => TCP_Established,
            Role        => P_Role,
            Local_Port  => Dst_Port,
            Peer_MAC    => Src_MAC,
            Peer_IP     => Src_IP,
            Peer_Port   => Src_Port,
            Rcv_Nxt     => Seq_Num + 1,
            Snd_Nxt     => Unsigned_32 (Read_TSC and 16#7FFF_FFFF#),
            Last_Active => Now_Ticks,
            Unacked_Seq => 0,
            Unacked_Len => 0,
            RTO_Tick    => 0,
            Retries     => 0,
            Unacked_Buf => (others => 0),
            Session     => Unauthenticated_Session,
            AEAD_Chan   => Empty_AEAD_Channel,
            Rx_Buf      => (others => 0),
            Rx_Len      => 0);
         Conns (Slot).Session.Conn_ID := Slot;

         Send_TCP_Segment
           (Dst_MAC  => Src_MAC,
            Dst_IP   => Src_IP,
            Src_Port => Dst_Port,
            Dst_Port => Src_Port,
            Seq_Num  => Conns (Slot).Snd_Nxt,
            Ack_Num  => Conns (Slot).Rcv_Nxt,
            Flags    => TCP_SYN or TCP_ACK,
            Data     => Empty_D,
            Data_Len => 0);
         Conns (Slot).Snd_Nxt := Conns (Slot).Snd_Nxt + 1;
         return;
      end if;

      if Slot = 0 then
         if (Flags and TCP_RST) = 0 then
            Send_TCP_Segment
              (Src_MAC, Src_IP, Dst_Port, Src_Port,
               0, Seq_Num + 1, TCP_RST or TCP_ACK, Empty_D, 0);
         end if;
         return;
      end if;

      if (Flags and TCP_RST) /= 0 then
         Release_Conn_Slot (Inst, Slot);
         return;
      end if;

      Conns (Slot).Last_Active := Now_Ticks;
      if (Flags and TCP_ACK) /= 0 and then Conns (Slot).Unacked_Len > 0 then
         if (Ack_Num - Conns (Slot).Unacked_Seq) >= Unsigned_32 (Conns (Slot).Unacked_Len)
           and then (Ack_Num - Conns (Slot).Unacked_Seq) < 16#8000_0000#
         then
            Conns (Slot).Unacked_Len := 0;
            Conns (Slot).Retries     := 0;
         end if;
      end if;

      --  2. Payload Processing
      declare
         Pay_Len     : constant Natural := Seg'Length - Hdr_Len;
         Tx_Out      : Byte_Array (1 .. 1400) := (others => 0);
         Tx_Len      : Natural := 0;
         Abort_Close : Boolean := False;
      begin
         if Pay_Len > 0 then
            if Seq_Num /= Conns (Slot).Rcv_Nxt then
               Send_TCP_Segment
                 (Src_MAC, Src_IP, Dst_Port, Src_Port,
                  Conns (Slot).Snd_Nxt, Conns (Slot).Rcv_Nxt,
                  TCP_ACK, Empty_D, 0);
               return;
            end if;

            declare
               Space : constant Natural := Max_Rx_Stream - Conns (Slot).Rx_Len;
               Take  : constant Natural := (if Pay_Len > Space then Space else Pay_Len);
            begin
               for K in 0 .. Take - 1 loop
                  Conns (Slot).Rx_Buf (Conns (Slot).Rx_Len + 1 + K) :=
                    Seg (Seg'First + Hdr_Len + K);
               end loop;
               Conns (Slot).Rx_Len  := Conns (Slot).Rx_Len + Take;
               Conns (Slot).Rcv_Nxt := Conns (Slot).Rcv_Nxt + Unsigned_32 (Take);
            end;

            case Conns (Slot).Role is
               when Port_Data_Plain =>
                  Process_Plain_RESP_Stream (Inst, Slot, Now_Ticks, Tx_Out, Tx_Len);
               when Port_Mgmt_Signed =>
                  Process_Signed_Mgmt_Stream (Inst, Mgmt, Slot, Tx_Out, Tx_Len);
               when Port_Data_AEAD =>
                  Process_AEAD_Encrypted_Stream
                    (Inst, Slot, Now_Ticks, Tx_Out, Tx_Len, Abort_Close);
            end case;

            if Abort_Close then
               Send_TCP_Segment
                 (Src_MAC, Src_IP, Dst_Port, Src_Port,
                  Conns (Slot).Snd_Nxt, Conns (Slot).Rcv_Nxt,
                  TCP_RST or TCP_ACK, Empty_D, 0);
               Release_Conn_Slot (Inst, Slot);
               return;
            end if;

            if Tx_Len > 0 then
               Conns (Slot).Unacked_Seq := Conns (Slot).Snd_Nxt;
               Conns (Slot).Unacked_Len := Tx_Len;
               Conns (Slot).Unacked_Buf (1 .. Tx_Len) := Tx_Out (1 .. Tx_Len);
               Conns (Slot).RTO_Tick    := Now_Ticks + 250;
               Conns (Slot).Retries     := 0;
               Send_TCP_Segment
                 (Src_MAC, Src_IP, Dst_Port, Src_Port,
                  Conns (Slot).Snd_Nxt, Conns (Slot).Rcv_Nxt,
                  TCP_ACK or TCP_PSH, Tx_Out (1 .. Tx_Len), Tx_Len);
               Conns (Slot).Snd_Nxt := Conns (Slot).Snd_Nxt + Unsigned_32 (Tx_Len);
            else
               Send_TCP_Segment
                 (Src_MAC, Src_IP, Dst_Port, Src_Port,
                  Conns (Slot).Snd_Nxt, Conns (Slot).Rcv_Nxt,
                  TCP_ACK, Empty_D, 0);
            end if;
         end if;

         if (Flags and TCP_FIN) /= 0 then
            Conns (Slot).Rcv_Nxt := Conns (Slot).Rcv_Nxt + 1;
            Send_TCP_Segment
              (Src_MAC, Src_IP, Dst_Port, Src_Port,
               Conns (Slot).Snd_Nxt, Conns (Slot).Rcv_Nxt,
               TCP_FIN or TCP_ACK, Empty_D, 0);
            Release_Conn_Slot (Inst, Slot);
         end if;
      end;
   end Handle_TCP;

   procedure Poll_And_Process_Packet
     (Inst      : aliased in out NakedKV_Instance;
      Mgmt      : in out Mgmt_State;
      Now_Ticks : Tick_Type;
      Did_Work  : out Boolean)
   is
      Frame     : Byte_Array (1 .. Max_Eth_Frame_Size);
      Frame_Len : Natural;
      Got_Frame : Boolean;
      Eth_Type  : Unsigned_16;
   begin
      Did_Work := False;
      NIC_Poll_Receive_Frame (Frame, Frame_Len, Got_Frame);
      if not Got_Frame or else Frame_Len < 14 then
         return;
      end if;

      Did_Work := True;
      Eth_Type := Get_BE16 (Frame, 13);

      if Eth_Type = 16#0806# then
         Handle_ARP (Frame, Frame_Len);
      elsif Eth_Type = 16#0800# and then Frame_Len >= 34 then
         declare
            IHL    : constant Natural := Natural (Frame (15) and 16#0F#) * 4;
            Tot_IP : constant Natural := Natural (Get_BE16 (Frame, 17));
            Proto  : constant Byte    := Frame (24);
            Src_IP : constant IPv4_Addr := Frame (27 .. 30);
            Dst_IP : constant IPv4_Addr := Frame (31 .. 34);
            Src_M  : constant MAC_Address := Frame (7 .. 12);
         begin
            if IHL < 20
              or else 14 + Tot_IP > Frame_Len
              or else Tot_IP < IHL
              or else not IP_Equal (Dst_IP, Our_IP)
            then
               return;
            end if;

            declare
               Pay_Start : constant Positive := 14 + IHL + 1;
               Pay_End   : constant Natural  := 14 + Tot_IP;
               Pay_Len   : constant Natural  := (Pay_End - Pay_Start) + 1;
            begin
               if Proto = 1 and then Pay_Len >= 8 and then Frame (Pay_Start) = 8 then
                  declare
                     ICMP_Buf : Byte_Array (1 .. Pay_Len) := Frame (Pay_Start .. Pay_End);
                     Csum     : Unsigned_16;
                  begin
                     ICMP_Buf (1) := 0;
                     Put_BE16 (ICMP_Buf, 3, 0);
                     Csum := Internet_Checksum (ICMP_Buf);
                     Put_BE16 (ICMP_Buf, 3, Csum);
                     Send_IPv4_Packet (Src_M, Src_IP, 1, ICMP_Buf, Pay_Len);
                  end;
               elsif Proto = 6 and then Pay_Len >= 20 then
                  Handle_TCP
                    (Inst, Mgmt, Src_M, Src_IP,
                     Frame (Pay_Start .. Pay_End), Now_Ticks);
               end if;
            end;
         end;
      end if;
   end Poll_And_Process_Packet;

   procedure Sweep_Network_Timers
     (Inst      : in out NakedKV_Instance;
      Now_Ticks : Tick_Type)
   is
      TCP_FIN : constant Byte := 16#01#;
      TCP_PSH : constant Byte := 16#08#;
      TCP_ACK : constant Byte := 16#10#;
      Empty_D : constant Byte_Array (1 .. 1) := (others => 0);
   begin
      for I in Conns'Range loop
         if Conns (I).State = TCP_Established then
            --  1. Unacknowledged TCP Payload Retransmission (Exponential RTO Backoff)
            if Conns (I).Unacked_Len > 0 and then Now_Ticks >= Conns (I).RTO_Tick then
               if Conns (I).Retries >= 5 then
                  Release_Conn_Slot (Inst, I);
               else
                  Send_TCP_Segment
                    (Dst_MAC  => Conns (I).Peer_MAC,
                     Dst_IP   => Conns (I).Peer_IP,
                     Src_Port => Conns (I).Local_Port,
                     Dst_Port => Conns (I).Peer_Port,
                     Seq_Num  => Conns (I).Unacked_Seq,
                     Ack_Num  => Conns (I).Rcv_Nxt,
                     Flags    => TCP_ACK or TCP_PSH,
                     Data     => Conns (I).Unacked_Buf (1 .. Conns (I).Unacked_Len),
                     Data_Len => Conns (I).Unacked_Len);
                  Conns (I).Retries  := Conns (I).Retries + 1;
                  Conns (I).RTO_Tick :=
                    Now_Ticks + Unsigned_64 (250 * (2 ** Conns (I).Retries));
               end if;

            --  2. Idle TCP Connection Timeout Reclamation (60,000 ms)
            elsif Now_Ticks > Conns (I).Last_Active
              and then Now_Ticks - Conns (I).Last_Active > 60_000
            then
               Send_TCP_Segment
                 (Dst_MAC  => Conns (I).Peer_MAC,
                  Dst_IP   => Conns (I).Peer_IP,
                  Src_Port => Conns (I).Local_Port,
                  Dst_Port => Conns (I).Peer_Port,
                  Seq_Num  => Conns (I).Snd_Nxt,
                  Ack_Num  => Conns (I).Rcv_Nxt,
                  Flags    => TCP_FIN or TCP_ACK,
                  Data     => Empty_D,
                  Data_Len => 0);
               Release_Conn_Slot (Inst, I);
            end if;
         end if;
      end loop;
   end Sweep_Network_Timers;

end NakedKV_Bare_Net;
