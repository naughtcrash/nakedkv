------------------------------------------------------------------------------
--  NakedKV_Secure_CLI — Host Cryptographic Client for M9/M10/M13/M14/M15   --
--  Modes:                                                                  --
--    1. mgmt [--tamper] <host> <port> <nonce> <arg1> [arg2 ...]            --
--       Signs RESP2 management command with Ed25519 + monotonic nonce      --
--       and exchanges it over TCP with bare-metal Management Port (:6380). --
--    2. aead <host> <port> <pipe_cmd_1> [pipe_cmd_2 ...]                   --
--       Performs X25519 + Ed25519-verified + HKDF-SHA256 handshake and     --
--       exchanges ChaCha20-Poly1305 AEAD RESP2 records on Port (:6381).    --
--       Each <pipe_cmd> uses '|' between args, e.g. "AUTH|1|t1_rw".        --
------------------------------------------------------------------------------
with Ada.Command_Line; use Ada.Command_Line;
with Ada.Streams;      use Ada.Streams;
with Ada.Text_IO;      use Ada.Text_IO;
with GNAT.Sockets;     use GNAT.Sockets;
with Interfaces;       use Interfaces;
with NakedKV_Types;    use NakedKV_Types;
with NakedKV_Crypto;   use NakedKV_Crypto;

procedure NakedKV_Secure_CLI is

   Bootstrap_Provider_Seed : constant Bytes_32_Array :=
     (16#50#, 16#72#, 16#6F#, 16#76#, 16#69#, 16#64#, 16#65#, 16#72#,
      16#2D#, 16#45#, 16#64#, 16#32#, 16#35#, 16#35#, 16#31#, 16#39#,
      16#2D#, 16#52#, 16#6F#, 16#6F#, 16#74#, 16#2D#, 16#4B#, 16#65#,
      16#79#, 16#2D#, 16#32#, 16#30#, 16#32#, 16#36#, 16#21#, 16#01#);

   Appliance_Identity_Seed : constant Bytes_32_Array :=
     (16#4E#, 16#61#, 16#6B#, 16#65#, 16#64#, 16#4B#, 16#56#, 16#2D#,
      16#41#, 16#70#, 16#70#, 16#6C#, 16#69#, 16#61#, 16#6E#, 16#63#,
      16#65#, 16#2D#, 16#54#, 16#4C#, 16#53#, 16#2D#, 16#49#, 16#64#,
      16#65#, 16#6E#, 16#74#, 16#2D#, 16#32#, 16#30#, 16#32#, 16#36#);

   procedure Send_All (Sock : Socket_Type; Data : Byte_Array) is
      Raw  : Stream_Element_Array (1 .. Stream_Element_Offset (Data'Length));
      Sent : Stream_Element_Offset := 0;
      Last : Stream_Element_Offset;
   begin
      for I in 0 .. Data'Length - 1 loop
         Raw (Stream_Element_Offset (I + 1)) :=
           Stream_Element (Data (Data'First + I));
      end loop;
      while Sent < Raw'Last loop
         Send_Socket (Sock, Raw (Sent + 1 .. Raw'Last), Last);
         if Last < Sent + 1 then
            raise Program_Error with "Socket send failed";
         end if;
         Sent := Last;
      end loop;
   end Send_All;

   procedure Recv_Exact (Sock : Socket_Type; Out_Buf : out Byte_Array) is
      Got  : Natural := 0;
      Tmp  : Stream_Element_Array (1 .. Stream_Element_Offset (Out_Buf'Length));
      Last : Stream_Element_Offset;
   begin
      Out_Buf := (others => 0);
      while Got < Out_Buf'Length loop
         Receive_Socket
           (Sock,
            Tmp (1 .. Stream_Element_Offset (Out_Buf'Length - Got)),
            Last);
         if Last < 1 then
            raise Program_Error with "Unexpected EOF in Recv_Exact";
         end if;
         for I in 1 .. Natural (Last) loop
            Out_Buf (Out_Buf'First + Got + I - 1) := Byte (Tmp (Stream_Element_Offset (I)));
         end loop;
         Got := Got + Natural (Last);
      end loop;
   end Recv_Exact;

   procedure Print_Clean_Resp (Data : Byte_Array) is
      S : String (1 .. Data'Length);
      N : Natural := 0;
   begin
      for I in Data'Range loop
         if Data (I) /= 13 and then Data (I) /= 10 then
            N := N + 1;
            if Data (I) in 32 .. 126 then
               S (N) := Character'Val (Natural (Data (I)));
            else
               S (N) := '?';
            end if;
         elsif Data (I) = 10 and then I < Data'Last then
            N := N + 1;
            S (N) := '\';
            if N < S'Last then
               N := N + 1;
               S (N) := 'n';
            end if;
         end if;
      end loop;
      Put_Line (S (1 .. N));
   end Print_Clean_Resp;

   procedure Append_Str (Buf : in out Byte_Array; Pos : in out Natural; S : String) is
   begin
      for C of S loop
         Pos := Pos + 1;
         Buf (Pos) := Byte (Character'Pos (C));
      end loop;
   end Append_Str;

   function Trim_Img (N : Natural) return String is
      Img : constant String := Natural'Image (N);
   begin
      return Img (Img'First + 1 .. Img'Last);
   end Trim_Img;

   procedure Encode_Pipe_Cmd (Spec : String; Out_Buf : out Byte_Array; Out_Len : out Natural) is
      Count : Natural := 1;
      Start : Positive := Spec'First;
   begin
      Out_Buf := (others => 0);
      Out_Len := 0;
      for I in Spec'Range loop
         if Spec (I) = '|' then
            Count := Count + 1;
         end if;
      end loop;
      Append_Str (Out_Buf, Out_Len, "*" & Trim_Img (Count) & ASCII.CR & ASCII.LF);
      for I in Spec'First .. Spec'Last + 1 loop
         if I > Spec'Last or else Spec (I) = '|' then
            declare
               Tok : constant String := Spec (Start .. I - 1);
            begin
               Append_Str (Out_Buf, Out_Len, "$" & Trim_Img (Tok'Length) & ASCII.CR & ASCII.LF);
               Append_Str (Out_Buf, Out_Len, Tok & ASCII.CR & ASCII.LF);
            end;
            if I <= Spec'Last then
               Start := I + 1;
            end if;
         end if;
      end loop;
   end Encode_Pipe_Cmd;

   procedure Print_Hex_Bytes (Data : Byte_Array) is
      Hex : constant String (1 .. 16) := "0123456789abcdef";
      Out_S : String (1 .. Data'Length * 2);
   begin
      for I in 0 .. Data'Length - 1 loop
         declare
            B : constant Natural := Natural (Data (Data'First + I));
         begin
            Out_S (I * 2 + 1) := Hex (B / 16 + 1);
            Out_S (I * 2 + 2) := Hex ((B mod 16) + 1);
         end;
      end loop;
      Put_Line (Out_S);
   end Print_Hex_Bytes;

   function Hex_Val (C : Character) return Byte is
   begin
      if C in '0' .. '9' then
         return Byte (Character'Pos (C) - Character'Pos ('0'));
      elsif C in 'a' .. 'f' then
         return Byte (Character'Pos (C) - Character'Pos ('a') + 10);
      elsif C in 'A' .. 'F' then
         return Byte (Character'Pos (C) - Character'Pos ('A') + 10);
      else
         return 0;
      end if;
   end Hex_Val;

   procedure Run_Mgmt_Mode is
      Arg_Idx : Positive := 2;
      Tamper  : Boolean  := False;
      Out_Hex : Boolean  := False;
   begin
      while Arg_Idx <= Argument_Count loop
         if Argument (Arg_Idx) = "--tamper" then
            Tamper  := True;
            Arg_Idx := Arg_Idx + 1;
         elsif Argument (Arg_Idx) = "--out-hex" then
            Out_Hex := True;
            Arg_Idx := Arg_Idx + 1;
         else
            exit;
         end if;
      end loop;

      if Argument_Count < Arg_Idx + 3 then
         Put_Line (Standard_Error, "Usage: nakedkv_secure_cli mgmt [--tamper] <host> <port> <nonce> <arg1> ...");
         Set_Exit_Status (Failure);
         return;
      end if;

      declare
         Host      : constant String      := Argument (Arg_Idx);
         Port      : constant Port_Type   := Port_Type'Value (Argument (Arg_Idx + 1));
         Nonce     : constant Unsigned_64 := Unsigned_64'Value (Argument (Arg_Idx + 2));
         First_Cmd : constant Positive    := Arg_Idx + 3;
         Num_Args  : constant Positive    := Argument_Count - First_Cmd + 1;
         Pay_Buf   : Byte_Array (1 .. Max_Mgmt_Payload_Len) := (others => 0);
         Pay_Len   : Natural := 0;
         Frame_Buf : Byte_Array (1 .. Max_Signed_Frame_Len) := (others => 0);
         Frame_Len : Natural := 0;
         Sock      : Socket_Type;
         Addr      : Sock_Addr_Type;
         Rx_Raw    : Stream_Element_Array (1 .. 1024);
         Last      : Stream_Element_Offset;
      begin
         Append_Str (Pay_Buf, Pay_Len, "*" & Trim_Img (Num_Args) & ASCII.CR & ASCII.LF);
         for A in First_Cmd .. Argument_Count loop
            declare
               Val : constant String := Argument (A);
            begin
               if Val'Length >= 4
                 and then Val (Val'First .. Val'First + 3) = "hex:"
                 and then (Val'Length - 4) mod 2 = 0
               then
                  declare
                     BLen : constant Natural := (Val'Length - 4) / 2;
                  begin
                     Append_Str (Pay_Buf, Pay_Len, "$" & Trim_Img (BLen) & ASCII.CR & ASCII.LF);
                     for H in 0 .. BLen - 1 loop
                        Pay_Len := Pay_Len + 1;
                        Pay_Buf (Pay_Len) :=
                          Hex_Val (Val (Val'First + 4 + H * 2)) * 16 +
                          Hex_Val (Val (Val'First + 5 + H * 2));
                     end loop;
                     Append_Str (Pay_Buf, Pay_Len, ASCII.CR & ASCII.LF);
                  end;
               else
                  Append_Str (Pay_Buf, Pay_Len, "$" & Trim_Img (Val'Length) & ASCII.CR & ASCII.LF);
                  Append_Str (Pay_Buf, Pay_Len, Val & ASCII.CR & ASCII.LF);
               end if;
            end;
         end loop;

         Sign_Management_Request
           (Provider_Seed => Bootstrap_Provider_Seed,
            Nonce         => Nonce,
            Payload       => Pay_Buf (1 .. Pay_Len),
            Frame_Out     => Frame_Buf,
            Frame_Len     => Frame_Len);

         if Tamper then
            Frame_Buf (1) := Frame_Buf (1) xor 16#01#;
         end if;

         Create_Socket (Sock);
         Addr.Addr := Inet_Addr (Host);
         Addr.Port := Port;
         Connect_Socket (Sock, Addr);
         declare
            Len_Hdr : constant Byte_Array (1 .. 2) :=
              (1 => Byte ((Frame_Len / 256) mod 256),
               2 => Byte (Frame_Len mod 256));
         begin
            Send_All (Sock, Len_Hdr & Frame_Buf (1 .. Frame_Len));
         end;

         Receive_Socket (Sock, Rx_Raw, Last);
         Close_Socket (Sock);

         if Last >= 1 then
            declare
               Resp_B : Byte_Array (1 .. Natural (Last));
            begin
               for I in 1 .. Natural (Last) loop
                  Resp_B (I) := Byte (Rx_Raw (Stream_Element_Offset (I)));
               end loop;
               if Out_Hex then
                  Print_Hex_Bytes (Resp_B);
               else
                  Print_Clean_Resp (Resp_B);
               end if;
            end;
         end if;
      end;
   end Run_Mgmt_Mode;

   procedure Run_AEAD_Mode is
   begin
      if Argument_Count < 4 then
         Put_Line (Standard_Error, "Usage: nakedkv_secure_cli aead <host> <port> <cmd1> [cmd2 ...]");
         Set_Exit_Status (Failure);
         return;
      end if;

      declare
         Host        : constant String    := Argument (2);
         Port        : constant Port_Type := Port_Type'Value (Argument (3));
         Client_SK   : constant Bytes_32_Array :=
           (16#A1#, 16#B2#, 16#C3#, 16#D4#, 16#E5#, 16#F6#, 16#07#, 16#18#,
            16#29#, 16#3A#, 16#4B#, 16#5C#, 16#6D#, 16#7E#, 16#8F#, 16#90#,
            16#11#, 16#22#, 16#33#, 16#44#, 16#55#, 16#66#, 16#77#, 16#88#,
            16#99#, 16#AA#, 16#BB#, 16#CC#, 16#DD#, 16#EE#, 16#FF#, 16#42#);
         Client_PK   : Bytes_32_Array;
         Server_PK   : Bytes_32_Array;
         Srv_Hello   : Bytes_96_Array;
         Chan        : AEAD_Channel_Context;
         HS_OK       : Boolean;
         Sock        : Socket_Type;
         Addr        : Sock_Addr_Type;
         Rx_Accum    : Byte_Array (1 .. 4096) := (others => 0);
         Rx_Len      : Natural := 0;
      begin
         Derive_Ed25519_Public_Key (Appliance_Identity_Seed, Server_PK);
         Derive_X25519_Public (Client_SK, Client_PK);

         Create_Socket (Sock);
         Addr.Addr := Inet_Addr (Host);
         Addr.Port := Port;
         Connect_Socket (Sock, Addr);

         --  1. Send 32-byte X25519 ClientHello and receive 96-byte signed ServerHello
         Send_All (Sock, Client_PK);
         Recv_Exact (Sock, Srv_Hello);

         Client_Complete_Encrypted_Handshake
           (Client_Eph_SK   => Client_SK,
            Client_Eph_PK   => Client_PK,
            Server_Hello    => Srv_Hello,
            Server_Ident_PK => Server_PK,
            Verified_OK     => HS_OK,
            Channel_Out     => Chan);

         if not HS_OK then
            Close_Socket (Sock);
            Put_Line (Standard_Error, "ERROR: Server Ed25519 handshake verification failed!");
            Set_Exit_Status (Failure);
            return;
         end if;

         --  2. Exchange ChaCha20-Poly1305 AEAD encrypted RESP2 commands
         for A in 4 .. Argument_Count loop
            declare
               Plain_Tx : Byte_Array (1 .. Max_AEAD_Plain_Len);
               Plain_Ln : Natural;
               Wire_Tx  : Byte_Array (1 .. Max_AEAD_Wire_Len);
               Wire_Ln  : Natural;
               Seal_OK  : Boolean;
               Plain_Rx : Byte_Array (1 .. Max_AEAD_Plain_Len);
               Rx_Pl_Ln : Natural;
               Complete : Boolean := False;
               Auth_Err : Boolean := False;
               Consumed : Natural := 0;
            begin
               Encode_Pipe_Cmd (Argument (A), Plain_Tx, Plain_Ln);
               AEAD_Seal_Record
                 (Channel   => Chan,
                  Plain     => Plain_Tx (1 .. Plain_Ln),
                  Wire_Out  => Wire_Tx,
                  Wire_Len  => Wire_Ln,
                  Status_OK => Seal_OK);
               if not Seal_OK then
                  raise Program_Error with "AEAD_Seal_Record failed";
               end if;

               Send_All (Sock, Wire_Tx (1 .. Wire_Ln));

               loop
                  AEAD_Open_Next_Record
                    (Channel     => Chan,
                     Wire_In     => Rx_Accum (1 .. Rx_Len),
                     Complete    => Complete,
                     Auth_Failed => Auth_Err,
                     Consumed    => Consumed,
                     Plain_Out   => Plain_Rx,
                     Plain_Len   => Rx_Pl_Ln);
                  if Auth_Err then
                     Close_Socket (Sock);
                     raise Program_Error with "AEAD Poly1305 authentication failed on response!";
                  end if;
                  exit when Complete;

                  declare
                     Chunk : Stream_Element_Array (1 .. 1024);
                     Last  : Stream_Element_Offset;
                  begin
                     Receive_Socket (Sock, Chunk, Last);
                     if Last < 1 then
                        Close_Socket (Sock);
                        raise Program_Error with "Unexpected EOF waiting for AEAD record";
                     end if;
                     for I in 1 .. Natural (Last) loop
                        Rx_Len := Rx_Len + 1;
                        Rx_Accum (Rx_Len) := Byte (Chunk (Stream_Element_Offset (I)));
                     end loop;
                  end;
               end loop;

               Print_Clean_Resp (Plain_Rx (1 .. Rx_Pl_Ln));

               if Consumed < Rx_Len then
                  declare
                     Rem_L : constant Natural := Rx_Len - Consumed;
                  begin
                     for I in 1 .. Rem_L loop
                        Rx_Accum (I) := Rx_Accum (Consumed + I);
                     end loop;
                     Rx_Len := Rem_L;
                  end;
               else
                  Rx_Len := 0;
               end if;
            end;
         end loop;

         Sanitize_AEAD_Channel (Chan);
         Close_Socket (Sock);
      end;
   end Run_AEAD_Mode;

   procedure Run_Mgmt_Export_Mode is
   begin
      if Argument_Count < 6 then
         Put_Line (Standard_Error,
                   "Usage: nakedkv_secure_cli mgmt-export <host> <port> <start_nonce> <tid> <expected_keys>");
         Set_Exit_Status (Failure);
         return;
      end if;

      declare
         Host      : constant String      := Argument (2);
         Port      : constant Port_Type   := Port_Type'Value (Argument (3));
         Nonce     : Unsigned_64          := Unsigned_64'Value (Argument (4));
         Tid_Str   : constant String      := Argument (5);
         Exp_Keys  : constant Natural     := Natural'Value (Argument (6));
         Found_Cnt : Natural              := 0;
         Sock      : Socket_Type;
         Addr      : Sock_Addr_Type;
      begin
         Create_Socket (Sock);
         Addr.Addr := Inet_Addr (Host);
         Addr.Port := Port;
         Connect_Socket (Sock, Addr);
         Set_Socket_Option (Sock, IP_Protocol_For_TCP_Level, (No_Delay, True));

         for GIdx in 1 .. 512 loop
            exit when Found_Cnt >= Exp_Keys;
            declare
               Idx_Str   : constant String := Trim_Img (GIdx);
               Pay_Buf   : Byte_Array (1 .. Max_Mgmt_Payload_Len) := (others => 0);
               Pay_Len   : Natural := 0;
               Frame_Buf : Byte_Array (1 .. Max_Signed_Frame_Len) := (others => 0);
               Frame_Len : Natural := 0;
               Rx_Buf    : Byte_Array (1 .. 1024) := (others => 0);
               Rx_Len    : Natural := 0;
            begin
               Append_Str (Pay_Buf, Pay_Len, "*3" & ASCII.CR & ASCII.LF);
               Append_Str (Pay_Buf, Pay_Len, "$10" & ASCII.CR & ASCII.LF & "EXPORTSLOT" & ASCII.CR & ASCII.LF);
               Append_Str (Pay_Buf, Pay_Len, "$" & Trim_Img (Tid_Str'Length) & ASCII.CR & ASCII.LF & Tid_Str & ASCII.CR & ASCII.LF);
               Append_Str (Pay_Buf, Pay_Len, "$" & Trim_Img (Idx_Str'Length) & ASCII.CR & ASCII.LF & Idx_Str & ASCII.CR & ASCII.LF);

               Sign_Management_Request
                 (Provider_Seed => Bootstrap_Provider_Seed,
                  Nonce         => Nonce,
                  Payload       => Pay_Buf (1 .. Pay_Len),
                  Frame_Out     => Frame_Buf,
                  Frame_Len     => Frame_Len);
               Nonce := Nonce + 1;

               declare
                  Len_Hdr : constant Byte_Array (1 .. 2) :=
                    (1 => Byte ((Frame_Len / 256) mod 256),
                     2 => Byte (Frame_Len mod 256));
               begin
                  Send_All (Sock, Len_Hdr & Frame_Buf (1 .. Frame_Len));
               end;

               --  Read complete RESP2 response ($-1\r\n or $<len>\r\n<bytes>\r\n)
               loop
                  declare
                     Chunk : Stream_Element_Array (1 .. 512);
                     Last  : Stream_Element_Offset;
                  begin
                     Receive_Socket (Sock, Chunk, Last);
                     if Last < 1 then
                        raise Program_Error with "Unexpected EOF in mgmt-export";
                     end if;
                     for I in 1 .. Natural (Last) loop
                        Rx_Len := Rx_Len + 1;
                        Rx_Buf (Rx_Len) := Byte (Chunk (Stream_Element_Offset (I)));
                     end loop;
                  end;

                  if Rx_Len >= 5 and then Rx_Buf (1) = Character'Pos ('$')
                    and then Rx_Buf (2) = Character'Pos ('-')
                  then
                     exit;
                  elsif Rx_Len >= 4 and then Rx_Buf (1) = Character'Pos ('$') then
                     declare
                        Hdr_End : Natural := 0;
                        BLen    : Natural := 0;
                     begin
                        for K in 2 .. Rx_Len - 1 loop
                           if Rx_Buf (K) = 13 and then Rx_Buf (K + 1) = 10 then
                              Hdr_End := K;
                              exit;
                           end if;
                           BLen := BLen * 10 + (Natural (Rx_Buf (K)) - Character'Pos ('0'));
                        end loop;
                        if Hdr_End > 0 and then Rx_Len >= Hdr_End + 1 + BLen + 2 then
                           Found_Cnt := Found_Cnt + 1;
                           Put ("KV_HEX=");
                           Print_Hex_Bytes (Rx_Buf (Hdr_End + 2 .. Hdr_End + 1 + BLen));
                           exit;
                        end if;
                     end;
                  elsif Rx_Len >= 4 and then Rx_Buf (1) = Character'Pos ('-') then
                     raise Program_Error with "Error reply in mgmt-export";
                  end if;
               end loop;
            end;
         end loop;

         Close_Socket (Sock);
         Put_Line ("NEXT_NONCE=" & Trim_Img (Natural (Nonce)));
      end;
   end Run_Mgmt_Export_Mode;

begin
   if Argument_Count < 1 then
      Put_Line (Standard_Error, "Usage: nakedkv_secure_cli <mgmt|mgmt-export|aead> ...");
      Set_Exit_Status (Failure);
      return;
   end if;

   if Argument (1) = "mgmt" then
      Run_Mgmt_Mode;
   elsif Argument (1) = "mgmt-export" then
      Run_Mgmt_Export_Mode;
   elsif Argument (1) = "aead" then
      Run_AEAD_Mode;
   else
      Put_Line (Standard_Error, "Unknown mode: " & Argument (1));
      Set_Exit_Status (Failure);
   end if;
end NakedKV_Secure_CLI;
