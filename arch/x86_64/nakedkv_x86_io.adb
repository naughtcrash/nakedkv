with System.Machine_Code;     use System.Machine_Code;
with System.Storage_Elements; use System.Storage_Elements;

package body NakedKV_X86_IO is

   procedure Out_8 (Port : Unsigned_16; Val : Unsigned_8) is
   begin
      Asm ("outb %0, %1",
           Inputs   => (Unsigned_8'Asm_Input ("a", Val),
                        Unsigned_16'Asm_Input ("d", Port)),
           Volatile => True);
   end Out_8;

   procedure Out_16 (Port : Unsigned_16; Val : Unsigned_16) is
   begin
      Asm ("outw %0, %1",
           Inputs   => (Unsigned_16'Asm_Input ("a", Val),
                        Unsigned_16'Asm_Input ("d", Port)),
           Volatile => True);
   end Out_16;

   procedure Out_32 (Port : Unsigned_16; Val : Unsigned_32) is
   begin
      Asm ("outl %0, %1",
           Inputs   => (Unsigned_32'Asm_Input ("a", Val),
                        Unsigned_16'Asm_Input ("d", Port)),
           Volatile => True);
   end Out_32;

   function In_8 (Port : Unsigned_16) return Unsigned_8 is
      Res : Unsigned_8;
   begin
      Asm ("inb %1, %0",
           Outputs  => Unsigned_8'Asm_Output ("=a", Res),
           Inputs   => Unsigned_16'Asm_Input ("d", Port),
           Volatile => True);
      return Res;
   end In_8;

   function In_16 (Port : Unsigned_16) return Unsigned_16 is
      Res : Unsigned_16;
   begin
      Asm ("inw %1, %0",
           Outputs  => Unsigned_16'Asm_Output ("=a", Res),
           Inputs   => Unsigned_16'Asm_Input ("d", Port),
           Volatile => True);
      return Res;
   end In_16;

   function In_32 (Port : Unsigned_16) return Unsigned_32 is
      Res : Unsigned_32;
   begin
      Asm ("inl %1, %0",
           Outputs  => Unsigned_32'Asm_Output ("=a", Res),
           Inputs   => Unsigned_16'Asm_Input ("d", Port),
           Volatile => True);
      return Res;
   end In_32;

   function MMIO_Read_32 (Phys_Addr : Unsigned_64) return Unsigned_32 is
      Val : Unsigned_32
        with Address => To_Address (Integer_Address (Phys_Addr)),
             Import,
             Volatile;
   begin
      return Val;
   end MMIO_Read_32;

   procedure MMIO_Write_32 (Phys_Addr : Unsigned_64; Val : Unsigned_32) is
      Reg : Unsigned_32
        with Address => To_Address (Integer_Address (Phys_Addr)),
             Import,
             Volatile;
   begin
      Reg := Val;
   end MMIO_Write_32;

   function Mem_Read_8 (Phys_Addr : Unsigned_64) return Unsigned_8 is
      Val : Unsigned_8
        with Address => To_Address (Integer_Address (Phys_Addr)),
             Import,
             Volatile;
   begin
      return Val;
   end Mem_Read_8;

   function Mem_Read_16 (Phys_Addr : Unsigned_64) return Unsigned_16 is
      B0 : constant Unsigned_16 := Unsigned_16 (Mem_Read_8 (Phys_Addr));
      B1 : constant Unsigned_16 := Unsigned_16 (Mem_Read_8 (Phys_Addr + 1));
   begin
      return B0 or Shift_Left (B1, 8);
   end Mem_Read_16;

   function Mem_Read_32 (Phys_Addr : Unsigned_64) return Unsigned_32 is
      W0 : constant Unsigned_32 := Unsigned_32 (Mem_Read_16 (Phys_Addr));
      W1 : constant Unsigned_32 := Unsigned_32 (Mem_Read_16 (Phys_Addr + 2));
   begin
      return W0 or Shift_Left (W1, 16);
   end Mem_Read_32;

   function Mem_Read_64 (Phys_Addr : Unsigned_64) return Unsigned_64 is
      L0 : constant Unsigned_64 := Unsigned_64 (Mem_Read_32 (Phys_Addr));
      L1 : constant Unsigned_64 := Unsigned_64 (Mem_Read_32 (Phys_Addr + 4));
   begin
      return L0 or Shift_Left (L1, 32);
   end Mem_Read_64;

   procedure Mem_Write_8 (Phys_Addr : Unsigned_64; Val : Unsigned_8) is
      Dst : Unsigned_8
        with Address => To_Address (Integer_Address (Phys_Addr)),
             Import,
             Volatile;
   begin
      Dst := Val;
   end Mem_Write_8;

   procedure Mem_Write_64 (Phys_Addr : Unsigned_64; Val : Unsigned_64) is
      Dst : Unsigned_64
        with Address => To_Address (Integer_Address (Phys_Addr)),
             Import,
             Volatile;
   begin
      Dst := Val;
   end Mem_Write_64;

   function Read_TSC return Unsigned_64 is
      Lo, Hi : Unsigned_32;
   begin
      Asm ("rdtsc",
           Outputs  => (Unsigned_32'Asm_Output ("=a", Lo),
                        Unsigned_32'Asm_Output ("=d", Hi)),
           Volatile => True);
      return Unsigned_64 (Lo) or Shift_Left (Unsigned_64 (Hi), 32);
   end Read_TSC;

   procedure CPU_Pause is
   begin
      Asm ("pause", Volatile => True);
   end CPU_Pause;

   procedure Memory_Fence is
   begin
      Asm ("mfence", Clobber => "memory", Volatile => True);
   end Memory_Fence;

   procedure CPUID
     (Leaf     : Unsigned_32;
      Subleaf  : Unsigned_32;
      EAX_Out  : out Unsigned_32;
      EBX_Out  : out Unsigned_32;
      ECX_Out  : out Unsigned_32;
      EDX_Out  : out Unsigned_32)
   is
   begin
      Asm ("cpuid",
           Outputs  => (Unsigned_32'Asm_Output ("=a", EAX_Out),
                        Unsigned_32'Asm_Output ("=b", EBX_Out),
                        Unsigned_32'Asm_Output ("=c", ECX_Out),
                        Unsigned_32'Asm_Output ("=d", EDX_Out)),
           Inputs   => (Unsigned_32'Asm_Input ("a", Leaf),
                        Unsigned_32'Asm_Input ("c", Subleaf)),
           Volatile => True);
   end CPUID;

   procedure Try_Hardware_RdRand
     (Supported : Boolean;
      Success   : out Boolean;
      Rand_Val  : out Unsigned_64)
   is
      Val : Unsigned_64 := 0;
      Ok  : Unsigned_8  := 0;
   begin
      if not Supported then
         Success  := False;
         Rand_Val := Read_TSC;
         return;
      end if;

      Asm ("rdrand %0; setc %1",
           Outputs  => (Unsigned_64'Asm_Output ("=r", Val),
                        Unsigned_8'Asm_Output ("=qm", Ok)),
           Volatile => True);
      Success  := (Ok /= 0);
      Rand_Val := Val;
   end Try_Hardware_RdRand;

   function Atomic_Fetch_Add_64
     (Target_Addr : System.Address;
      Delta_Val   : Unsigned_64) return Unsigned_64
   is
      Prev : Unsigned_64 := Delta_Val;
   begin
      Asm ("lock xaddq %0, (%1)",
           Outputs  => Unsigned_64'Asm_Output ("+r", Prev),
           Inputs   => System.Address'Asm_Input ("r", Target_Addr),
           Clobber  => "memory,cc",
           Volatile => True);
      return Prev;
   end Atomic_Fetch_Add_64;

   function Atomic_Test_And_Set_8
     (Target_Addr : System.Address) return Unsigned_8
   is
      Old_Val : Unsigned_8 := 1;
   begin
      Asm ("xchgb %0, (%1)",
           Outputs  => Unsigned_8'Asm_Output ("+r", Old_Val),
           Inputs   => System.Address'Asm_Input ("r", Target_Addr),
           Clobber  => "memory",
           Volatile => True);
      return Old_Val;
   end Atomic_Test_And_Set_8;

   procedure Atomic_Clear_8 (Target_Addr : System.Address) is
   begin
      Asm ("movb $0, (%0)",
           Inputs   => System.Address'Asm_Input ("r", Target_Addr),
           Clobber  => "memory",
           Volatile => True);
   end Atomic_Clear_8;

   procedure Load_IDTR (IDTR_Addr : System.Address) is
   begin
      Asm ("lidt (%0)",
           Inputs   => System.Address'Asm_Input ("r", IDTR_Addr),
           Clobber  => "memory",
           Volatile => True);
   end Load_IDTR;

   procedure QEMU_Debug_Exit (Code : Unsigned_8) is
   begin
      Out_8 (16#00F4#, Code);
   end QEMU_Debug_Exit;

end NakedKV_X86_IO;
