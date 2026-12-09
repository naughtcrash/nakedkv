------------------------------------------------------------------------------
--  NakedKV_X86_IO — Bare-Metal x86-64 Hardware Primitives                  --
--  Layer: Hardware Runtime / Platform Abstraction (SPARK_Mode => Off)      --
------------------------------------------------------------------------------
with System;
with Interfaces; use Interfaces;

package NakedKV_X86_IO is
   pragma Preelaborate;

   procedure Out_8  (Port : Unsigned_16; Val : Unsigned_8)  with Inline;
   procedure Out_16 (Port : Unsigned_16; Val : Unsigned_16) with Inline;
   procedure Out_32 (Port : Unsigned_16; Val : Unsigned_32) with Inline;

   function In_8  (Port : Unsigned_16) return Unsigned_8  with Inline;
   function In_16 (Port : Unsigned_16) return Unsigned_16 with Inline;
   function In_32 (Port : Unsigned_16) return Unsigned_32 with Inline;

   function MMIO_Read_32  (Phys_Addr : Unsigned_64) return Unsigned_32 with Inline;
   procedure MMIO_Write_32 (Phys_Addr : Unsigned_64; Val : Unsigned_32) with Inline;

   function Mem_Read_8  (Phys_Addr : Unsigned_64) return Unsigned_8  with Inline;
   function Mem_Read_16 (Phys_Addr : Unsigned_64) return Unsigned_16 with Inline;
   function Mem_Read_32 (Phys_Addr : Unsigned_64) return Unsigned_32 with Inline;
   function Mem_Read_64 (Phys_Addr : Unsigned_64) return Unsigned_64 with Inline;

   procedure Mem_Write_8  (Phys_Addr : Unsigned_64; Val : Unsigned_8)  with Inline;
   procedure Mem_Write_64 (Phys_Addr : Unsigned_64; Val : Unsigned_64) with Inline;

   function Read_TSC return Unsigned_64 with Inline;
   procedure CPU_Pause with Inline;
   procedure Memory_Fence with Inline;

   procedure CPUID
     (Leaf     : Unsigned_32;
      Subleaf  : Unsigned_32;
      EAX_Out  : out Unsigned_32;
      EBX_Out  : out Unsigned_32;
      ECX_Out  : out Unsigned_32;
      EDX_Out  : out Unsigned_32);

   --  Hardware Entropy via x86-64 RDRAND when supported (Section 5 & 17)
   procedure Try_Hardware_RdRand
     (Supported : Boolean;
      Success   : out Boolean;
      Rand_Val  : out Unsigned_64);

   --  Atomic 64-bit fetch-and-add (`lock xaddq`) for hardware core counters
   function Atomic_Fetch_Add_64
     (Target_Addr : System.Address;
      Delta_Val   : Unsigned_64) return Unsigned_64;

   --  Atomic byte test-and-set (`xchgb`) for bare-metal spinlocks
   function Atomic_Test_And_Set_8
     (Target_Addr : System.Address) return Unsigned_8;

   procedure Atomic_Clear_8 (Target_Addr : System.Address) with Inline;

   procedure Load_IDTR (IDTR_Addr : System.Address);

   --  QEMU ISA Debug Exit port (0xF4) for automated CI boot verification
   procedure QEMU_Debug_Exit (Code : Unsigned_8);

end NakedKV_X86_IO;
