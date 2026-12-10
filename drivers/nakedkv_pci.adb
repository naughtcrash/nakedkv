with NakedKV_X86_IO; use NakedKV_X86_IO;
with NakedKV_Serial; use NakedKV_Serial;

package body NakedKV_PCI is

   PCI_Config_Address : constant Unsigned_16 := 16#0CF8#;
   PCI_Config_Data    : constant Unsigned_16 := 16#0CFC#;

   function Make_PCI_Addr
     (Bus, Slot, Func, Offset : Unsigned_8) return Unsigned_32
   is
   begin
      return 16#8000_0000#
        or Shift_Left (Unsigned_32 (Bus), 16)
        or Shift_Left (Unsigned_32 (Slot and 16#1F#), 11)
        or Shift_Left (Unsigned_32 (Func and 16#07#), 8)
        or Unsigned_32 (Offset and 16#FC#);
   end Make_PCI_Addr;

   function PCI_Read_32
     (Bus, Slot, Func, Offset : Unsigned_8) return Unsigned_32
   is
   begin
      Out_32 (PCI_Config_Address, Make_PCI_Addr (Bus, Slot, Func, Offset));
      return In_32 (PCI_Config_Data);
   end PCI_Read_32;

   procedure PCI_Write_32
     (Bus, Slot, Func, Offset : Unsigned_8;
      Val                     : Unsigned_32)
   is
   begin
      Out_32 (PCI_Config_Address, Make_PCI_Addr (Bus, Slot, Func, Offset));
      Out_32 (PCI_Config_Data, Val);
   end PCI_Write_32;

   procedure Enumerate_And_Enable_NIC
     (NIC         : out PCI_NIC_Info;
      Total_Devs  : out Natural;
      Net_Devices : out Natural)
   is
   begin
      NIC         := (others => <>);
      Total_Devs  := 0;
      Net_Devices := 0;

      for Bus in Unsigned_8 range 0 .. 7 loop
         for Slot in Unsigned_8 range 0 .. 31 loop
            declare
               ID_Reg    : constant Unsigned_32 := PCI_Read_32 (Bus, Slot, 0, 16#00#);
               Vendor_ID : constant Unsigned_16 := Unsigned_16 (ID_Reg and 16#FFFF#);
               Device_ID : constant Unsigned_16 := Unsigned_16 (Shift_Right (ID_Reg, 16));
            begin
               if Vendor_ID /= 16#FFFF# then
                  Total_Devs := Total_Devs + 1;
                  declare
                     Class_Reg  : constant Unsigned_32 := PCI_Read_32 (Bus, Slot, 0, 16#08#);
                     Base_Class : constant Unsigned_8  :=
                       Unsigned_8 (Shift_Right (Class_Reg, 24) and 16#FF#);
                     Subsys_Reg : constant Unsigned_32 := PCI_Read_32 (Bus, Slot, 0, 16#2C#);
                     Subsys_Dev : constant Unsigned_16 :=
                       Unsigned_16 (Shift_Right (Subsys_Reg, 16));
                  begin
                     if Base_Class = 16#02# then
                        Net_Devices := Net_Devices + 1;
                        Put_String ("  [PCI-NET] Bus ");
                        Put_U64 (Unsigned_64 (Bus));
                        Put_String (" Slot ");
                        Put_U64 (Unsigned_64 (Slot));
                        Put_String (" Vendor=");
                        Put_Hex_32 (Unsigned_32 (Vendor_ID));
                        Put_String (" Device=");
                        Put_Hex_32 (Unsigned_32 (Device_ID));
                        Put_Line ("");
                     end if;

                     --  1. Physical Intel Gigabit Ethernet (82540EM / 82545EM / 82574L)
                     if not NIC.Found
                       and then Vendor_ID = 16#8086#
                       and then (Device_ID = 16#100E#
                                 or else Device_ID = 16#100F#
                                 or else Device_ID = 16#1004#
                                 or else Device_ID = 16#10D3#)
                     then
                        declare
                           BAR0    : constant Unsigned_32 := PCI_Read_32 (Bus, Slot, 0, 16#10#);
                           BAR_Hi  : constant Unsigned_32 := PCI_Read_32 (Bus, Slot, 0, 16#14#);
                           Cmd_Sts : constant Unsigned_32 := PCI_Read_32 (Bus, Slot, 0, 16#04#);
                           Int_Reg : constant Unsigned_32 := PCI_Read_32 (Bus, Slot, 0, 16#3C#);
                           Is_64B  : constant Boolean     := ((BAR0 and 16#06#) = 16#04#);
                           MMIO_Ad : Unsigned_64          := Unsigned_64 (BAR0 and 16#FFFF_FFF0#);
                        begin
                           if (BAR0 and 16#01#) = 0 and then MMIO_Ad /= 0 then
                              if Is_64B then
                                 MMIO_Ad := MMIO_Ad or Shift_Left (Unsigned_64 (BAR_Hi), 32);
                              end if;
                              --  Enable PCI Memory Space (Bit 1) + Bus Master DMA (Bit 2)
                              PCI_Write_32 (Bus, Slot, 0, 16#04#, Cmd_Sts or 16#0000_0006#);
                              NIC :=
                                (Found     => True,
                                 Kind      => NIC_Intel_E1000,
                                 Vendor_ID => Vendor_ID,
                                 Device_ID => Device_ID,
                                 Bus       => Bus,
                                 Slot      => Slot,
                                 Func      => 0,
                                 IO_Base   => 0,
                                 MMIO_Base => MMIO_Ad,
                                 IRQ_Line  => Unsigned_8 (Int_Reg and 16#FF#));
                           end if;
                        end;

                     --  2. VirtIO-Net Legacy/Transitional PCI Device (0x1AF4:0x1000)
                     elsif not NIC.Found
                       and then Vendor_ID = 16#1AF4#
                       and then (Device_ID = 16#1000# or else Subsys_Dev = 1)
                     then
                        declare
                           BAR0    : constant Unsigned_32 := PCI_Read_32 (Bus, Slot, 0, 16#10#);
                           Cmd_Sts : constant Unsigned_32 := PCI_Read_32 (Bus, Slot, 0, 16#04#);
                           Int_Reg : constant Unsigned_32 := PCI_Read_32 (Bus, Slot, 0, 16#3C#);
                        begin
                           if (BAR0 and 16#01#) /= 0 then
                              PCI_Write_32 (Bus, Slot, 0, 16#04#, Cmd_Sts or 16#0000_0005#);
                              NIC :=
                                (Found     => True,
                                 Kind      => NIC_VirtIO_Net,
                                 Vendor_ID => Vendor_ID,
                                 Device_ID => Device_ID,
                                 Bus       => Bus,
                                 Slot      => Slot,
                                 Func      => 0,
                                 IO_Base   => Unsigned_16 (BAR0 and 16#FFFC#),
                                 MMIO_Base => 0,
                                 IRQ_Line  => Unsigned_8 (Int_Reg and 16#FF#));
                           end if;
                        end;
                     end if;
                  end;
               end if;
            end;
         end loop;
      end loop;
   end Enumerate_And_Enable_NIC;

end NakedKV_PCI;
