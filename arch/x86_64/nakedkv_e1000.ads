------------------------------------------------------------------------------
--  NakedKV_E1000 — Bare-Metal Intel 8254x Gigabit Ethernet MMIO DMA Driver --
--  Built on NakedCore.Arch.X86_64.IO & NakedCore.Arch.X86_64.Platform:     --
--    * Supports Intel 82540EM (0x100E), 82545EM (0x100F), 82574L (0x10D3)  --
--    * Dynamic Uncached MMIO page mapping via Ensure_Physical_Mapped       --
--    * 32-entry 16B-aligned RX & TX DMA Descriptor Rings + Zeroization     --
------------------------------------------------------------------------------
with Interfaces;     use Interfaces;
with NakedKV_Types;  use NakedKV_Types;
with NakedKV_HW_Ext; use NakedKV_HW_Ext;

package NakedKV_E1000 is

   procedure Init_Intel_E1000
     (MMIO_Base : Unsigned_64;
      MAC_Out   : out MAC_Address;
      Success   : out Boolean);

   procedure E1000_Poll_Receive_Frame
     (Frame_Out : out Byte_Array;
      Frame_Len : out Natural;
      Received  : out Boolean);

   procedure E1000_Transmit_Frame
     (Frame_In  : Byte_Array;
      Frame_Len : Positive;
      Sent_OK   : out Boolean);

end NakedKV_E1000;
