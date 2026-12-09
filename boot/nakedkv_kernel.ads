------------------------------------------------------------------------------
--  NakedKV_Kernel — Bare-Metal x86-64 Appliance Main Entry Point           --
--  Integrates M2 (Boot), M3 (Serial DB), M4 (VirtIO-Net TCP/RESP2),        --
--  M5 (SMP Local APIC Bring-Up), M6 (Sharded Multicore), M7 (Multi-Tenancy)--
------------------------------------------------------------------------------
package NakedKV_Kernel is

   procedure Kernel_Main
     with Export,
          Convention    => C,
          External_Name => "nakedkv_kernel_main",
          No_Return;

end NakedKV_Kernel;
