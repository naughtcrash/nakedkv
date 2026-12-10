------------------------------------------------------------------------------
--  NakedKV_NIC — Unified Bare-Metal Ethernet Driver Abstraction            --
--  Dispatches cleanly across VirtIO-Net (0x1AF4) & Intel e1000 (0x8086).   --
------------------------------------------------------------------------------
with NakedKV_Types;      use NakedKV_Types;
with NakedKV_PCI;        use NakedKV_PCI;
with NakedKV_VirtIO_Net; use NakedKV_VirtIO_Net;

package NakedKV_NIC is

   procedure Init_Active_NIC
     (PCI_Dev : PCI_NIC_Info;
      MAC_Out : out MAC_Address;
      Success : out Boolean);

   procedure NIC_Poll_Receive_Frame
     (Frame_Out : out Byte_Array;
      Frame_Len : out Natural;
      Received  : out Boolean);

   procedure NIC_Transmit_Frame
     (Frame_In  : Byte_Array;
      Frame_Len : Positive;
      Sent_OK   : out Boolean);

end NakedKV_NIC;
