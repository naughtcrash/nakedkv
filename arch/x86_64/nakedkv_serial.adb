with NakedKV_X86_IO; use NakedKV_X86_IO;

package body NakedKV_Serial is

   COM1_Base : constant Unsigned_16 := 16#03F8#;
   COM1_IER  : constant Unsigned_16 := COM1_Base + 1;
   COM1_FCR  : constant Unsigned_16 := COM1_Base + 2;
   COM1_LCR  : constant Unsigned_16 := COM1_Base + 3;
   COM1_MCR  : constant Unsigned_16 := COM1_Base + 4;
   COM1_LSR  : constant Unsigned_16 := COM1_Base + 5;

   Serial_Spinlock : Unsigned_8 := 0 with Volatile;

   Hex_Chars : constant array (Unsigned_64 range 0 .. 15) of Character :=
     ('0', '1', '2', '3', '4', '5', '6', '7',
      '8', '9', 'A', 'B', 'C', 'D', 'E', 'F');

   procedure Init_COM1 is
   begin
      Out_8 (COM1_IER, 16#00#); --  Disable UART interrupts (polled bare-metal mode)
      Out_8 (COM1_LCR, 16#80#); --  Enable DLAB
      Out_8 (COM1_Base, 16#01#); --  115200 baud (divisor = 1)
      Out_8 (COM1_IER, 16#00#);
      Out_8 (COM1_LCR, 16#03#); --  8 bits, no parity, 1 stop bit
      Out_8 (COM1_FCR, 16#C7#); --  Enable & clear 14-byte RX/TX FIFOs
      Out_8 (COM1_MCR, 16#0B#); --  DTR + RTS + OUT2
   end Init_COM1;

   procedure Acquire_Console_Lock is
   begin
      while Atomic_Test_And_Set_8 (Serial_Spinlock'Address) /= 0 loop
         CPU_Pause;
      end loop;
   end Acquire_Console_Lock;

   procedure Release_Console_Lock is
   begin
      Atomic_Clear_8 (Serial_Spinlock'Address);
   end Release_Console_Lock;

   procedure Put_Byte (B : Byte) is
   begin
      for Spin in 1 .. 200_000 loop
         exit when (In_8 (COM1_LSR) and 16#20#) /= 0;
         CPU_Pause;
      end loop;
      Out_8 (COM1_Base, B);
   end Put_Byte;

   procedure Put_Char (C : Character) is
   begin
      Put_Byte (Byte (Character'Pos (C)));
   end Put_Char;

   procedure Put_String (S : String) is
   begin
      for I in S'Range loop
         Put_Char (S (I));
      end loop;
   end Put_String;

   procedure Put_Line (S : String) is
   begin
      Put_String (S);
      Put_Char (ASCII.CR);
      Put_Char (ASCII.LF);
   end Put_Line;

   procedure Put_Bytes (Buf : Byte_Array) is
   begin
      for I in Buf'Range loop
         Put_Byte (Buf (I));
      end loop;
   end Put_Bytes;

   procedure Put_U64 (Val : Unsigned_64) is
      Tmp : String (1 .. 20) := (others => '0');
      V   : Unsigned_64      := Val;
      Idx : Positive         := 20;
   begin
      if V = 0 then
         Put_Char ('0');
         return;
      end if;

      while V > 0 loop
         Tmp (Idx) := Character'Val (Character'Pos ('0') + Natural (V mod 10));
         V := V / 10;
         exit when V = 0 or else Idx = 1;
         Idx := Idx - 1;
      end loop;
      Put_String (Tmp (Idx .. 20));
   end Put_U64;

   procedure Put_Hex_8 (Val : Unsigned_8) is
   begin
      Put_Char (Hex_Chars (Unsigned_64 (Shift_Right (Val, 4)) and 16#F#));
      Put_Char (Hex_Chars (Unsigned_64 (Val) and 16#F#));
   end Put_Hex_8;

   procedure Put_Hex_32 (Val : Unsigned_32) is
   begin
      Put_String ("0x");
      for Nib in reverse 0 .. 7 loop
         Put_Char
           (Hex_Chars
              (Unsigned_64 (Shift_Right (Val, Nib * 4)) and 16#F#));
      end loop;
   end Put_Hex_32;

   procedure Put_Hex_64 (Val : Unsigned_64) is
   begin
      Put_String ("0x");
      for Nib in reverse 0 .. 15 loop
         Put_Char
           (Hex_Chars (Shift_Right (Val, Nib * 4) and 16#F#));
      end loop;
   end Put_Hex_64;

   procedure Log_Locked (S : String) is
   begin
      Acquire_Console_Lock;
      Put_Line (S);
      Release_Console_Lock;
   end Log_Locked;

   procedure Try_Read_Byte
     (Has_Byte : out Boolean;
      B        : out Byte)
   is
   begin
      if (In_8 (COM1_LSR) and 16#01#) /= 0 then
         B        := In_8 (COM1_Base);
         Has_Byte := True;
      else
         B        := 0;
         Has_Byte := False;
      end if;
   end Try_Read_Byte;

end NakedKV_Serial;
