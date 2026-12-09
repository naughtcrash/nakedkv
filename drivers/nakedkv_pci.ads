------------------------------------------------------------------------------
--  NakedKV_PCI — Bare-Metal PCI Bus Enumerator & Device Discovery          --
--  Implements Section 5 & 14 (PCI Mechanism #1 0xCF8/0xCFC)                --
------------------------------------------------------------------------------
with Interfaces; use Interfaces;

package NakedKV_PCI is
   pragma Preelaborate;

   type VirtIO_NIC_Info is record
      Found     : Boolean     := False;
      Bus       : Unsigned_8  := 0;
      Slot      : Unsigned_8  := 0;
      Func      : Unsigned_8  := 0;
      IO_Base   : Unsigned_16 := 0;
      IRQ_Line  : Unsigned_8  := 0;
   end record;

   procedure Enumerate_And_Enable_VirtIO_Net
     (NIC         : out VirtIO_NIC_Info;
      Total_Devs  : out Natural;
      Net_Devices : out Natural);

end NakedKV_PCI;
