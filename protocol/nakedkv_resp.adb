pragma SPARK_Mode (On);

package body NakedKV_RESP is

   CR_Byte : constant Byte := 13;
   LF_Byte : constant Byte := 10;

   procedure Zeroize_Command (Cmd : out Parsed_Command) is
   begin
      Cmd := (Argc => 0, Args => (others => (Bytes => (others => 0), Len => 0)));
   end Zeroize_Command;

   function To_Upper_Byte (B : Byte) return Byte is
   begin
      if B >= Character'Pos ('a') and then B <= Character'Pos ('z') then
         return B - 32;
      else
         return B;
      end if;
   end To_Upper_Byte;

   function Arg_Equals_Upper
     (Arg  : Resp_Arg;
      Word : String) return Boolean
   is
   begin
      if Arg.Len /= Word'Length then
         return False;
      end if;

      for I in 0 .. Word'Length - 1 loop
         if To_Upper_Byte (Arg.Bytes (I + 1)) /=
            Byte (Character'Pos (Word (Word'First + I)))
         then
            return False;
         end if;
      end loop;
      return True;
   end Arg_Equals_Upper;

   --  Parse non-negative decimal header terminated by \r\n starting at Pos
   procedure Parse_Decimal_CRLF
     (Buf       : Byte_Array;
      Pos       : Positive;
      Max_Allow : Natural;
      Status    : out Parse_Status;
      Val       : out Natural;
      Next_Pos  : out Positive)
     with Pre  => Buf'Length in 1 .. 16_384
                  and then Buf'Last < Positive'Last - 16_384
                  and then Pos in Buf'First .. Buf'Last
                  and then Max_Allow <= 1_000_000,
          Post => (if Status = Parse_OK then
                     Val <= Max_Allow
                     and then Next_Pos in Pos + 3 .. Buf'Last + 1)
   is
      Idx        : Positive := Pos;
      Acc        : Natural  := 0;
      Num_Digits : Natural  := 0;
      B          : Byte;
      D          : Natural;
   begin
      Val      := 0;
      Next_Pos := Pos;

      while Idx <= Buf'Last loop
         pragma Loop_Invariant
           (Idx in Pos .. Buf'Last
            and then Acc <= Max_Allow
            and then Num_Digits = Idx - Pos);

         B := Buf (Idx);
         if B = CR_Byte then
            if Idx = Buf'Last then
               Status := Parse_Incomplete;
               return;
            elsif Buf (Idx + 1) /= LF_Byte or else Num_Digits = 0 then
               Status := Parse_Error_Syntax;
               return;
            else
               Val      := Acc;
               Next_Pos := Idx + 2;
               Status   := Parse_OK;
               return;
            end if;
         elsif B >= Character'Pos ('0') and then B <= Character'Pos ('9') then
            D := Natural (B - Character'Pos ('0'));
            if D > Max_Allow or else Acc > (Max_Allow - D) / 10 then
               Status := Parse_Error_Arg_Too_Large;
               return;
            end if;
            Acc        := Acc * 10 + D;
            Num_Digits := Num_Digits + 1;
            Idx        := Idx + 1;
         else
            Status := Parse_Error_Syntax;
            return;
         end if;
      end loop;

      Status := Parse_Incomplete;
   end Parse_Decimal_CRLF;

   --  Parse inline space-separated ASCII command line terminated by \r\n or \n
   procedure Parse_Inline_Line
     (Buf      : Byte_Array;
      Status   : out Parse_Status;
      Consumed : out Natural;
      Cmd      : out Parsed_Command)
     with Pre  => Buf'Length in 1 .. 16_384
                  and then Buf'Last < Positive'Last - 16_384,
          Post => (if Status = Parse_OK then
                     Consumed in 1 .. Buf'Length
                     and then Cmd.Argc in 1 .. Max_Args
                   elsif Status = Parse_Incomplete then
                     Consumed = 0)
   is
      Line_End  : Natural := 0;
      Frame_End : Natural := 0;
      Idx       : Positive;
      Cur_Arg   : Natural := 0;
      Cur_Len   : Natural := 0;
      In_Token  : Boolean := False;
      B         : Byte;
   begin
      Zeroize_Command (Cmd);
      Consumed := 0;

      for P in Buf'Range loop
         pragma Loop_Invariant (Line_End = 0);
         if Buf (P) = LF_Byte then
            Frame_End := P;
            if P > Buf'First and then Buf (P - 1) = CR_Byte then
               Line_End := P - 2;
            else
               Line_End := P - 1;
            end if;
            exit;
         end if;
      end loop;

      if Frame_End = 0 then
         Status := Parse_Incomplete;
         return;
      end if;

      if Line_End >= Buf'First then
         Idx := Buf'First;
         while Idx <= Line_End loop
            pragma Loop_Invariant
              (Idx in Buf'First .. Line_End
               and then Cur_Arg <= Max_Args
               and then (if In_Token then
                           Cur_Arg in 1 .. Max_Args
                           and then Cur_Len in 1 .. Max_Arg_Bytes));

            B := Buf (Idx);
            if B = Character'Pos (' ') or else B = 9 then
               if In_Token then
                  Cmd.Args (Cur_Arg).Len := Cur_Len;
                  In_Token               := False;
                  Cur_Len                := 0;
               end if;
            else
               if not In_Token then
                  if Cur_Arg >= Max_Args then
                     Status   := Parse_Error_Too_Many_Args;
                     Consumed := (Frame_End - Buf'First) + 1;
                     return;
                  end if;
                  Cur_Arg                := Cur_Arg + 1;
                  Cur_Len                := 1;
                  Cmd.Args (Cur_Arg).Bytes (1) := B;
                  In_Token               := True;
               else
                  if Cur_Len >= Max_Arg_Bytes then
                     Status   := Parse_Error_Arg_Too_Large;
                     Consumed := (Frame_End - Buf'First) + 1;
                     return;
                  end if;
                  Cur_Len := Cur_Len + 1;
                  Cmd.Args (Cur_Arg).Bytes (Cur_Len) := B;
               end if;
            end if;
            Idx := Idx + 1;
         end loop;

         if In_Token then
            Cmd.Args (Cur_Arg).Len := Cur_Len;
         end if;
      end if;

      if Cur_Arg = 0 then
         Status   := Parse_Error_Syntax;
         Consumed := (Frame_End - Buf'First) + 1;
      else
         Cmd.Argc := Cur_Arg;
         Consumed := (Frame_End - Buf'First) + 1;
         Status   := Parse_OK;
      end if;
   end Parse_Inline_Line;

   procedure Parse_Next_Frame
     (Buf      : Byte_Array;
      Status   : out Parse_Status;
      Consumed : out Natural;
      Cmd      : out Parsed_Command)
   is
      Pos      : Positive;
      Next_Pos : Positive;
      Num_Args : Natural;
      Bulk_Len : Natural;
      Hdr_Stat : Parse_Status;
   begin
      Zeroize_Command (Cmd);
      Consumed := 0;

      if Buf'Length = 0 then
         Status := Parse_Incomplete;
         return;
      end if;

      --  Dispatch Inline Console Commands vs Standard RESP2 Multibulk '*'
      if Buf (Buf'First) /= Character'Pos ('*') then
         Parse_Inline_Line (Buf, Status, Consumed, Cmd);
         return;
      end if;

      if Buf'Length < 4 then
         Status := Parse_Incomplete;
         return;
      end if;

      Parse_Decimal_CRLF
        (Buf       => Buf,
         Pos       => Buf'First + 1,
         Max_Allow => 64,
         Status    => Hdr_Stat,
         Val       => Num_Args,
         Next_Pos  => Next_Pos);

      if Hdr_Stat = Parse_Incomplete then
         Status := Parse_Incomplete;
         return;
      elsif Hdr_Stat /= Parse_OK then
         Status := Hdr_Stat;
         return;
      end if;

      if Num_Args = 0 then
         Status := Parse_Error_Syntax;
         return;
      elsif Num_Args > Max_Args then
         Status := Parse_Error_Too_Many_Args;
         return;
      end if;

      Pos := Next_Pos;

      for A in 1 .. Num_Args loop
         pragma Loop_Invariant
           (Pos in Buf'First + 4 .. Buf'Last + 1
            and then Num_Args in 1 .. Max_Args);

         if Pos > Buf'Last then
            Zeroize_Command (Cmd);
            Status := Parse_Incomplete;
            return;
         end if;

         if Buf (Pos) /= Character'Pos ('$') then
            Zeroize_Command (Cmd);
            Status := Parse_Error_Syntax;
            return;
         end if;

         if Pos + 1 > Buf'Last then
            Zeroize_Command (Cmd);
            Status := Parse_Incomplete;
            return;
         end if;

         Parse_Decimal_CRLF
           (Buf       => Buf,
            Pos       => Pos + 1,
            Max_Allow => Max_Arg_Bytes,
            Status    => Hdr_Stat,
            Val       => Bulk_Len,
            Next_Pos  => Next_Pos);

         if Hdr_Stat = Parse_Incomplete then
            Zeroize_Command (Cmd);
            Status := Parse_Incomplete;
            return;
         elsif Hdr_Stat /= Parse_OK then
            Zeroize_Command (Cmd);
            Status := Hdr_Stat;
            return;
         end if;

         --  Need Bulk_Len payload bytes + 2 bytes (\r\n)
         if Next_Pos + Bulk_Len + 1 > Buf'Last then
            Zeroize_Command (Cmd);
            Status := Parse_Incomplete;
            return;
         end if;

         if Buf (Next_Pos + Bulk_Len) /= CR_Byte
           or else Buf (Next_Pos + Bulk_Len + 1) /= LF_Byte
         then
            Zeroize_Command (Cmd);
            Status := Parse_Error_Syntax;
            return;
         end if;

         if Bulk_Len > 0 then
            for K in 0 .. Bulk_Len - 1 loop
               Cmd.Args (A).Bytes (K + 1) := Buf (Next_Pos + K);
            end loop;
         end if;
         Cmd.Args (A).Len := Bulk_Len;
         Pos := Next_Pos + Bulk_Len + 2;
      end loop;

      Cmd.Argc := Num_Args;
      Consumed := Pos - Buf'First;
      Status   := Parse_OK;
   end Parse_Next_Frame;

   procedure Encode_Simple_String
     (Msg  : String;
      Resp : out Encoded_Response)
   is
   begin
      Resp := (Bytes => (others => 0), Len => 0);
      Resp.Bytes (1) := Character'Pos ('+');
      if Msg'Length > 0 then
         for I in 0 .. Msg'Length - 1 loop
            Resp.Bytes (2 + I) := Byte (Character'Pos (Msg (Msg'First + I)));
         end loop;
      end if;
      Resp.Bytes (Msg'Length + 2) := CR_Byte;
      Resp.Bytes (Msg'Length + 3) := LF_Byte;
      Resp.Len                    := Msg'Length + 3;
   end Encode_Simple_String;

   procedure Encode_Error
     (Err_Msg : String;
      Resp    : out Encoded_Response)
   is
   begin
      Resp := (Bytes => (others => 0), Len => 0);
      Resp.Bytes (1) := Character'Pos ('-');
      if Err_Msg'Length > 0 then
         for I in 0 .. Err_Msg'Length - 1 loop
            Resp.Bytes (2 + I) := Byte (Character'Pos (Err_Msg (Err_Msg'First + I)));
         end loop;
      end if;
      Resp.Bytes (Err_Msg'Length + 2) := CR_Byte;
      Resp.Bytes (Err_Msg'Length + 3) := LF_Byte;
      Resp.Len                        := Err_Msg'Length + 3;
   end Encode_Error;

   procedure Encode_Integer
     (Num  : Integer_64;
      Resp : out Encoded_Response)
   is
      Neg   : constant Boolean := (Num < 0);
      Mag   : Unsigned_64;
      Temp  : Byte_Array (1 .. 20) := (others => 0);
      Count : Natural := 0;
      Pos   : Positive := 1;
   begin
      Resp := (Bytes => (others => 0), Len => 0);
      Resp.Bytes (1) := Character'Pos (':');

      if Num = 0 then
         Resp.Bytes (2) := Character'Pos ('0');
         Resp.Bytes (3) := CR_Byte;
         Resp.Bytes (4) := LF_Byte;
         Resp.Len       := 4;
         return;
      end if;

      if Num = Integer_64'First then
         Mag := 9_223_372_036_854_775_808;
      elsif Neg then
         Mag := Unsigned_64 (-Num);
      else
         Mag := Unsigned_64 (Num);
      end if;

      for Step in 1 .. 19 loop
         pragma Loop_Invariant (Count < Step and then Count <= 18);
         exit when Mag = 0;
         Count        := Count + 1;
         Temp (Count) := Byte (Character'Pos ('0') + Natural (Mag mod 10));
         Mag          := Mag / 10;
      end loop;

      if Mag > 0 and then Count < 19 then
         Count        := Count + 1;
         Temp (Count) := Byte (Character'Pos ('0') + Natural (Mag mod 10));
      end if;

      if Count = 0 then
         Count    := 1;
         Temp (1) := Character'Pos ('0');
      end if;

      if Neg then
         Pos              := 2;
         Resp.Bytes (Pos) := Character'Pos ('-');
      end if;

      for K in 1 .. Count loop
         pragma Loop_Invariant
           (Pos = (if Neg then 1 + K else K)
            and then Count in 1 .. 19);
         Pos              := Pos + 1;
         Resp.Bytes (Pos) := Temp (Count - K + 1);
      end loop;

      Resp.Bytes (Pos + 1) := CR_Byte;
      Resp.Bytes (Pos + 2) := LF_Byte;
      Resp.Len             := Pos + 2;
   end Encode_Integer;

   procedure Encode_Null_Bulk (Resp : out Encoded_Response) is
   begin
      Resp := (Bytes => (others => 0), Len => 5);
      Resp.Bytes (1) := Character'Pos ('$');
      Resp.Bytes (2) := Character'Pos ('-');
      Resp.Bytes (3) := Character'Pos ('1');
      Resp.Bytes (4) := CR_Byte;
      Resp.Bytes (5) := LF_Byte;
   end Encode_Null_Bulk;

   procedure Encode_Null
     (Proto : Resp_Proto_Ver;
      Resp  : out Encoded_Response)
   is
   begin
      if Proto = Proto_RESP3 then
         Resp := (Bytes => (others => 0), Len => 3);
         Resp.Bytes (1) := Character'Pos ('_');
         Resp.Bytes (2) := CR_Byte;
         Resp.Bytes (3) := LF_Byte;
      else
         Encode_Null_Bulk (Resp);
      end if;
   end Encode_Null;

   procedure Encode_Boolean
     (Proto : Resp_Proto_Ver;
      Val   : Boolean;
      Resp  : out Encoded_Response)
   is
   begin
      Resp := (Bytes => (others => 0), Len => 4);
      if Proto = Proto_RESP3 then
         Resp.Bytes (1) := Character'Pos ('#');
         Resp.Bytes (2) := (if Val then Character'Pos ('t') else Character'Pos ('f'));
      else
         Resp.Bytes (1) := Character'Pos (':');
         Resp.Bytes (2) := (if Val then Character'Pos ('1') else Character'Pos ('0'));
      end if;
      Resp.Bytes (3) := CR_Byte;
      Resp.Bytes (4) := LF_Byte;
   end Encode_Boolean;

   procedure Encode_Hello_Handshake
     (Proto : Resp_Proto_Ver;
      Resp  : out Encoded_Response)
   is
      Body_RESP3 : constant String :=
        "%4" & ASCII.CR & ASCII.LF &
        "$6" & ASCII.CR & ASCII.LF & "server" & ASCII.CR & ASCII.LF &
        "$7" & ASCII.CR & ASCII.LF & "nakedkv" & ASCII.CR & ASCII.LF &
        "$7" & ASCII.CR & ASCII.LF & "version" & ASCII.CR & ASCII.LF &
        "$5" & ASCII.CR & ASCII.LF & "0.3.0" & ASCII.CR & ASCII.LF &
        "$5" & ASCII.CR & ASCII.LF & "proto" & ASCII.CR & ASCII.LF &
        ":3" & ASCII.CR & ASCII.LF &
        "$4" & ASCII.CR & ASCII.LF & "mode" & ASCII.CR & ASCII.LF &
        "$10" & ASCII.CR & ASCII.LF & "bare-metal" & ASCII.CR & ASCII.LF;
      Body_RESP2 : constant String :=
        "*8" & ASCII.CR & ASCII.LF &
        "$6" & ASCII.CR & ASCII.LF & "server" & ASCII.CR & ASCII.LF &
        "$7" & ASCII.CR & ASCII.LF & "nakedkv" & ASCII.CR & ASCII.LF &
        "$7" & ASCII.CR & ASCII.LF & "version" & ASCII.CR & ASCII.LF &
        "$5" & ASCII.CR & ASCII.LF & "0.3.0" & ASCII.CR & ASCII.LF &
        "$5" & ASCII.CR & ASCII.LF & "proto" & ASCII.CR & ASCII.LF &
        ":2" & ASCII.CR & ASCII.LF &
        "$4" & ASCII.CR & ASCII.LF & "mode" & ASCII.CR & ASCII.LF &
        "$10" & ASCII.CR & ASCII.LF & "bare-metal" & ASCII.CR & ASCII.LF;
   begin
      Resp := (Bytes => (others => 0), Len => 0);
      if Proto = Proto_RESP3 then
         for I in 1 .. Body_RESP3'Length loop
            Resp.Bytes (I) := Byte (Character'Pos (Body_RESP3 (Body_RESP3'First + I - 1)));
         end loop;
         Resp.Len := Body_RESP3'Length;
      else
         for I in 1 .. Body_RESP2'Length loop
            Resp.Bytes (I) := Byte (Character'Pos (Body_RESP2 (Body_RESP2'First + I - 1)));
         end loop;
         Resp.Len := Body_RESP2'Length;
      end if;
   end Encode_Hello_Handshake;

   procedure Begin_Array_Header
     (Count : Natural;
      Resp  : out Encoded_Response)
   is
   begin
      Resp := (Bytes => (others => 0), Len => 0);
      Resp.Bytes (1) := Character'Pos ('*');
      if Count >= 10 then
         Resp.Bytes (2) := Byte (Character'Pos ('0') + (Count / 10));
         Resp.Bytes (3) := Byte (Character'Pos ('0') + (Count mod 10));
         Resp.Bytes (4) := CR_Byte;
         Resp.Bytes (5) := LF_Byte;
         Resp.Len       := 5;
      else
         Resp.Bytes (2) := Byte (Character'Pos ('0') + Count);
         Resp.Bytes (3) := CR_Byte;
         Resp.Bytes (4) := LF_Byte;
         Resp.Len       := 4;
      end if;
   end Begin_Array_Header;

   procedure Append_Response_Slice
     (Dest     : in out Encoded_Response;
      Item     : Encoded_Response;
      Overflow : out Boolean)
   is
      Old_Len : constant Natural := Dest.Len;
   begin
      if Old_Len + Item.Len > Max_Wire_Resp then
         Overflow := True;
         return;
      end if;
      for I in 1 .. Item.Len loop
         pragma Loop_Invariant
           (Old_Len + Item.Len <= Max_Wire_Resp
            and then Dest.Len = Old_Len);
         Dest.Bytes (Old_Len + I) := Item.Bytes (I);
      end loop;
      Dest.Len := Old_Len + Item.Len;
      Overflow := False;
   end Append_Response_Slice;

   procedure Encode_Bulk_Bytes
     (Data : Byte_Array;
      Resp : out Encoded_Response)
   is
      V : Value_Type := Empty_Value;
   begin
      if Data'Length > 0 then
         V := Make_Value (Data);
      end if;
      Encode_Bulk_Value (V, Resp);
   end Encode_Bulk_Bytes;

   procedure Encode_Bulk_Value
     (Val  : Value_Type;
      Resp : out Encoded_Response)
   is
      L   : constant Natural := Val.Len;
      Pos : Positive;
   begin
      Resp := (Bytes => (others => 0), Len => 0);
      Resp.Bytes (1) := Character'Pos ('$');

      if L >= 100 then
         Resp.Bytes (2) := Byte (Character'Pos ('0') + (L / 100));
         Resp.Bytes (3) := Byte (Character'Pos ('0') + ((L / 10) mod 10));
         Resp.Bytes (4) := Byte (Character'Pos ('0') + (L mod 10));
         Pos := 4;
      elsif L >= 10 then
         Resp.Bytes (2) := Byte (Character'Pos ('0') + (L / 10));
         Resp.Bytes (3) := Byte (Character'Pos ('0') + (L mod 10));
         Pos := 3;
      else
         Resp.Bytes (2) := Byte (Character'Pos ('0') + L);
         Pos := 2;
      end if;

      Resp.Bytes (Pos + 1) := CR_Byte;
      Resp.Bytes (Pos + 2) := LF_Byte;
      Pos := Pos + 2;

      if L > 0 then
         for I in 1 .. L loop
            pragma Loop_Invariant (Pos in 4 .. 6 and then L <= Max_Val_Len);
            Resp.Bytes (Pos + I) := Val.Bytes (I);
         end loop;
      end if;

      Resp.Bytes (Pos + L + 1) := CR_Byte;
      Resp.Bytes (Pos + L + 2) := LF_Byte;
      Resp.Len                 := Pos + L + 2;
   end Encode_Bulk_Value;

end NakedKV_RESP;
