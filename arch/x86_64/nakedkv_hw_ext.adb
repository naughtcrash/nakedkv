with NakedCore;
with NakedCore.Boot;
with NakedCore.Drivers.Serial;
with NakedCore.Drivers.PCI;
with NakedCore.Arch.X86_64.IO;       use NakedCore.Arch.X86_64.IO;
with NakedCore.Arch.X86_64.Platform;
with NakedKV_E1000;                  use NakedKV_E1000;
with NakedKV_Watchdog;               use NakedKV_Watchdog;

package body NakedKV_HW_Ext is

   package Ser  renames NakedCore.Drivers.Serial;
   package PCI  renames NakedCore.Drivers.PCI;
   package Plat renames NakedCore.Arch.X86_64.Platform;

   NC_Boot_Magic : Unsigned_64
     with Import, Convention => C, External_Name => "nc_boot_magic";
   NC_Boot_Info_Addr : Unsigned_64
     with Import, Convention => C, External_Name => "nc_boot_info_addr";

   MB2_Bootloader_Magic : constant Unsigned_64 := 16#36D7_6289#;
   PVH_Bootloader_Magic : constant Unsigned_64 := 16#336E_C578#;

   function Scan_Node_ID_In_CString
     (Str_Phys : Unsigned_64;
      Max_Len  : Natural) return Node_ID
   is
      Pos : Natural := 0;
   begin
      if Str_Phys = 0 or else Max_Len < 6 then
         return 1;
      end if;
      while Pos + 5 < Max_Len loop
         declare
            C0 : constant Unsigned_8 := Mem_Read_8 (Str_Phys + Unsigned_64 (Pos));
         begin
            exit when C0 = 0;
            if C0 = Character'Pos ('n')
              and then Mem_Read_8 (Str_Phys + Unsigned_64 (Pos + 1)) = Character'Pos ('o')
              and then Mem_Read_8 (Str_Phys + Unsigned_64 (Pos + 2)) = Character'Pos ('d')
              and then Mem_Read_8 (Str_Phys + Unsigned_64 (Pos + 3)) = Character'Pos ('e')
              and then Mem_Read_8 (Str_Phys + Unsigned_64 (Pos + 4)) = Character'Pos ('=')
            then
               declare
                  D : constant Unsigned_8 := Mem_Read_8 (Str_Phys + Unsigned_64 (Pos + 5));
               begin
                  if D in Character'Pos ('1') .. Character'Pos ('8') then
                     declare
                        Val : constant Natural := Natural (D - Character'Pos ('0'));
                     begin
                        if Val in 1 .. Max_Cluster_Nodes then
                           return Node_ID (Val);
                        end if;
                     end;
                  end if;
               end;
            end if;
         end;
         Pos := Pos + 1;
      end loop;
      return 1;
   end Scan_Node_ID_In_CString;

   function Discover_Boot_Node_ID return Node_ID is
      Info_Phys : constant Unsigned_64 := NC_Boot_Info_Addr;
   begin
      if Info_Phys = 0 then
         return 1;
      end if;

      if (NC_Boot_Magic and 16#FFFF_FFFF#) = MB2_Bootloader_Magic then
         declare
            Total_Size : constant Unsigned_32 := Mem_Read_32 (Info_Phys);
            Off        : Unsigned_64          := 8;
         begin
            if Total_Size >= 16 and then Total_Size <= 1_048_576 then
               while Off + 8 <= Unsigned_64 (Total_Size) loop
                  declare
                     Tag_Type : constant Unsigned_32 := Mem_Read_32 (Info_Phys + Off);
                     Tag_Size : constant Unsigned_32 := Mem_Read_32 (Info_Phys + Off + 4);
                  begin
                     exit when Tag_Type = 0 or else Tag_Size < 8;
                     if Tag_Type = 1 and then Tag_Size >= 14 then
                        return Scan_Node_ID_In_CString
                          (Info_Phys + Off + 8, Natural (Tag_Size - 8));
                     end if;
                     Off := Off + ((Unsigned_64 (Tag_Size) + 7) and not 7);
                  end;
               end loop;
            end if;
         end;
      elsif (NC_Boot_Magic and 16#FFFF_FFFF#) = PVH_Bootloader_Magic then
         declare
            Cmd_Phys : constant Unsigned_64 := Mem_Read_64 (Info_Phys + 24);
         begin
            return Scan_Node_ID_In_CString (Cmd_Phys, 256);
         end;
      end if;

      return 1;
   end Discover_Boot_Node_ID;

   procedure Print_Platform_Boot_Details is
      Caps : constant Plat.Platform_Capabilities := Plat.Get_Capabilities;
   begin
      Ser.Put_Line ("[BOOT] CPU Architecture       : x86-64 (64-bit Long Mode, NakedCore W^X Paging)");
      Ser.Put_Line ("[BOOT] CPU Vendor             : " & Caps.CPU_Vendor);
      Ser.Put_String ("[BOOT] Detected Logical CPUs  : ");
      Ser.Put_U64 (NakedCore.Word_64 (Caps.Detected_Cores));
      Ser.Put_Line (" (via ACPI MADT)");
      Ser.Put_String ("[BOOT] Available Physical RAM : ");
      Ser.Put_U64 (Caps.Usable_RAM_Bytes / (1024 * 1024));
      Ser.Put_String (" MiB (");
      Ser.Put_U64 (Caps.Usable_RAM_Bytes);
      Ser.Put_Line (" bytes)");
      Ser.Put_String ("[BOOT] NUMA Nodes Discovered  : ");
      Ser.Put_U64 (NakedCore.Word_64 (Caps.NUMA_Nodes));
      Ser.New_Line;
      Ser.Put_String ("[BOOT] Local APIC Base        : ");
      Ser.Put_Hex_64 (Caps.LAPIC_Phys_Base);
      Ser.New_Line;
      if Caps.Has_NX then
         Ser.Put_Line ("[SEC ] Hardware Page Security : W^X Enforced (.text RO+X, .rodata RO+NX, .bss RW+NX, Null & Stack Guard Pages Unmapped)");
      else
         Ser.Put_Line ("[SEC ] Hardware Page Security : CR0.WP + Stack Guard Pages Active");
      end if;
      if Caps.Has_IOMMU then
         Ser.Put_String ("[SEC ] IOMMU (Intel VT-d)     : ACPI DMAR DRHD Discovered @ ");
         Ser.Put_Hex_64 (Caps.IOMMU_Phys_Base);
         Ser.New_Line;
      end if;
      Ser.Put_Line ("[SEC ] Hardware Watchdog      : IB700 Armed (Port 0x443)");
   end Print_Platform_Boot_Details;

   procedure Init_Watchdog is
   begin
      Init_Hardware_Watchdog;
   end Init_Watchdog;

   procedure Pet_Watchdog is
   begin
      Pet_Hardware_Watchdog;
   end Pet_Watchdog;

   procedure Disarm_Watchdog is
   begin
      Disarm_Hardware_Watchdog;
   end Disarm_Watchdog;

   procedure Try_Hardware_Entropy
     (Ok  : out Boolean;
      Rnd : out Unsigned_64)
   is
      HW : constant NakedCore.Boot.Hardware_Summary :=
        NakedCore.Boot.Get_Hardware_Summary;
   begin
      if HW.Has_RdRand then
         Try_RdRand (Rnd, Ok);
      else
         Ok  := False;
         Rnd := Read_TSC;
      end if;
   end Try_Hardware_Entropy;

   procedure Try_Init_Physical_NIC
     (Found     : out Boolean;
      MMIO_Base : out Unsigned_64;
      IO_Base   : out Unsigned_16;
      MAC_Out   : out MAC_Address)
   is
      Devs    : PCI.PCI_Device_List;
      Count   : PCI.PCI_Device_Count;
      Net_Cnt : Natural := 0;
   begin
      Found     := False;
      MMIO_Base := 0;
      IO_Base   := 0;
      MAC_Out   := (others => 0);

      PCI.Enumerate_Bus (Devs, Count);
      for I in 1 .. Count loop
         if Devs (I).Present and then Devs (I).Class_Code = 16#02# then
            Net_Cnt := Net_Cnt + 1;
            if Devs (I).IO_BAR /= 0 and then IO_Base = 0 then
               IO_Base := Devs (I).IO_BAR;
            end if;
         end if;
      end loop;

      Ser.Put_String ("[PCI ] Total PCI Devices      : ");
      Ser.Put_U64 (NakedCore.Word_64 (Count));
      Ser.Put_String (", Network Controllers: ");
      Ser.Put_U64 (NakedCore.Word_64 (Net_Cnt));
      Ser.New_Line;

      for I in 1 .. Count loop
         if Devs (I).Present
           and then Devs (I).Vendor_ID = 16#8086#
           and then (Devs (I).Device_ID = 16#100E#
                     or else Devs (I).Device_ID = 16#100F#
                     or else Devs (I).Device_ID = 16#1004#
                     or else Devs (I).Device_ID = 16#10D3#)
           and then Devs (I).MMIO_BAR /= 0
         then
            PCI.Enable_Bus_Master_And_Space (Devs (I));
            Init_Intel_E1000 (Devs (I).MMIO_BAR, MAC_Out, Found);
            if Found then
               MMIO_Base := Devs (I).MMIO_BAR;
               return;
            end if;
         end if;
      end loop;
   end Try_Init_Physical_NIC;

   procedure Physical_NIC_Poll_Receive
     (Frame_Out : out Byte_Array;
      Frame_Len : out Natural;
      Received  : out Boolean)
   is
   begin
      E1000_Poll_Receive_Frame (Frame_Out, Frame_Len, Received);
   end Physical_NIC_Poll_Receive;

   procedure Physical_NIC_Transmit
     (Frame_In  : Byte_Array;
      Frame_Len : Positive;
      Sent_OK   : out Boolean)
   is
   begin
      E1000_Transmit_Frame (Frame_In, Frame_Len, Sent_OK);
   end Physical_NIC_Transmit;

end NakedKV_HW_Ext;
