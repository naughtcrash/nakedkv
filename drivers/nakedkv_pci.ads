------------------------------------------------------------------------------
--  NakedKV_PCI — Bare-Metal PCI/PCIe Bus Enumerator & NIC Discovery        --
--  Implements Sections 3, 5, 14:                                           --
--    * VirtIO-Net (0x1AF4:0x1000, Legacy/Transitional I/O BAR0)            --
--    * Physical Intel Gigabit Ethernet e1000 (82540EM 0x8086:0x100E,       --
--      82545EM 0x8086:0x100F, 82574L e1000e 0x8086:0x10D3, MMIO BAR0)      --
------------------------------------------------------------------------------
with Interfaces; use Interfaces;

package NakedKV_PCI is
   pragma Preelaborate;

   type NIC_Driver_Kind is
     (NIC_None,
      NIC_VirtIO_Net,
      NIC_Intel_E1000);

   type PCI_NIC_Info is record
      Found     : Boolean         := False;
      Kind      : NIC_Driver_Kind := NIC_None;
      Vendor_ID : Unsigned_16     := 0;
      Device_ID : Unsigned_16     := 0;
      Bus       : Unsigned_8      := 0;
      Slot      : Unsigned_8      := 0;
      Func      : Unsigned_8      := 0;
      IO_Base   : Unsigned_16     := 0;
      MMIO_Base : Unsigned_64     := 0;
      IRQ_Line  : Unsigned_8      := 0;
   end record;

   procedure Enumerate_And_Enable_NIC
     (NIC         : out PCI_NIC_Info;
      Total_Devs  : out Natural;
      Net_Devices : out Natural);

end NakedKV_PCI;
