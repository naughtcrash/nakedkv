with NakedKV_Auth;     use NakedKV_Auth;
with NakedKV_Sharding; use NakedKV_Sharding;
with NakedKV_RESP;     use NakedKV_RESP;
with NakedKV_Platform; use NakedKV_Platform;
with NakedKV_Serial;   use NakedKV_Serial;
with NakedKV_X86_IO;   use NakedKV_X86_IO;

package body NakedKV_Bare_Net is

   Our_MAC : MAC_Address := (others => 0);
   Our_IP  : IPv4_Addr   := Default_Appliance_IP;
   IP_ID   : Unsigned_16 := 1;

   Max_TCP_Conns : constant := 8;
   Max_Rx_Stream : constant := 2048;

   type TCP_State is (TCP_Closed, TCP_Established);

   type TCP_Connection is record
      State     : TCP_State       := TCP_Closed;
      Peer_MAC  : MAC_Address     := (others => 0);
      Peer_IP   : IPv4_Addr       := (others => 0);
      Peer_Port : Unsigned_16     := 0;
      Rcv_Nxt   : Unsigned_32     := 0;
      Snd_Nxt   : Unsigned_32     := 16#4E4B_5600#;
      Session   : Session_Context := Unauthenticated_Session;
      Rx_Buf    : Byte_Array (1 .. Max_Rx_Stream) := (others => 0);
      Rx_Len    : Natural         := 0;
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
     (Local_MAC : MAC_Address;
      Local_IP  : IPv4_Addr := Default_Appliance_IP)
   is
   begin
      Our_MAC := Local_MAC;
      Our_IP  := Local_IP;
      Conns   := (others => (others => <>));
      Register_AP_Job_Handler (AP_Shard_Executor'Access);
   end Init_Network_Stack;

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
      Sum := Sum + 6; --  IPPROTO_TCP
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

   ---------------------------------------------------------------------------
   --  ARP Request Handler (EtherType 0x0806)                               --
   ---------------------------------------------------------------------------
   procedure Handle_ARP (Rx : Byte_Array; Rx_Len : Natural) is
      Tx   : Byte_Array (1 .. 42) := (others => 0);
      Sent : Boolean;
   begin
      if Rx_Len < 42 then
         return;
      end if;
      --  HTYPE=1 (Ethernet), PTYPE=0x0800 (IPv4), OPER=1 (ARP Request)
      if Get_BE16 (Rx, 15) /= 1
        or else Get_BE16 (Rx, 17) /= 16#0800#
        or else Get_BE16 (Rx, 21) /= 1
      then
         return;
      end if;

      if not IP_Equal (Rx (39 .. 42), Our_IP) then
         return;
      end if;

      --  Ethernet Header
      Tx (1 .. 6)   := Rx (23 .. 28); --  Dst MAC = Sender MAC
      Tx (7 .. 12)  := Our_MAC;
      Put_BE16 (Tx, 13, 16#0806#);

      --  ARP Reply Payload
      Put_BE16 (Tx, 15, 1);
      Put_BE16 (Tx, 17, 16#0800#);
      Tx (19) := 6;
      Tx (20) := 4;
      Put_BE16 (Tx, 21, 2); --  OPER = 2 (Reply)
      Tx (23 .. 28) := Our_MAC;
      Tx (29 .. 32) := Our_IP;
      Tx (33 .. 38) := Rx (23 .. 28);
      Tx (39 .. 42) := Rx (29 .. 32);

      Transmit_Frame (Tx, 42, Sent);
   end Handle_ARP;

   ---------------------------------------------------------------------------
   --  Send IPv4 Packet Helper                                              --
   ---------------------------------------------------------------------------
   procedure Send_IPv4_Packet
     (Dst_MAC  : MAC_Address;
      Dst_IP   : IPv4_Addr;
      Proto    : Byte;
      Payload  : Byte_Array;
      Pay_Len  : Natural)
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

      --  IPv4 20-Byte Header
      Tx (15) := 16#45#;
      Tx (16) := 0;
      Put_BE16 (Tx, 17, Unsigned_16 (Total_IP));
      Put_BE16 (Tx, 19, IP_ID);
      IP_ID := IP_ID + 1;
      Put_BE16 (Tx, 21, 16#4000#); --  Don't Fragment
      Tx (23) := 64;               --  TTL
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

      Transmit_Frame (Tx (1 .. Eth_Len), Eth_Len, Sent);
   end Send_IPv4_Packet;

   ---------------------------------------------------------------------------
   --  Send TCP Segment Helper                                              --
   ---------------------------------------------------------------------------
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
      Seg (13) := 16#50#; --  Data offset = 5 (20 bytes)
      Seg (14) := Flags;
      Put_BE16 (Seg, 15, 16_384); --  Window
      Put_BE16 (Seg, 17, 0);      --  Checksum placeholder
      Put_BE16 (Seg, 19, 0);      --  Urgent pointer

      if Data_Len > 0 then
         for I in 0 .. Data_Len - 1 loop
            Seg (21 + I) := Data (Data'First + I);
         end loop;
      end if;

      Csum := TCP_Checksum (Our_IP, Dst_IP, Seg (1 .. Seg_Len));
      Put_BE16 (Seg, 17, Csum);

      Send_IPv4_Packet (Dst_MAC, Dst_IP, 6, Seg (1 .. Seg_Len), Seg_Len);
   end Send_TCP_Segment;

   ---------------------------------------------------------------------------
   --  Multicore Shard-Routed Command Execution                             --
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
      Exec_LAPIC  : Unsigned_8;
   begin
      --  Determine target core if authenticated single-key operation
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
         --  Route execution to authoritative Application Processor Core!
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
   --  TCP Segment Processor (Port 6379)                                    --
   ---------------------------------------------------------------------------
   procedure Handle_TCP
     (Inst      : aliased in out NakedKV_Instance;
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
      if Dst_Port /= Default_RESP_Port then
         return;
      end if;

      Seq_Num := Get_BE32 (Seg, Seg'First + 4);
      Ack_Num := Get_BE32 (Seg, Seg'First + 8);
      pragma Unreferenced (Ack_Num);
      Hdr_Len := Natural (Shift_Right (Seg (Seg'First + 12), 4)) * 4;
      Flags   := Seg (Seg'First + 13);

      if Hdr_Len < 20 or else Hdr_Len > Seg'Length then
         return;
      end if;

      --  Locate existing connection
      for I in Conns'Range loop
         if Conns (I).State = TCP_Established
           and then Conns (I).Peer_Port = Src_Port
           and then IP_Equal (Conns (I).Peer_IP, Src_IP)
         then
            Slot := I;
            exit;
         end if;
      end loop;

      --  1. Handle new SYN handshake
      if (Flags and TCP_SYN) /= 0 then
         if Slot = 0 then
            for I in Conns'Range loop
               if Conns (I).State = TCP_Closed then
                  Slot := I;
                  exit;
               end if;
            end loop;
            if Slot = 0 then
               Slot := 1;
            end if;
         end if;

         Conns (Slot) :=
           (State     => TCP_Established,
            Peer_MAC  => Src_MAC,
            Peer_IP   => Src_IP,
            Peer_Port => Src_Port,
            Rcv_Nxt   => Seq_Num + 1,
            Snd_Nxt   => Unsigned_32 (Read_TSC and 16#7FFF_FFFF#),
            Session   => Unauthenticated_Session,
            Rx_Buf    => (others => 0),
            Rx_Len    => 0);

         Send_TCP_Segment
           (Dst_MAC  => Src_MAC,
            Dst_IP   => Src_IP,
            Src_Port => Default_RESP_Port,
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
              (Src_MAC, Src_IP, Default_RESP_Port, Src_Port,
               0, Seq_Num + 1, TCP_RST or TCP_ACK, Empty_D, 0);
         end if;
         return;
      end if;

      if (Flags and TCP_RST) /= 0 then
         Conns (Slot) := (others => <>);
         return;
      end if;

      --  2. Handle TCP Payload Bytes (including fragmented & pipelined RESP2)
      declare
         Pay_Len : constant Natural := Seg'Length - Hdr_Len;
         Tx_Out  : Byte_Array (1 .. 1400) := (others => 0);
         Tx_Len  : Natural := 0;
      begin
         if Pay_Len > 0 then
            if Seq_Num /= Conns (Slot).Rcv_Nxt then
               --  Out-of-order or duplicate segment: re-ACK expected Rcv_Nxt
               Send_TCP_Segment
                 (Src_MAC, Src_IP, Default_RESP_Port, Src_Port,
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

            --  Drain all complete RESP2 frames buffered on this connection
            while Conns (Slot).Rx_Len > 0 loop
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
                     --  Check special bare-metal appliance telemetry commands
                     if Arg_Equals_Upper (Cmd.Args (1), "NAKEDINFO") then
                        Encode_Simple_String
                          ("NakedKV-BareMetal-x86_64-SMP-OK", Resp);
                     elsif Arg_Equals_Upper (Cmd.Args (1), "CORESTATS") then
                        declare
                           C0 : constant Unsigned_64 := Core_Tasks_Exec (0);
                           C1 : constant Unsigned_64 := Core_Tasks_Exec (1);
                           C2 : constant Unsigned_64 := Core_Tasks_Exec (2);
                           C3 : constant Unsigned_64 := Core_Tasks_Exec (3);
                           Active_AP_Ops : constant Unsigned_64 := C1 + C2 + C3;
                           pragma Unreferenced (C0);
                        begin
                           Encode_Integer (Integer_64 (Active_AP_Ops), Resp);
                        end;
                     elsif Arg_Equals_Upper (Cmd.Args (1), "QUIT") then
                        Encode_Simple_String ("OK", Resp);
                     else
                        Execute_Routed_On_Owner_Core
                          (Inst, Conns (Slot).Session, Cmd, Now_Ticks, Consumed, Resp);
                     end if;

                     Zeroize_Command (Cmd);

                     if Consumed < Conns (Slot).Rx_Len then
                        declare
                           Rem_B : constant Natural := Conns (Slot).Rx_Len - Consumed;
                        begin
                           for K in 1 .. Rem_B loop
                              Conns (Slot).Rx_Buf (K) :=
                                Conns (Slot).Rx_Buf (Consumed + K);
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
                  end if;

                  if Tx_Len + Resp.Len <= Tx_Out'Length then
                     for K in 1 .. Resp.Len loop
                        Tx_Out (Tx_Len + K) := Resp.Bytes (K);
                     end loop;
                     Tx_Len := Tx_Len + Resp.Len;
                  end if;
               end;
            end loop;

            if Tx_Len > 0 then
               Send_TCP_Segment
                 (Src_MAC, Src_IP, Default_RESP_Port, Src_Port,
                  Conns (Slot).Snd_Nxt, Conns (Slot).Rcv_Nxt,
                  TCP_ACK or TCP_PSH, Tx_Out (1 .. Tx_Len), Tx_Len);
               Conns (Slot).Snd_Nxt := Conns (Slot).Snd_Nxt + Unsigned_32 (Tx_Len);
            else
               Send_TCP_Segment
                 (Src_MAC, Src_IP, Default_RESP_Port, Src_Port,
                  Conns (Slot).Snd_Nxt, Conns (Slot).Rcv_Nxt,
                  TCP_ACK, Empty_D, 0);
            end if;
         end if;

         --  3. Handle graceful FIN disconnect (and zeroize connection buffers!)
         if (Flags and TCP_FIN) /= 0 then
            Conns (Slot).Rcv_Nxt := Conns (Slot).Rcv_Nxt + 1;
            Send_TCP_Segment
              (Src_MAC, Src_IP, Default_RESP_Port, Src_Port,
               Conns (Slot).Snd_Nxt, Conns (Slot).Rcv_Nxt,
               TCP_FIN or TCP_ACK, Empty_D, 0);
            Conns (Slot) := (others => <>);
         end if;
      end;
   end Handle_TCP;

   ---------------------------------------------------------------------------
   --  Top-Level Ethernet / ARP / IPv4 / ICMP / TCP Poll                    --
   ---------------------------------------------------------------------------
   procedure Poll_And_Process_Packet
     (Inst      : aliased in out NakedKV_Instance;
      Now_Ticks : Tick_Type;
      Did_Work  : out Boolean)
   is
      Frame     : Byte_Array (1 .. Max_Eth_Frame_Size);
      Frame_Len : Natural;
      Got_Frame : Boolean;
      Eth_Type  : Unsigned_16;
   begin
      Did_Work := False;
      Poll_Receive_Frame (Frame, Frame_Len, Got_Frame);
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
               --  ICMP Echo Request -> Echo Reply
               if Proto = 1 and then Pay_Len >= 8 and then Frame (Pay_Start) = 8 then
                  declare
                     ICMP_Buf : Byte_Array (1 .. Pay_Len) := Frame (Pay_Start .. Pay_End);
                     Csum     : Unsigned_16;
                  begin
                     ICMP_Buf (1) := 0; --  Echo Reply
                     Put_BE16 (ICMP_Buf, 3, 0);
                     Csum := Internet_Checksum (ICMP_Buf);
                     Put_BE16 (ICMP_Buf, 3, Csum);
                     Send_IPv4_Packet (Src_M, Src_IP, 1, ICMP_Buf, Pay_Len);
                  end;

               --  TCP Segment -> Port 6379 RESP2 Engine
               elsif Proto = 6 and then Pay_Len >= 20 then
                  Handle_TCP
                    (Inst, Src_M, Src_IP,
                     Frame (Pay_Start .. Pay_End), Now_Ticks);
               end if;
            end;
         end;
      end if;
   end Poll_And_Process_Packet;

end NakedKV_Bare_Net;
