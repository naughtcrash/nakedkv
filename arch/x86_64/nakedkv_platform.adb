with System.Storage_Elements; use System.Storage_Elements;
with NakedKV_X86_IO;          use NakedKV_X86_IO;
with NakedKV_Serial;          use NakedKV_Serial;

package body NakedKV_Platform is

   --  Imported symbols from boot/multiboot2_entry.S
   MB2_Boot_Magic : Unsigned_64
     with Import, Convention => C, External_Name => "mb2_boot_magic";
   MB2_Boot_Info_Addr : Unsigned_64
     with Import, Convention => C, External_Name => "mb2_boot_info_addr";
   Boot_PML4_Phys_Addr : Unsigned_64
     with Import, Convention => C, External_Name => "boot_pml4_phys_addr";
   HW_NX_Enabled : Unsigned_32
     with Import, Convention => C, External_Name => "hw_nx_enabled";

   AP_Trampoline_Start : Unsigned_8
     with Import, Convention => C, External_Name => "ap_trampoline_start";
   AP_Trampoline_End : Unsigned_8
     with Import, Convention => C, External_Name => "ap_trampoline_end";
   AP_Stacks_Base : Unsigned_8
     with Import, Convention => C, External_Name => "ap_stacks_base";

   ISR_Default_Exception : Unsigned_8
     with Import, Convention => C, External_Name => "isr_default_exception";
   ISR_Spurious_APIC : Unsigned_8
     with Import, Convention => C, External_Name => "isr_spurious_apic";

   ---------------------------------------------------------------------------
   --  x86-64 Interrupt Descriptor Table (256 x 16-byte Gates)              --
   ---------------------------------------------------------------------------
   type IDT_Entry is record
      Offset_Low  : Unsigned_16 := 0;
      Selector    : Unsigned_16 := 0;
      IST         : Unsigned_8  := 0;
      Type_Attr   : Unsigned_8  := 0;
      Offset_Mid  : Unsigned_16 := 0;
      Offset_High : Unsigned_32 := 0;
      Zero_Res    : Unsigned_32 := 0;
   end record with Pack, Size => 128;

   type IDT_Array is array (0 .. 255) of IDT_Entry with Alignment => 16;

   type IDTR_Descriptor is record
      Limit : Unsigned_16;
      Base  : Unsigned_64;
   end record with Pack, Size => 80;

   Kernel_IDT  : IDT_Array;
   Kernel_IDTR : IDTR_Descriptor;

   procedure Set_IDT_Gate (Vec : Natural; Handler_Addr : Unsigned_64) is
   begin
      Kernel_IDT (Vec) :=
        (Offset_Low  => Unsigned_16 (Handler_Addr and 16#FFFF#),
         Selector    => 16#0008#, --  64-bit Ring-0 Code Segment
         IST         => 0,
         Type_Attr   => 16#8E#,   --  Present, DPL=0, 64-bit Interrupt Gate
         Offset_Mid  => Unsigned_16 (Shift_Right (Handler_Addr, 16) and 16#FFFF#),
         Offset_High => Unsigned_32 (Shift_Right (Handler_Addr, 32) and 16#FFFF_FFFF#),
         Zero_Res    => 0);
   end Set_IDT_Gate;

   procedure Init_IDT is
      Exc_Addr  : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (ISR_Default_Exception'Address));
      Spur_Addr : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (ISR_Spurious_APIC'Address));
   begin
      for V in 0 .. 255 loop
         if V = 255 then
            Set_IDT_Gate (V, Spur_Addr);
         else
            Set_IDT_Gate (V, Exc_Addr);
         end if;
      end loop;

      Kernel_IDTR :=
        (Limit => Unsigned_16 (256 * 16 - 1),
         Base  => Unsigned_64 (To_Integer (Kernel_IDT'Address)));
      Load_IDTR (Kernel_IDTR'Address);
   end Init_IDT;

   procedure Exception_Report
     (Vector : Unsigned_64;
      RIP    : Unsigned_64)
   is
   begin
      Put_String (ASCII.CR & ASCII.LF & "[X86-EXCEPTION] Vector=");
      Put_U64 (Vector);
      Put_String (" RIP=");
      Put_Hex_64 (RIP);
      Put_Line (" - CPU Halted.");
   end Exception_Report;

   ---------------------------------------------------------------------------
   --  Local APIC Constants & Helpers                                       --
   ---------------------------------------------------------------------------
   LAPIC_Reg_ID      : constant Unsigned_64 := 16#0020#;
   LAPIC_Reg_SVR     : constant Unsigned_64 := 16#00F0#;
   LAPIC_Reg_ESR     : constant Unsigned_64 := 16#0280#;
   LAPIC_Reg_ICR_Low : constant Unsigned_64 := 16#0300#;
   LAPIC_Reg_ICR_Hi  : constant Unsigned_64 := 16#0310#;

   Active_LAPIC_Base : Unsigned_64 := 16#FEE0_0000#;
   Discovered_LAPICs : Core_LAPIC_Array := (others => 0);
   Discovered_Count  : Natural := 0;

   function Read_Current_HW_LAPIC_ID return Unsigned_8 is
      Raw : constant Unsigned_32 :=
        MMIO_Read_32 (Active_LAPIC_Base + LAPIC_Reg_ID);
   begin
      return Unsigned_8 (Shift_Right (Raw, 24) and 16#FF#);
   end Read_Current_HW_LAPIC_ID;

   procedure Enable_Local_APIC is
      SVR : Unsigned_32;
   begin
      SVR := MMIO_Read_32 (Active_LAPIC_Base + LAPIC_Reg_SVR);
      --  Set Bit 8 (APIC Software Enable) and Spurious Vector 0xFF
      MMIO_Write_32 (Active_LAPIC_Base + LAPIC_Reg_SVR, SVR or 16#01FF#);
   end Enable_Local_APIC;

   procedure Delay_Approx_Us (Micros : Natural) is
   begin
      --  Port 0x80 (POST diagnostic port) takes ~1 microsecond per I/O cycle on PC/QEMU
      for I in 1 .. Micros loop
         pragma Unreferenced (I);
         declare
            Dummy : constant Unsigned_8 := In_8 (16#0080#);
            pragma Unreferenced (Dummy);
         begin
            CPU_Pause;
         end;
      end loop;
   end Delay_Approx_Us;

   ---------------------------------------------------------------------------
   --  Per-Core Cache-Line-Padded Worker Mailboxes                          --
   ---------------------------------------------------------------------------
   type Core_Mailbox is record
      Job_State   : Unsigned_64 := 0; --  0 = Idle, 1 = Pending, 2 = Done
      Job_Arg     : Unsigned_64 := 0;
      Exec_LAPIC  : Unsigned_8  := 0;
      Pad         : Byte_Array (1 .. 47) := (others => 0);
   end record with Alignment => 64;

   Mailboxes      : array (Core_ID) of Core_Mailbox with Volatile;
   Global_Handler : AP_Job_Handler := null;
   Parallel_Gate  : Unsigned_64    := 0 with Volatile;

   procedure Register_AP_Job_Handler (Handler : AP_Job_Handler) is
   begin
      Global_Handler := Handler;
      Memory_Fence;
   end Register_AP_Job_Handler;

   --  64-Bit Native Application Processor Main Execution Loop (M5 & M6)
   procedure AP_Main_Entry (Raw_Core : Unsigned_64) is
      C     : constant Core_ID := Core_ID (Raw_Core mod Unsigned_64 (Max_Cores));
      HW_ID : Unsigned_8;
   begin
      Load_IDTR (Kernel_IDTR'Address);
      Enable_Local_APIC;
      HW_ID := Read_Current_HW_LAPIC_ID;

      Core_HW_LAPIC_ID (C) := HW_ID;
      Core_Last_TSC (C)    := Read_TSC;
      Memory_Fence;
      Core_Online_Flag (C) := 1;
      Memory_Fence;

      --  Dedicated non-preemptive per-core worker polling loop (Section 6)
      loop
         Core_Loop_Ticks (C) := Core_Loop_Ticks (C) + 1;
         Core_Last_TSC (C)   := Read_TSC;

         --  Participate in simultaneous hardware multicore challenge gate
         if Parallel_Gate = 1 then
            declare
               Prev : constant Unsigned_64 :=
                 Atomic_Fetch_Add_64 (Core_Tasks_Exec (C)'Address, 1);
               pragma Unreferenced (Prev);
            begin
               null;
            end;
         end if;

         --  Check per-core shard execution mailbox
         if Mailboxes (C).Job_State = 1 then
            Memory_Fence;
            if Global_Handler /= null then
               Global_Handler (C, Mailboxes (C).Job_Arg);
            end if;
            Mailboxes (C).Exec_LAPIC := Read_Current_HW_LAPIC_ID;
            declare
               Prev : constant Unsigned_64 :=
                 Atomic_Fetch_Add_64 (Core_Tasks_Exec (C)'Address, 1);
               pragma Unreferenced (Prev);
            begin
               null;
            end;
            Memory_Fence;
            Mailboxes (C).Job_State := 2;
            Memory_Fence;
         end if;

         CPU_Pause;
      end loop;
   end AP_Main_Entry;

   procedure Dispatch_And_Await_AP
     (Target_Core : Core_ID;
      Job_Arg     : Unsigned_64;
      Executed_On : out Unsigned_8)
   is
   begin
      if Target_Core = 0 or else Core_Online_Flag (Target_Core) = 0 then
         if Global_Handler /= null then
            Global_Handler (0, Job_Arg);
         end if;
         Core_Tasks_Exec (0) := Core_Tasks_Exec (0) + 1;
         Executed_On := Core_HW_LAPIC_ID (0);
         return;
      end if;

      Mailboxes (Target_Core).Job_Arg   := Job_Arg;
      Memory_Fence;
      Mailboxes (Target_Core).Job_State := 1;
      Memory_Fence;

      while Mailboxes (Target_Core).Job_State /= 2 loop
         CPU_Pause;
      end loop;

      Executed_On := Mailboxes (Target_Core).Exec_LAPIC;
      Mailboxes (Target_Core).Job_State := 0;
      Memory_Fence;
   end Dispatch_And_Await_AP;

   ---------------------------------------------------------------------------
   --  ACPI RSDP / RSDT / MADT ("APIC") & SRAT ("SRAT") Discovery           --
   ---------------------------------------------------------------------------
   function Match_Sig_4 (Phys : Unsigned_64; Sig : String) return Boolean is
   begin
      return Mem_Read_8 (Phys + 0) = Character'Pos (Sig (Sig'First + 0))
        and then Mem_Read_8 (Phys + 1) = Character'Pos (Sig (Sig'First + 1))
        and then Mem_Read_8 (Phys + 2) = Character'Pos (Sig (Sig'First + 2))
        and then Mem_Read_8 (Phys + 3) = Character'Pos (Sig (Sig'First + 3));
   end Match_Sig_4;

   function Match_RSDP (Phys : Unsigned_64) return Boolean is
   begin
      return Match_Sig_4 (Phys, "RSD ")
        and then Match_Sig_4 (Phys + 4, "PTR ");
   end Match_RSDP;

   procedure Parse_MADT (MADT_Phys : Unsigned_64; Info : in out Hardware_Info) is
      Total_Len : constant Unsigned_32 := Mem_Read_32 (MADT_Phys + 4);
      LAPIC_Adr : constant Unsigned_32 := Mem_Read_32 (MADT_Phys + 36);
      Offset    : Unsigned_64 := 44;
   begin
      if LAPIC_Adr /= 0 then
         Active_LAPIC_Base    := Unsigned_64 (LAPIC_Adr);
         Info.LAPIC_Phys_Base := Active_LAPIC_Base;
      end if;

      while Offset + 2 <= Unsigned_64 (Total_Len) loop
         declare
            Entry_Type : constant Unsigned_8 := Mem_Read_8 (MADT_Phys + Offset);
            Entry_Len  : constant Unsigned_8 := Mem_Read_8 (MADT_Phys + Offset + 1);
         begin
            exit when Entry_Len < 2;
            --  Entry Type 0 = Processor Local APIC
            if Entry_Type = 0 and then Entry_Len >= 8 then
               declare
                  APIC_ID : constant Unsigned_8  := Mem_Read_8 (MADT_Phys + Offset + 3);
                  Flags   : constant Unsigned_32 := Mem_Read_32 (MADT_Phys + Offset + 4);
               begin
                  --  Bit 0 = Processor Enabled, Bit 1 = Online Capable
                  if (Flags and 16#03#) /= 0 and then Discovered_Count < Max_Cores then
                     Discovered_LAPICs (Core_ID (Discovered_Count)) := APIC_ID;
                     Discovered_Count := Discovered_Count + 1;
                  end if;
               end;
            end if;
            Offset := Offset + Unsigned_64 (Entry_Len);
         end;
      end loop;

      if Discovered_Count >= 1 then
         Info.Detected_CPUs := Discovered_Count;
      end if;
   end Parse_MADT;

   LAPIC_To_NUMA : array (Unsigned_8) of Natural := (others => 0);

   --  Parse ACPI SRAT ("SRAT") for Multi-Socket NUMA Proximity Domains (Section 5 & 15)
   procedure Parse_SRAT (SRAT_Phys : Unsigned_64; Info : in out Hardware_Info) is
      Total_Len  : constant Unsigned_32 := Mem_Read_32 (SRAT_Phys + 4);
      Offset     : Unsigned_64          := 48;
      Max_Domain : Natural              := 0;
      Found_Dom  : Boolean              := False;
   begin
      if Total_Len < 48 or else Total_Len > 32_768 then
         return;
      end if;

      while Offset + 2 <= Unsigned_64 (Total_Len) loop
         declare
            Sub_Type : constant Unsigned_8 := Mem_Read_8 (SRAT_Phys + Offset);
            Sub_Len  : constant Unsigned_8 := Mem_Read_8 (SRAT_Phys + Offset + 1);
         begin
            exit when Sub_Len < 2 or else Offset + Unsigned_64 (Sub_Len) > Unsigned_64 (Total_Len);

            --  Type 0: Processor Local APIC/SAPIC Affinity Structure (16 bytes)
            if Sub_Type = 0 and then Sub_Len >= 16 then
               declare
                  Prox_Lo : constant Unsigned_8  := Mem_Read_8 (SRAT_Phys + Offset + 2);
                  APIC_ID : constant Unsigned_8  := Mem_Read_8 (SRAT_Phys + Offset + 3);
                  Flags   : constant Unsigned_32 := Mem_Read_32 (SRAT_Phys + Offset + 4);
                  Dom     : constant Natural     := Natural (Prox_Lo and 16#0F#);
               begin
                  if (Flags and 16#01#) /= 0 then
                     LAPIC_To_NUMA (APIC_ID) := Dom;
                     Found_Dom := True;
                     if Dom > Max_Domain then
                        Max_Domain := Dom;
                     end if;
                  end if;
               end;

            --  Type 1: Memory Affinity Structure (40 bytes)
            elsif Sub_Type = 1 and then Sub_Len >= 40 then
               declare
                  Dom   : constant Natural :=
                    Natural (Mem_Read_32 (SRAT_Phys + Offset + 2) and 16#0F#);
                  Flags : constant Unsigned_32 := Mem_Read_32 (SRAT_Phys + Offset + 28);
               begin
                  if (Flags and 16#01#) /= 0 then
                     Found_Dom := True;
                     if Dom > Max_Domain then
                        Max_Domain := Dom;
                     end if;
                  end if;
               end;
            end if;

            Offset := Offset + Unsigned_64 (Sub_Len);
         end;
      end loop;

      if Found_Dom then
         Info.NUMA_Nodes := Max_Domain + 1;
      end if;
   end Parse_SRAT;

   --  Parse ACPI DMAR ("DMAR") for Intel VT-d IOMMU DMA Remapping Units (Section 17)
   procedure Parse_DMAR (DMAR_Phys : Unsigned_64; Info : in out Hardware_Info) is
      Total_Len : constant Unsigned_32 := Mem_Read_32 (DMAR_Phys + 4);
      Offset    : Unsigned_64          := 48;
   begin
      if Total_Len < 48 or else Total_Len > 32_768 then
         return;
      end if;

      while Offset + 4 <= Unsigned_64 (Total_Len) loop
         declare
            R_Type : constant Unsigned_16 := Mem_Read_16 (DMAR_Phys + Offset);
            R_Len  : constant Unsigned_16 := Mem_Read_16 (DMAR_Phys + Offset + 2);
         begin
            exit when R_Len < 4 or else Offset + Unsigned_64 (R_Len) > Unsigned_64 (Total_Len);
            --  Type 0: DRHD (DMA Remapping Hardware Unit Definition)
            if R_Type = 0 and then R_Len >= 16 then
               declare
                  Reg_Base : constant Unsigned_64 := Mem_Read_64 (DMAR_Phys + Offset + 8);
               begin
                  if Reg_Base /= 0 then
                     Info.Has_IOMMU       := True;
                     Info.IOMMU_Phys_Base := Reg_Base;
                     --  Quiesce any pre-boot UEFI VT-d DMA translation (GSTS.TES bit 31)
                     --  so bare-metal Ring-0 identity-mapped NIC DMA rings are not blocked
                     --  by reclaimed UEFI firmware root/context tables.
                     declare
                        GSTS : constant Unsigned_32 := MMIO_Read_32 (Reg_Base + 16#1C#);
                     begin
                        if (GSTS and 16#8000_0000#) /= 0 then
                           MMIO_Write_32 (Reg_Base + 16#18#, GSTS and 16#16FF_FFFF#);
                           for Spin in 1 .. 10_000 loop
                              pragma Unreferenced (Spin);
                              exit when (MMIO_Read_32 (Reg_Base + 16#1C#) and 16#8000_0000#) = 0;
                              CPU_Pause;
                           end loop;
                        end if;
                     end;
                     return;
                  end if;
               end;
            end if;
            Offset := Offset + Unsigned_64 (R_Len);
         end;
      end loop;
   end Parse_DMAR;

   procedure Bind_Core_NUMA_Topology is
   begin
      if Discovered_Count >= 1 then
         for C in 0 .. Core_ID (Discovered_Count - 1) loop
            Core_NUMA_Node (C) := LAPIC_To_NUMA (Discovered_LAPICs (C));
         end loop;
      end if;
   end Bind_Core_NUMA_Topology;

   procedure Parse_ACPI_From_RSDP (RSDP_Phys : Unsigned_64; Info : in out Hardware_Info) is
      Rev       : constant Unsigned_8  := Mem_Read_8 (RSDP_Phys + 15);
      RSDT_Phys : constant Unsigned_32 := Mem_Read_32 (RSDP_Phys + 16);
      RSDT_Len  : Unsigned_32;
      Entries   : Natural;
   begin
      LAPIC_To_NUMA := (others => 0);

      --  Prefer 64-bit XSDT when ACPI 2.0+ Revision >= 2 is present (UEFI servers)
      if Rev >= 2 then
         declare
            XSDT_Phys : constant Unsigned_64 := Mem_Read_64 (RSDP_Phys + 24);
            XSDT_Len  : Unsigned_32;
         begin
            if XSDT_Phys /= 0 and then Match_Sig_4 (XSDT_Phys, "XSDT") then
               XSDT_Len := Mem_Read_32 (XSDT_Phys + 4);
               if XSDT_Len >= 36 and then XSDT_Len <= 16_384 then
                  Entries := Natural ((XSDT_Len - 36) / 8);
                  for I in 0 .. Entries - 1 loop
                     declare
                        Tbl_Phys : constant Unsigned_64 :=
                          Mem_Read_64 (XSDT_Phys + 36 + Unsigned_64 (I * 8));
                     begin
                        if Tbl_Phys /= 0 then
                           if Match_Sig_4 (Tbl_Phys, "APIC") then
                              Parse_MADT (Tbl_Phys, Info);
                           elsif Match_Sig_4 (Tbl_Phys, "SRAT") then
                              Parse_SRAT (Tbl_Phys, Info);
                           elsif Match_Sig_4 (Tbl_Phys, "DMAR") then
                              Parse_DMAR (Tbl_Phys, Info);
                           end if;
                        end if;
                     end;
                  end loop;
                  Bind_Core_NUMA_Topology;
                  return;
               end if;
            end if;
         end;
      end if;

      if RSDT_Phys = 0 or else not Match_Sig_4 (Unsigned_64 (RSDT_Phys), "RSDT") then
         return;
      end if;

      RSDT_Len := Mem_Read_32 (Unsigned_64 (RSDT_Phys) + 4);
      if RSDT_Len < 36 or else RSDT_Len > 16_384 then
         return;
      end if;

      Entries := Natural ((RSDT_Len - 36) / 4);
      for I in 0 .. Entries - 1 loop
         declare
            Tbl_Phys : constant Unsigned_64 :=
              Unsigned_64 (Mem_Read_32 (Unsigned_64 (RSDT_Phys) + 36 + Unsigned_64 (I * 4)));
         begin
            if Tbl_Phys /= 0 then
               if Match_Sig_4 (Tbl_Phys, "APIC") then
                  Parse_MADT (Tbl_Phys, Info);
               elsif Match_Sig_4 (Tbl_Phys, "SRAT") then
                  Parse_SRAT (Tbl_Phys, Info);
               elsif Match_Sig_4 (Tbl_Phys, "DMAR") then
                  Parse_DMAR (Tbl_Phys, Info);
               end if;
            end if;
         end;
      end loop;
      Bind_Core_NUMA_Topology;
   end Parse_ACPI_From_RSDP;

   ---------------------------------------------------------------------------
   --  Hardware Discovery: CPUID, Multiboot2 Memory Map, ACPI               --
   ---------------------------------------------------------------------------
   procedure Discover_Hardware (Info : out Hardware_Info) is
      EAX, EBX, ECX, EDX : Unsigned_32;
      RSDP_Found : Boolean := False;
   begin
      Info := (others => <>);
      Discovered_Count := 0;

      --  1. CPUID Leaf 0 (Vendor String) & Leaf 1 (Features + Logical CPUs)
      CPUID (0, 0, EAX, EBX, ECX, EDX);
      for B in 0 .. 3 loop
         Info.CPU_Vendor (1 + B) :=
           Character'Val (Natural (Shift_Right (EBX, B * 8) and 16#FF#));
         Info.CPU_Vendor (5 + B) :=
           Character'Val (Natural (Shift_Right (EDX, B * 8) and 16#FF#));
         Info.CPU_Vendor (9 + B) :=
           Character'Val (Natural (Shift_Right (ECX, B * 8) and 16#FF#));
      end loop;

      CPUID (1, 0, EAX, EBX, ECX, EDX);
      Info.Has_TSC    := (EDX and Shift_Left (1, 4)) /= 0;
      Info.Has_APIC   := (EDX and Shift_Left (1, 9)) /= 0;
      Info.Has_SSE2   := (EDX and Shift_Left (1, 26)) /= 0;
      Info.Has_RdRand := (ECX and Shift_Left (1, 30)) /= 0;
      Info.Has_NX_WX  := (HW_NX_Enabled /= 0);

      declare
         Ok_Rand : Boolean;
      begin
         Try_Hardware_RdRand (Info.Has_RdRand, Ok_Rand, Info.Entropy_Seed);
         if not Ok_Rand then
            Info.Entropy_Seed := Read_TSC xor 16#9E37_79B9_7F4A_7C15#;
         end if;
      end;

      --  2. Parse Multiboot2 Boot Information Structure
      if (MB2_Boot_Magic and 16#FFFF_FFFF#) = 16#36D7_6289#
        and then MB2_Boot_Info_Addr /= 0
      then
         Info.MB2_Valid := True;
         declare
            Total_Size : constant Unsigned_32 := Mem_Read_32 (MB2_Boot_Info_Addr);
            Tag_Off    : Unsigned_64 := 8;
         begin
            while Tag_Off + 8 <= Unsigned_64 (Total_Size) loop
               declare
                  Tag_Type : constant Unsigned_32 :=
                    Mem_Read_32 (MB2_Boot_Info_Addr + Tag_Off);
                  Tag_Size : constant Unsigned_32 :=
                    Mem_Read_32 (MB2_Boot_Info_Addr + Tag_Off + 4);
               begin
                  exit when Tag_Type = 0 or else Tag_Size < 8;

                  --  Tag 1: Boot Command Line (e.g. "node=2")
                  if Tag_Type = 1 and then Tag_Size >= 14 then
                     for Pos in 8 .. Unsigned_64 (Tag_Size - 6) loop
                        if Pos + 6 <= Unsigned_64 (Tag_Size)
                          and then Mem_Read_8 (MB2_Boot_Info_Addr + Tag_Off + Pos) = Character'Pos ('n')
                          and then Mem_Read_8 (MB2_Boot_Info_Addr + Tag_Off + Pos + 1) = Character'Pos ('o')
                          and then Mem_Read_8 (MB2_Boot_Info_Addr + Tag_Off + Pos + 2) = Character'Pos ('d')
                          and then Mem_Read_8 (MB2_Boot_Info_Addr + Tag_Off + Pos + 3) = Character'Pos ('e')
                          and then Mem_Read_8 (MB2_Boot_Info_Addr + Tag_Off + Pos + 4) = Character'Pos ('=')
                        then
                           declare
                              Ch : constant Unsigned_8 :=
                                Mem_Read_8 (MB2_Boot_Info_Addr + Tag_Off + Pos + 5);
                           begin
                              if Ch >= Character'Pos ('1') and then Ch <= Character'Pos ('8') then
                                 Info.Boot_Node_ID := Natural (Ch - Character'Pos ('0'));
                              end if;
                           end;
                        end if;
                     end loop;

                  --  Tag 6: Physical Memory Map (e820-style entries)
                  elsif Tag_Type = 6 and then Tag_Size >= 16 then
                     declare
                        Ent_Size : constant Unsigned_32 :=
                          Mem_Read_32 (MB2_Boot_Info_Addr + Tag_Off + 8);
                        Cur_Ent  : Unsigned_64 := 16;
                     begin
                        if Ent_Size >= 24 then
                           while Cur_Ent + Unsigned_64 (Ent_Size) <= Unsigned_64 (Tag_Size) loop
                              declare
                                 Base_Addr : constant Unsigned_64 :=
                                   Mem_Read_64 (MB2_Boot_Info_Addr + Tag_Off + Cur_Ent);
                                 pragma Unreferenced (Base_Addr);
                                 Len_Bytes : constant Unsigned_64 :=
                                   Mem_Read_64 (MB2_Boot_Info_Addr + Tag_Off + Cur_Ent + 8);
                                 Mem_Type  : constant Unsigned_32 :=
                                   Mem_Read_32 (MB2_Boot_Info_Addr + Tag_Off + Cur_Ent + 16);
                              begin
                                 if Mem_Type = 1 then
                                    Info.Usable_RAM_Bytes := Info.Usable_RAM_Bytes + Len_Bytes;
                                 else
                                    Info.Reserved_RAM_Bytes := Info.Reserved_RAM_Bytes + Len_Bytes;
                                 end if;
                              end;
                              Cur_Ent := Cur_Ent + Unsigned_64 (Ent_Size);
                           end loop;
                        end if;
                     end;

                  --  Tag 14 (ACPI 1.0 RSDP) or Tag 15 (ACPI 2.0+ XSDT RSDP on UEFI)
                  elsif (Tag_Type = 14 or else Tag_Type = 15) and then Tag_Size >= 28 then
                     if not RSDP_Found and then Match_RSDP (MB2_Boot_Info_Addr + Tag_Off + 8) then
                        Parse_ACPI_From_RSDP (MB2_Boot_Info_Addr + Tag_Off + 8, Info);
                        RSDP_Found := True;
                     end if;
                  end if;

                  --  Multiboot2 tags are 8-byte aligned
                  Tag_Off := Tag_Off + ((Unsigned_64 (Tag_Size) + 7) and not 7);
               end;
            end loop;
         end;
      end if;

      --  3. Fallback BIOS memory scan (0x000E_0000 .. 0x000F_FFF0) for ACPI RSDP
      if not RSDP_Found then
         declare
            Probe : Unsigned_64 := 16#000E_0000#;
         begin
            while Probe <= 16#000F_FFF0# loop
               if Match_RSDP (Probe) then
                  Parse_ACPI_From_RSDP (Probe, Info);
                  exit;
               end if;
               Probe := Probe + 16;
            end loop;
         end;
      end if;

      --  4. Enable BSP Local APIC and record Core 0 live hardware LAPIC ID
      if Info.Has_APIC then
         Enable_Local_APIC;
         Core_HW_LAPIC_ID (0) := Read_Current_HW_LAPIC_ID;
      end if;
      Core_Online_Flag (0) := 1;
      Core_Last_TSC (0)    := Read_TSC;
   end Discover_Hardware;

   ---------------------------------------------------------------------------
   --  Boot Application Processors via Local APIC INIT-SIPI-SIPI (Section 6)--
   ---------------------------------------------------------------------------
   procedure Boot_Application_Processors (Info : in out Hardware_Info) is
      AP_Tramp_Dest  : constant Unsigned_64 := 16#0000_8000#;
      AP_Mbox_CR3    : constant Unsigned_64 := 16#0000_7F00#;
      AP_Mbox_RSP    : constant Unsigned_64 := 16#0000_7F08#;
      AP_Mbox_CoreID : constant Unsigned_64 := 16#0000_7F10#;
      AP_Mbox_Ready  : constant Unsigned_64 := 16#0000_7F18#;
      AP_Mbox_Entry  : constant Unsigned_64 := 16#0000_7F20#;

      Tramp_Start : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (AP_Trampoline_Start'Address));
      Tramp_End   : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (AP_Trampoline_End'Address));
      Tramp_Size  : constant Unsigned_64 := Tramp_End - Tramp_Start;
      Stacks_Addr : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (AP_Stacks_Base'Address));
      Entry_Addr  : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (AP_Main_Entry'Address));
      BSP_LAPIC   : constant Unsigned_8 := Core_HW_LAPIC_ID (0);
      Next_Logical : Natural := 1;
   begin
      Info.Online_CPUs := 1;
      if not Info.Has_APIC or else Discovered_Count <= 1 then
         return;
      end if;

      --  1. Copy 16-bit -> 64-bit AP trampoline to physical 0x8000
      for Off in 0 .. Tramp_Size - 1 loop
         Mem_Write_8 (AP_Tramp_Dest + Off, Mem_Read_8 (Tramp_Start + Off));
      end loop;

      Mem_Write_64 (AP_Mbox_CR3,   Boot_PML4_Phys_Addr);
      Mem_Write_64 (AP_Mbox_Entry, Entry_Addr);
      Memory_Fence;

      --  2. Wake each discovered non-BSP Local APIC sequentially
      for Idx in 0 .. Discovered_Count - 1 loop
         declare
            Target_LAPIC : constant Unsigned_8 := Discovered_LAPICs (Core_ID (Idx));
         begin
            if Target_LAPIC /= BSP_LAPIC and then Next_Logical < Max_Cores then
               declare
                  Stack_Top : constant Unsigned_64 :=
                    Stacks_Addr + Unsigned_64 ((Next_Logical + 1) * 32_768);
               begin
                  Mem_Write_64 (AP_Mbox_RSP,    Stack_Top);
                  Mem_Write_64 (AP_Mbox_CoreID, Unsigned_64 (Next_Logical));
                  Mem_Write_64 (AP_Mbox_Ready,  0);
                  Memory_Fence;

                  --  Clear APIC Error Status Register
                  MMIO_Write_32 (Active_LAPIC_Base + LAPIC_Reg_ESR, 0);

                  --  Send INIT IPI (Level Assert, Delivery Mode = INIT 0x500)
                  MMIO_Write_32
                    (Active_LAPIC_Base + LAPIC_Reg_ICR_Hi,
                     Shift_Left (Unsigned_32 (Target_LAPIC), 24));
                  MMIO_Write_32
                    (Active_LAPIC_Base + LAPIC_Reg_ICR_Low, 16#0000_C500#);
                  Delay_Approx_Us (200);

                  --  Deassert INIT IPI
                  MMIO_Write_32
                    (Active_LAPIC_Base + LAPIC_Reg_ICR_Hi,
                     Shift_Left (Unsigned_32 (Target_LAPIC), 24));
                  MMIO_Write_32
                    (Active_LAPIC_Base + LAPIC_Reg_ICR_Low, 16#0000_8500#);
                  Delay_Approx_Us (10_000); --  10ms architectural INIT delay

                  --  Send Startup IPI #1 (Vector 0x08 -> physical 0x8000)
                  MMIO_Write_32
                    (Active_LAPIC_Base + LAPIC_Reg_ICR_Hi,
                     Shift_Left (Unsigned_32 (Target_LAPIC), 24));
                  MMIO_Write_32
                    (Active_LAPIC_Base + LAPIC_Reg_ICR_Low, 16#0000_4608#);
                  Delay_Approx_Us (300);

                  --  Send Startup IPI #2 if AP has not yet reached 64-bit mailbox
                  if Mem_Read_64 (AP_Mbox_Ready) = 0 then
                     MMIO_Write_32
                       (Active_LAPIC_Base + LAPIC_Reg_ICR_Hi,
                        Shift_Left (Unsigned_32 (Target_LAPIC), 24));
                     MMIO_Write_32
                       (Active_LAPIC_Base + LAPIC_Reg_ICR_Low, 16#0000_4608#);
                  end if;

                  --  Wait up to ~50ms for AP to reach 64-bit Long Mode & set Core_Online_Flag
                  for Spin in 1 .. 50_000 loop
                     pragma Unreferenced (Spin);
                     exit when Mem_Read_64 (AP_Mbox_Ready) = 1
                       and then Core_Online_Flag (Core_ID (Next_Logical)) = 1;
                     Delay_Approx_Us (1);
                  end loop;

                  if Core_Online_Flag (Core_ID (Next_Logical)) = 1 then
                     Info.Online_CPUs := Info.Online_CPUs + 1;
                     Next_Logical     := Next_Logical + 1;
                  end if;
               end;
            end if;
         end;
      end loop;
   end Boot_Application_Processors;

   procedure Verify_Simultaneous_Multicore
     (Online_Cores : Natural;
      Verified_OK  : out Boolean)
   is
      Before_Ticks : Core_Counter_Array := (others => 0);
      Before_Tasks : Core_Counter_Array := (others => 0);
   begin
      if Online_Cores <= 1 then
         Verified_OK := False;
         return;
      end if;

      for C in 1 .. Core_ID (Online_Cores - 1) loop
         Before_Ticks (C) := Core_Loop_Ticks (C);
         Before_Tasks (C) := Core_Tasks_Exec (C);
      end loop;

      --  Open simultaneous execution gate across ALL cores at once!
      Parallel_Gate := 1;
      Memory_Fence;

      --  BSP simultaneously executes work while APs execute in parallel
      for Spin in 1 .. 5_000 loop
         pragma Unreferenced (Spin);
         Core_Loop_Ticks (0) := Core_Loop_Ticks (0) + 1;
         CPU_Pause;
      end loop;

      Parallel_Gate := 0;
      Memory_Fence;

      Verified_OK := True;
      for C in 1 .. Core_ID (Online_Cores - 1) loop
         if Core_Loop_Ticks (C) <= Before_Ticks (C)
           or else Core_Tasks_Exec (C) <= Before_Tasks (C)
         then
            Verified_OK := False;
         end if;
      end loop;
   end Verify_Simultaneous_Multicore;

end NakedKV_Platform;
