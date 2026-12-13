------------------------------------------------------------------------------
--  NakedKV_NIC — Unified Bare-Metal Ethernet Driver Abstraction            --
--  Backed by NakedCore.Drivers.Virtio.Net (VirtIO-PCI x86-64 & VirtIO-MMIO --
--  ARM64, Split_Ring SPARK-verified) + Physical Intel e1000 MMIO DMA!      --
------------------------------------------------------------------------------
with Interfaces;     use Interfaces;
with NakedKV_Types;  use NakedKV_Types;
with NakedKV_HW_Ext; use NakedKV_HW_Ext;

package NakedKV_NIC is

   type Active_NIC_Driver is (NIC_None, NIC_NakedCore_VirtIO, NIC_Intel_E1000);

   procedure Discover_And_Init_NIC
     (Driver_Out : out Active_NIC_Driver;
      MMIO_Out   : out Unsigned_64;
      IO_Out     : out Unsigned_16;
      MAC_Out    : out MAC_Address;
      Success    : out Boolean);

   procedure NIC_Poll_Receive_Frame
     (Frame_Out : out Byte_Array;
      Frame_Len : out Natural;
      Received  : out Boolean);

   procedure NIC_Transmit_Frame
     (Frame_In  : Byte_Array;
      Frame_Len : Positive;
      Sent_OK   : out Boolean);

end NakedKV_NIC;
