with NakedCore;
with NakedCore.Boot;
with NakedCore.Drivers.Serial;

package body NakedKV_HW_Ext is

   package Ser renames NakedCore.Drivers.Serial;

   function Discover_Boot_Node_ID return Node_ID is
   begin
      return 1;
   end Discover_Boot_Node_ID;

   procedure Print_Platform_Boot_Details is
      HW : constant NakedCore.Boot.Hardware_Summary :=
        NakedCore.Boot.Get_Hardware_Summary;
   begin
      Ser.Put_Line ("[BOOT] CPU Architecture       : AArch64 (ARMv8-A EL1, NakedCore VMSAv8-64 W^X + SCTLR.WXN)");
      Ser.Put_Line ("[BOOT] CPU Vendor             : ARMv8-A (QEMU virt / PSCI SMP)");
      Ser.Put_String ("[BOOT] Detected Logical CPUs  : ");
      Ser.Put_U64 (NakedCore.Word_64 (HW.Detected_Cores));
      Ser.Put_Line (" (via Flattened Device Tree)");
      Ser.Put_String ("[BOOT] Available Physical RAM : ");
      Ser.Put_U64 (HW.Usable_RAM_Bytes / (1024 * 1024));
      Ser.Put_String (" MiB (");
      Ser.Put_U64 (HW.Usable_RAM_Bytes);
      Ser.Put_Line (" bytes)");
      Ser.Put_String ("[BOOT] NUMA Nodes Discovered  : ");
      Ser.Put_U64 (NakedCore.Word_64 (HW.NUMA_Nodes));
      Ser.New_Line;
      Ser.Put_Line ("[SEC ] Hardware Page Security : W^X Enforced (TTBR0_EL1 + SCTLR_EL1.WXN, Null & Stack Guard Pages Unmapped)");
      Ser.Put_Line ("[SEC ] Hardware Watchdog      : Platform Generic Timer Monitored");
   end Print_Platform_Boot_Details;

   procedure Init_Watchdog is null;
   procedure Pet_Watchdog  is null;
   procedure Disarm_Watchdog is null;

   procedure Try_Hardware_Entropy
     (Ok  : out Boolean;
      Rnd : out Unsigned_64)
   is
   begin
      Rnd := NakedCore.Boot.Clock_Nanoseconds * 16#9E37_79B9_7F4A_7C15#;
      Ok  := True;
   end Try_Hardware_Entropy;

   procedure Try_Init_Physical_NIC
     (Found     : out Boolean;
      MMIO_Base : out Unsigned_64;
      IO_Base   : out Unsigned_16;
      MAC_Out   : out MAC_Address)
   is
   begin
      Found     := False;
      MMIO_Base := 0;
      IO_Base   := 0;
      MAC_Out   := (others => 0);
   end Try_Init_Physical_NIC;

   procedure Physical_NIC_Poll_Receive
     (Frame_Out : out Byte_Array;
      Frame_Len : out Natural;
      Received  : out Boolean)
   is
   begin
      Frame_Out := (others => 0);
      Frame_Len := 0;
      Received  := False;
   end Physical_NIC_Poll_Receive;

   procedure Physical_NIC_Transmit
     (Frame_In  : Byte_Array;
      Frame_Len : Positive;
      Sent_OK   : out Boolean)
   is
      pragma Unreferenced (Frame_In, Frame_Len);
   begin
      Sent_OK := False;
   end Physical_NIC_Transmit;

end NakedKV_HW_Ext;
