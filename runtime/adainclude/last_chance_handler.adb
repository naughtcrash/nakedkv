with Interfaces;          use Interfaces;
with System.Machine_Code; use System.Machine_Code;
with System.Storage_Elements;

package body Last_Chance_Handler is

   COM1_Data : constant Unsigned_16 := 16#03F8#;
   COM1_LSR  : constant Unsigned_16 := 16#03FD#;

   procedure Out_Byte (Port : Unsigned_16; Val : Unsigned_8) is
   begin
      Asm ("outb %0, %1",
           Inputs   => (Unsigned_8'Asm_Input ("a", Val),
                        Unsigned_16'Asm_Input ("d", Port)),
           Volatile => True);
   end Out_Byte;

   function In_Byte (Port : Unsigned_16) return Unsigned_8 is
      Res : Unsigned_8;
   begin
      Asm ("inb %1, %0",
           Outputs  => Unsigned_8'Asm_Output ("=a", Res),
           Inputs   => Unsigned_16'Asm_Input ("d", Port),
           Volatile => True);
      return Res;
   end In_Byte;

   procedure Put_Char (C : Character) is
   begin
      for Spin in 1 .. 100_000 loop
         exit when (In_Byte (COM1_LSR) and 16#20#) /= 0;
      end loop;
      Out_Byte (COM1_Data, Unsigned_8 (Character'Pos (C)));
   end Put_Char;

   procedure Put_Str (S : String) is
   begin
      for I in S'Range loop
         Put_Char (S (I));
      end loop;
   end Put_Str;

   procedure Last_Chance_Handler
     (Msg  : System.Address;
      Line : Integer)
   is
      pragma Unreferenced (Msg);
      Val : Natural := (if Line >= 0 then Line else 0);
      Buf : String (1 .. 12) := (others => '0');
      Idx : Positive := 12;
   begin
      Put_Str (ASCII.CR & ASCII.LF & "[NAKEDKV-PANIC] Runtime check failed at line ");
      if Val = 0 then
         Put_Char ('0');
      else
         while Val > 0 and then Idx >= 1 loop
            Buf (Idx) := Character'Val (Character'Pos ('0') + (Val mod 10));
            Val := Val / 10;
            exit when Val = 0 or else Idx = 1;
            Idx := Idx - 1;
         end loop;
         Put_Str (Buf (Idx .. 12));
      end if;
      Put_Str (" - HALTING CPU." & ASCII.CR & ASCII.LF);

      loop
         Asm ("cli; hlt", Volatile => True);
      end loop;
   end Last_Chance_Handler;

end Last_Chance_Handler;
