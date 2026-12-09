------------------------------------------------------------------------------
--  NakedKV_Serial — 16550A UART Serial Console Driver (COM1 0x3F8)         --
--  SMP-safe spinlocked logging & non-blocking interactive RESP2/CLI input. --
------------------------------------------------------------------------------
with Interfaces;    use Interfaces;
with NakedKV_Types; use NakedKV_Types;

package NakedKV_Serial is
   pragma Preelaborate;

   procedure Init_COM1;

   procedure Acquire_Console_Lock;
   procedure Release_Console_Lock;

   procedure Put_Char (C : Character);
   procedure Put_Byte (B : Byte);
   procedure Put_String (S : String);
   procedure Put_Line (S : String);
   procedure Put_Bytes (Buf : Byte_Array);
   procedure Put_U64 (Val : Unsigned_64);
   procedure Put_Hex_32 (Val : Unsigned_32);
   procedure Put_Hex_64 (Val : Unsigned_64);
   procedure Put_Hex_8  (Val : Unsigned_8);

   --  Thread-safe atomic single-line logger for SMP cores
   procedure Log_Locked (S : String);

   --  Non-blocking byte read from COM1 RX FIFO
   procedure Try_Read_Byte
     (Has_Byte : out Boolean;
      B        : out Byte);

end NakedKV_Serial;
