------------------------------------------------------------------------------
--  NakedKV_HW_Ext — Architecture-Specific Appliance Extensions on NakedCore --
--  Implemented per-architecture in arch/x86_64 and arch/aarch64:            --
--    * Boot command-line cluster node discovery (Multiboot2 / PVH / FDT)    --
--    * Optional physical Intel e1000 PCIe MMIO NIC (x86-64)                 --
--    * Hardware Watchdog (IB700 on x86-64) & Hardware RNG (RDRAND / Timer)  --
------------------------------------------------------------------------------
with Interfaces;        use Interfaces;
with NakedKV_Types;     use NakedKV_Types;
with NakedKV_Placement; use NakedKV_Placement;

package NakedKV_HW_Ext is

   Max_Eth_Frame_Size : constant := 1_514;
   subtype MAC_Address is Byte_Array (1 .. 6);

   function Discover_Boot_Node_ID return Node_ID;

   procedure Print_Platform_Boot_Details;

   procedure Init_Watchdog;
   procedure Pet_Watchdog;
   procedure Disarm_Watchdog;

   procedure Try_Hardware_Entropy
     (Ok  : out Boolean;
      Rnd : out Unsigned_64);

   procedure Try_Init_Physical_NIC
     (Found     : out Boolean;
      MMIO_Base : out Unsigned_64;
      IO_Base   : out Unsigned_16;
      MAC_Out   : out MAC_Address);

   procedure Physical_NIC_Poll_Receive
     (Frame_Out : out Byte_Array;
      Frame_Len : out Natural;
      Received  : out Boolean);

   procedure Physical_NIC_Transmit
     (Frame_In  : Byte_Array;
      Frame_Len : Positive;
      Sent_OK   : out Boolean);

end NakedKV_HW_Ext;
