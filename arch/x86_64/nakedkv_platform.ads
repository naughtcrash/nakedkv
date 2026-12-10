------------------------------------------------------------------------------
--  NakedKV_Platform — Bare-Metal x86-64 Boot Discovery, IDT, ACPI & SMP    --
--  Implements Sections 5 & 6 (M2, M5, M6 Native Multicore Execution)       --
------------------------------------------------------------------------------
with System;
with Interfaces;    use Interfaces;
with NakedKV_Types; use NakedKV_Types;

package NakedKV_Platform is

   type Hardware_Info is record
      MB2_Valid          : Boolean     := False;
      Usable_RAM_Bytes   : Unsigned_64 := 0;
      Reserved_RAM_Bytes : Unsigned_64 := 0;
      Detected_CPUs      : Natural     := 1;
      Online_CPUs        : Natural     := 1;
      NUMA_Nodes         : Natural     := 1;
      Has_SSE2           : Boolean     := False;
      Has_APIC           : Boolean     := False;
      Has_TSC            : Boolean     := False;
      Has_RdRand         : Boolean     := False;
      Has_NX_WX          : Boolean     := False;
      Has_IOMMU          : Boolean     := False;
      IOMMU_Phys_Base    : Unsigned_64 := 0;
      Boot_Node_ID       : Positive    := 1;
      Entropy_Seed       : Unsigned_64 := 0;
      LAPIC_Phys_Base    : Unsigned_64 := 16#FEE0_0000#;
      CPU_Vendor         : String (1 .. 12) := "UNKNOWN_CPU ";
   end record;

   type Core_LAPIC_Array is array (Core_ID) of Unsigned_8;
   type Core_Counter_Array is array (Core_ID) of Unsigned_64;

   --  Live Per-Core Hardware Telemetry (written concurrently by each physical/QEMU core!)
   Core_HW_LAPIC_ID : Core_LAPIC_Array   := (others => 0) with Volatile;
   Core_NUMA_Node   : array (Core_ID) of Natural := (others => 0) with Volatile;
   Core_Online_Flag : array (Core_ID) of Unsigned_8 := (others => 0) with Volatile;
   Core_Loop_Ticks  : Core_Counter_Array := (others => 0) with Volatile;
   Core_Tasks_Exec  : Core_Counter_Array := (others => 0) with Volatile;
   Core_Last_TSC    : Core_Counter_Array := (others => 0) with Volatile;

   --  Cache-line separated BSP <-> AP Remote Execution Callback Slot
   type AP_Job_Handler is access procedure (Core : Core_ID; Job_Arg : Unsigned_64);

   procedure Register_AP_Job_Handler (Handler : AP_Job_Handler);

   --  Dispatch a shard job synchronously or asynchronously to an online AP core
   procedure Dispatch_And_Await_AP
     (Target_Core : Core_ID;
      Job_Arg     : Unsigned_64;
      Executed_On : out Unsigned_8);

   procedure Init_IDT;

   procedure Discover_Hardware (Info : out Hardware_Info);

   procedure Boot_Application_Processors (Info : in out Hardware_Info);

   --  Verify simultaneous multicore execution: challenges all online APs in parallel
   --  and verifies each core concurrently advances its own hardware TSC & counter!
   procedure Verify_Simultaneous_Multicore
     (Online_Cores : Natural;
      Verified_OK  : out Boolean);

   procedure AP_Main_Entry (Raw_Core : Unsigned_64)
     with Export,
          Convention    => C,
          External_Name => "nakedkv_ap_main";

   procedure Exception_Report
     (Vector : Unsigned_64;
      RIP    : Unsigned_64)
     with Export,
          Convention    => C,
          External_Name => "nakedkv_x86_exception_report";

end NakedKV_Platform;
