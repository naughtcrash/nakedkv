with Interfaces;         use Interfaces;
with NakedKV_Types;      use NakedKV_Types;
with NakedKV_Tenancy;    use NakedKV_Tenancy;
with NakedKV_Auth;       use NakedKV_Auth;
with NakedKV_Memory;     use NakedKV_Memory;
with NakedKV_Sharding;   use NakedKV_Sharding;
with NakedKV_RESP;       use NakedKV_RESP;
with NakedKV_Workers;    use NakedKV_Workers;
with NakedKV_Mgmt;       use NakedKV_Mgmt;
with NakedKV_X86_IO;     use NakedKV_X86_IO;
with NakedKV_Serial;     use NakedKV_Serial;
with NakedKV_Platform;   use NakedKV_Platform;
with NakedKV_PCI;        use NakedKV_PCI;
with NakedKV_VirtIO_Net; use NakedKV_VirtIO_Net;
with NakedKV_Bare_Net;   use NakedKV_Bare_Net;

package body NakedKV_Kernel is

   --  Statically allocated in bare-metal .bss (Zero heap, zero stack overflow!)
   Global_Inst       : aliased NakedKV_Instance;
   Global_Mgmt       : Mgmt_State;
   Global_Page_Alloc : Physical_Frame_Allocator;
   Serial_Session    : Session_Context := Unauthenticated_Session;
   Serial_Rx_Buf     : Byte_Array (1 .. 512) := (others => 0);
   Serial_Rx_Len     : Natural := 0;

   subtype Bytes_5  is Byte_Array (1 .. 5);
   subtype Bytes_6  is Byte_Array (1 .. 6);
   subtype Bytes_22 is Byte_Array (1 .. 22);

   function To_B5 (S : String) return Bytes_5 is
      Res : Bytes_5 := (others => 0);
   begin
      for I in 0 .. 4 loop
         Res (I + 1) := Byte (Character'Pos (S (S'First + I)));
      end loop;
      return Res;
   end To_B5;

   function To_B6 (S : String) return Bytes_6 is
      Res : Bytes_6 := (others => 0);
   begin
      for I in 0 .. 5 loop
         Res (I + 1) := Byte (Character'Pos (S (S'First + I)));
      end loop;
      return Res;
   end To_B6;

   function To_B22 (S : String) return Bytes_22 is
      Res : Bytes_22 := (others => 0);
   begin
      for I in 0 .. 21 loop
         Res (I + 1) := Byte (Character'Pos (S (S'First + I)));
      end loop;
      return Res;
   end To_B22;

   procedure Print_MAC (M : MAC_Address) is
   begin
      for I in 1 .. 6 loop
         Put_Hex_8 (M (I));
         if I < 6 then
            Put_Char (':');
         end if;
      end loop;
   end Print_MAC;

   procedure Print_Core_Telemetry (Online : Natural) is
   begin
      Put_String ("+CORESTATS cores=");
      Put_U64 (Unsigned_64 (Online));
      for C in 0 .. Core_ID (Online - 1) loop
         Put_String (" c");
         Put_U64 (Unsigned_64 (C));
         Put_String ("(lapic=");
         Put_U64 (Unsigned_64 (Core_HW_LAPIC_ID (C)));
         Put_String (",ops=");
         Put_U64 (Core_Tasks_Exec (C));
         Put_String (",ticks=");
         Put_U64 (Core_Loop_Ticks (C));
         Put_String (")");
      end loop;
      Put_Line ("");
   end Print_Core_Telemetry;

   procedure Poll_Serial_Console (Boot_TSC : Unsigned_64; Online_Cores : Natural) is
      Has_B : Boolean;
      B     : Byte;
   begin
      loop
         Try_Read_Byte (Has_B, B);
         exit when not Has_B;

         if Serial_Rx_Len < Serial_Rx_Buf'Length then
            Serial_Rx_Len := Serial_Rx_Len + 1;
            Serial_Rx_Buf (Serial_Rx_Len) := B;
         else
            Serial_Rx_Buf := (others => 0);
            Serial_Rx_Len := 0;
         end if;

         while Serial_Rx_Len > 0 loop
            declare
               P_Stat   : Parse_Status;
               Consumed : Natural;
               Cmd      : Parsed_Command;
               Resp     : Encoded_Response;
               Now_Ms   : constant Tick_Type :=
                 (Read_TSC - Boot_TSC) / 2_000_000;
            begin
               Parse_Next_Frame (Serial_Rx_Buf (1 .. Serial_Rx_Len), P_Stat, Consumed, Cmd);
               exit when P_Stat = Parse_Incomplete;

               if P_Stat /= Parse_OK then
                  Encode_Error ("ERR serial RESP2 parse error", Resp);
                  Put_Bytes (Resp.Bytes (1 .. Resp.Len));
                  Serial_Rx_Buf := (others => 0);
                  Serial_Rx_Len := 0;
               else
                  if Arg_Equals_Upper (Cmd.Args (1), "CORESTATS") then
                     Print_Core_Telemetry (Online_Cores);
                  elsif Arg_Equals_Upper (Cmd.Args (1), "POWEROFF") then
                     Put_Line ("+OK Shutting down NakedKV bare-metal appliance");
                     QEMU_Debug_Exit (0);
                  else
                     Execute_Command
                       (Global_Inst, Serial_Session, Cmd, Now_Ms, Consumed, Resp);
                     Core_Tasks_Exec (0) := Core_Tasks_Exec (0) + 1;
                     Put_Bytes (Resp.Bytes (1 .. Resp.Len));
                  end if;

                  Zeroize_Command (Cmd);

                  if Consumed < Serial_Rx_Len then
                     declare
                        Rem_Len : constant Natural := Serial_Rx_Len - Consumed;
                     begin
                        for K in 1 .. Rem_Len loop
                           Serial_Rx_Buf (K) := Serial_Rx_Buf (Consumed + K);
                        end loop;
                        for K in Rem_Len + 1 .. Serial_Rx_Len loop
                           Serial_Rx_Buf (K) := 0;
                        end loop;
                        Serial_Rx_Len := Rem_Len;
                     end;
                  else
                     Serial_Rx_Buf := (others => 0);
                     Serial_Rx_Len := 0;
                  end if;
               end if;
            end;
         end loop;
      end loop;
   end Poll_Serial_Console;

   procedure Kernel_Main is
      HW_Info      : Hardware_Info;
      NIC_PCI      : VirtIO_NIC_Info;
      PCI_Total    : Natural;
      PCI_Net_Cnt  : Natural;
      NIC_MAC      : MAC_Address := (others => 0);
      NIC_Ready    : Boolean     := False;
      SMP_Verified : Boolean     := False;
      Prov_Sess    : Session_Context;
      St           : Op_Status;
      Boot_TSC     : Unsigned_64;
      Active_Cores : Active_Core_Count;
   begin
      Init_COM1;
      Boot_TSC := Read_TSC;

      Put_Line ("================================================================");
      Put_Line (" NakedKV -- Formally Verified Bare-Metal In-Memory Database");
      Put_Line (" Tagline : No OS. Just data.");
      Put_Line (" Version : " & NakedKV_Version_String);
      Put_Line (" Runtime : NakedKV Zero-Footprint x86_64-elf RTS v1.0 (Ring 0)");
      Put_Line ("================================================================");

      --  1. Initialize 64-bit Interrupt Descriptor Table (M2)
      Init_IDT;

      --  2. Hardware Discovery: CPUID, Multiboot2 Memory Map, ACPI MADT (M2)
      Discover_Hardware (HW_Info);

      Put_Line ("[BOOT] CPU Architecture       : x86-64 (64-bit Long Mode, 4GiB Paging)");
      Put_Line ("[BOOT] CPU Vendor             : " & HW_Info.CPU_Vendor);
      Put_String ("[BOOT] Detected Logical CPUs  : ");
      Put_U64 (Unsigned_64 (HW_Info.Detected_CPUs));
      Put_Line (" (via ACPI MADT)");
      Put_String ("[BOOT] Available Physical RAM : ");
      Put_U64 (HW_Info.Usable_RAM_Bytes / (1024 * 1024));
      Put_String (" MiB (");
      Put_U64 (HW_Info.Usable_RAM_Bytes);
      Put_Line (" bytes)");
      Put_String ("[BOOT] Reserved Firmware/MMIO : ");
      Put_U64 (HW_Info.Reserved_RAM_Bytes / 1024);
      Put_Line (" KiB");
      Put_String ("[BOOT] NUMA Nodes Discovered  : ");
      Put_U64 (Unsigned_64 (HW_Info.NUMA_Nodes));
      Put_Line ("");
      Put_String ("[BOOT] Local APIC Base        : ");
      Put_Hex_64 (HW_Info.LAPIC_Phys_Base);
      Put_Line ("");

      --  3. Initialize Verified Physical Page Frame Allocator (M2 / Section 13)
      Init_Frame_Allocator (Global_Page_Alloc, HW_Info.Usable_RAM_Bytes);
      Put_String ("[MEM ] Verified Page Frames   : ");
      Put_U64 (Unsigned_64 (Global_Page_Alloc.Free_Pages));
      Put_Line (" x 4KiB zeroized frames ready");

      --  4. Enumerate PCI Bus & Initialize VirtIO-Net DMA Driver (M4)
      Enumerate_And_Enable_VirtIO_Net (NIC_PCI, PCI_Total, PCI_Net_Cnt);
      Put_String ("[PCI ] Total PCI Devices      : ");
      Put_U64 (Unsigned_64 (PCI_Total));
      Put_String (", Network Controllers: ");
      Put_U64 (Unsigned_64 (PCI_Net_Cnt));
      Put_Line ("");

      if NIC_PCI.Found then
         Init_VirtIO_Net (NIC_PCI.IO_Base, NIC_MAC, NIC_Ready);
         if NIC_Ready then
            Init_Network_Stack (NIC_MAC, Default_Appliance_IP);
            Put_String ("[NET ] VirtIO-Net DMA Online  : IO=");
            Put_Hex_32 (Unsigned_32 (NIC_PCI.IO_Base));
            Put_String (" MAC=");
            Print_MAC (NIC_MAC);
            Put_Line (" IPv4=10.0.2.15:6379");
         else
            Put_Line ("[NET ] WARNING: VirtIO-Net virtqueue initialization failed");
         end if;
      else
         Put_Line ("[NET ] No VirtIO-Net PCI device attached (serial-only mode)");
      end if;

      --  5. Wake Application Processors via Local APIC INIT-SIPI-SIPI (M5)
      Boot_Application_Processors (HW_Info);
      Put_String ("[SMP ] Online Active CPUs     : ");
      Put_U64 (Unsigned_64 (HW_Info.Online_CPUs));
      Put_Line (" /Simultaneous Long-Mode Workers:");
      for C in 0 .. Core_ID (HW_Info.Online_CPUs - 1) loop
         Put_String ("  -> Worker Core ");
         Put_U64 (Unsigned_64 (C));
         Put_String (" : HW_LAPIC_ID=");
         Put_U64 (Unsigned_64 (Core_HW_LAPIC_ID (C)));
         Put_String (" Boot_TSC=");
         Put_U64 (Core_Last_TSC (C));
         Put_Line ("");
      end loop;

      if HW_Info.Online_CPUs > 1 then
         Verify_Simultaneous_Multicore (HW_Info.Online_CPUs, SMP_Verified);
         if SMP_Verified then
            Put_Line ("[SMP ] Simultaneous Multicore Execution Verified: PASS");
         else
            Put_Line ("[SMP ] Simultaneous Multicore Execution Verified: PARTIAL");
         end if;
      end if;

      --  6. Initialize Verified SPARK Sharded Multi-Tenant Engine (M3, M6, M7)
      Active_Cores :=
        (if HW_Info.Online_CPUs in 1 .. Max_Cores
         then HW_Info.Online_CPUs
         else 1);

      Init_Instance
        (Inst       => Global_Inst,
         Num_Shards => 8,
         Num_Cores  => Active_Cores);

      Install_Provider_Credential (Global_Inst.Auth, To_B22 ("baremetal-provider-key"));
      Authenticate_Provider_Session
        (Global_Inst.Auth, To_B22 ("baremetal-provider-key"), Prov_Sess, St);

      Provision_Tenant_Atomic
        (Global_Inst, Global_Mgmt, Prov_Sess, 1, 1, 64,
         Mode_A_Shared, Policy_Tenant_Local_Evict,
         To_B5 ("t1_ro"), To_B5 ("t1_rw"), To_B6 ("t1_adm"), St);

      Provision_Tenant_Atomic
        (Global_Inst, Global_Mgmt, Prov_Sess, 2, 2, 64,
         Mode_B_Dedicated_Resources, Policy_No_Eviction,
         To_B5 ("t2_ro"), To_B5 ("t2_rw"), To_B6 ("t2_adm"), St);

      Put_Line ("[DB  ] Verified SPARK Engine  : 8 Logical Shards across " &
                "active CPU workers, Tenants 1 & 2 provisioned");
      Put_Line ("[READY] NakedKV Bare-Metal Appliance Ready (Serial COM1 & TCP :6379)");

      --  7. Main Non-Preemptive Bare-Metal Appliance Polling Loop (No OS!)
      loop
         declare
            Net_Work : Boolean;
            Now_Ms   : constant Tick_Type := (Read_TSC - Boot_TSC) / 2_000_000;
         begin
            if NIC_Ready then
               Poll_And_Process_Packet (Global_Inst, Now_Ms, Net_Work);
            end if;
            Poll_Serial_Console (Boot_TSC, HW_Info.Online_CPUs);
            CPU_Pause;
         end;
      end loop;
   end Kernel_Main;

end NakedKV_Kernel;
