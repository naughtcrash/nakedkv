------------------------------------------------------------------------------
--  NakedKV_VirtIO_Net — Bare-Metal VirtIO-Net PCI DMA Driver (0x1AF4:1000) --
--  Implements Section 14 (M4 Native Networking, Split DMA Virtqueues)      --
------------------------------------------------------------------------------
with Interfaces;    use Interfaces;
with NakedKV_Types; use NakedKV_Types;

package NakedKV_VirtIO_Net is

   subtype MAC_Address is Byte_Array (1 .. 6);

   Max_Eth_Frame_Size : constant := 1518;

   procedure Init_VirtIO_Net
     (IO_Base : Unsigned_16;
      MAC_Out : out MAC_Address;
      Success : out Boolean);

   procedure Poll_Receive_Frame
     (Frame_Out : out Byte_Array;
      Frame_Len : out Natural;
      Received  : out Boolean);

   procedure Transmit_Frame
     (Frame_In  : Byte_Array;
      Frame_Len : Positive;
      Sent_OK   : out Boolean);

end NakedKV_VirtIO_Net;
