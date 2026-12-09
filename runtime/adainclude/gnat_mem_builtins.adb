with System.Storage_Elements; use System.Storage_Elements;
with Interfaces;              use Interfaces;

package body GNAT_Mem_Builtins is
   use type System.Address;

   function Byte_At (Base : System.Address; Off : Unsigned_64) return Storage_Element is
      Addr : constant System.Address := To_Address (To_Integer (Base) + Integer_Address (Off));
      B    : Storage_Element with Address => Addr, Import;
   begin
      return B;
   end Byte_At;

   procedure Set_Byte_At (Base : System.Address; Off : Unsigned_64; V : Storage_Element) is
      Addr : constant System.Address := To_Address (To_Integer (Base) + Integer_Address (Off));
      B    : Storage_Element with Address => Addr, Import;
   begin
      B := V;
   end Set_Byte_At;

   function Memcpy
     (Dest : System.Address;
      Src  : System.Address;
      N    : Unsigned_64) return System.Address
   is
      I : Unsigned_64 := 0;
   begin
      while I < N loop
         Set_Byte_At (Dest, I, Byte_At (Src, I));
         I := I + 1;
      end loop;
      return Dest;
   end Memcpy;

   function Memmove
     (Dest : System.Address;
      Src  : System.Address;
      N    : Unsigned_64) return System.Address
   is
      I : Unsigned_64;
   begin
      if N = 0 or else Dest = Src then
         return Dest;
      end if;

      if To_Integer (Dest) < To_Integer (Src) then
         I := 0;
         while I < N loop
            Set_Byte_At (Dest, I, Byte_At (Src, I));
            I := I + 1;
         end loop;
      else
         I := N;
         while I > 0 loop
            I := I - 1;
            Set_Byte_At (Dest, I, Byte_At (Src, I));
         end loop;
      end if;
      return Dest;
   end Memmove;

   function Memset
     (Dest : System.Address;
      Val  : Integer;
      N    : Unsigned_64) return System.Address
   is
      Byte_Val : constant Storage_Element :=
        Storage_Element (Unsigned_32 (Val) and 16#FF#);
      I : Unsigned_64 := 0;
   begin
      while I < N loop
         Set_Byte_At (Dest, I, Byte_Val);
         I := I + 1;
      end loop;
      return Dest;
   end Memset;

   function Memcmp
     (S1 : System.Address;
      S2 : System.Address;
      N  : Unsigned_64) return Integer
   is
      I  : Unsigned_64 := 0;
      B1 : Storage_Element;
      B2 : Storage_Element;
   begin
      while I < N loop
         B1 := Byte_At (S1, I);
         B2 := Byte_At (S2, I);
         if B1 < B2 then
            return -1;
         elsif B1 > B2 then
            return 1;
         end if;
         I := I + 1;
      end loop;
      return 0;
   end Memcmp;

end GNAT_Mem_Builtins;
