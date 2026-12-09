------------------------------------------------------------------------------
--  NakedKV Freestanding Memory Builtins (memcpy, memmove, memset, memcmp)  --
--  Required by GCC codegen for composite assignments in -nostdlib builds.  --
------------------------------------------------------------------------------

with System;
with Interfaces;

package GNAT_Mem_Builtins is
   pragma Pure;

   function Memcpy
     (Dest : System.Address;
      Src  : System.Address;
      N    : Interfaces.Unsigned_64) return System.Address
     with Export, Convention => C, External_Name => "memcpy";

   function Memmove
     (Dest : System.Address;
      Src  : System.Address;
      N    : Interfaces.Unsigned_64) return System.Address
     with Export, Convention => C, External_Name => "memmove";

   function Memset
     (Dest : System.Address;
      Val  : Integer;
      N    : Interfaces.Unsigned_64) return System.Address
     with Export, Convention => C, External_Name => "memset";

   function Memcmp
     (S1 : System.Address;
      S2 : System.Address;
      N  : Interfaces.Unsigned_64) return Integer
     with Export, Convention => C, External_Name => "memcmp";

end GNAT_Mem_Builtins;
