with NakedKV_X86_IO; use NakedKV_X86_IO;

package body NakedKV_Watchdog is

   --  IB700 Hardware Watchdog I/O Ports (supported natively by QEMU `-device ib700`)
   IB700_Clear_Port : constant Unsigned_16 := 16#0441#;
   IB700_Set_Port   : constant Unsigned_16 := 16#0443#;

   --  Time code 0x00 = 30 seconds on IB700
   Timeout_30s_Code : constant Unsigned_8 := 16#00#;

   procedure Init_Hardware_Watchdog is
   begin
      Out_8 (IB700_Set_Port, Timeout_30s_Code);
   end Init_Hardware_Watchdog;

   procedure Pet_Hardware_Watchdog is
   begin
      Out_8 (IB700_Set_Port, Timeout_30s_Code);
   end Pet_Hardware_Watchdog;

   procedure Disarm_Hardware_Watchdog is
   begin
      Out_8 (IB700_Clear_Port, 16#00#);
   end Disarm_Hardware_Watchdog;

end NakedKV_Watchdog;
