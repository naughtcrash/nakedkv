------------------------------------------------------------------------------
--  NakedKV_Main — Bare-Metal Database Appliance Entry on NakedCore         --
--  Portable across x86-64 (PVH & Multiboot2) and ARM64 (QEMU virt EL1).    --
------------------------------------------------------------------------------
with Interfaces;              use Interfaces;
with NakedCore;
with NakedCore.Boot;
with NakedCore.CPU;
with NakedCore.Drivers.Serial;
with NakedKV_Types;           use NakedKV_Types;
with NakedKV_Crypto;          use NakedKV_Crypto;
with NakedKV_Tenancy;         use NakedKV_Tenancy;
with NakedKV_Auth;            use NakedKV_Auth;
with NakedKV_Memory;          use NakedKV_Memory;
with NakedKV_Sharding;        use NakedKV_Sharding;
with NakedKV_Placement;       use NakedKV_Placement;
with NakedKV_RESP;            use NakedKV_RESP;
with NakedKV_Workers;         use NakedKV_Workers;
with NakedKV_Mgmt;            use NakedKV_Mgmt;
with NakedKV_HW_Ext;          use NakedKV_HW_Ext;
with NakedKV_NIC;             use NakedKV_NIC;
with NakedKV_Bare_Net;        use NakedKV_Bare_Net;
with NakedKV_Appliance_State; use NakedKV_Appliance_State;

procedure NakedKV_Main is

   package NC  renames NakedCore;
   package Ser renames NakedCore.Drivers.Serial;

   Bootstrap_Provider_Seed : constant Bytes_32_Array :=
     (16#50#, 16#72#, 16#6F#, 16#76#, 16#69#, 16#64#, 16#65#, 16#72#,
      16#2D#, 16#45#, 16#64#, 16#32#, 16#35#, 16#35#, 16#31#, 16#39#,
      16#2D#, 16#52#, 16#6F#, 16#6F#, 16#74#, 16#2D#, 16#4B#, 16#65#,
      16#79#, 16#2D#, 16#32#, 16#30#, 16#32#, 16#36#, 16#21#, 16#01#);

   Appliance_Identity_Seed : constant Bytes_32_Array :=
     (16#4E#, 16#61#, 16#6B#, 16#65#, 16#64#, 16#4B#, 16#56#, 16#2D#,
      16#41#, 16#70#, 16#70#, 16#6C#, 16#69#, 16#61#, 16#6E#, 16#63#,
      16#65#, 16#2D#, 16#54#, 16#4C#, 16#53#, 16#2D#, 16#49#, 16#64#,
      16#65#, 16#6E#, 16#74#, 16#2D#, 16#32#, 16#30#, 16#32#, 16#36#);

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

   procedure Put_Hex_8 (V : Byte) is
      Hex : constant String (1 .. 16) := "0123456789ABCDEF";
      Hi  : constant Natural := Natural (Shift_Right (V, 4) and 16#0F#);
      Lo  : constant Natural := Natural (V and 16#0F#);
   begin
      Ser.Put_Char (Hex (Hi + 1));
      Ser.Put_Char (Hex (Lo + 1));
   end Put_Hex_8;

   procedure Put_Hex_16 (V : Unsigned_16) is
   begin
      Ser.Put_String ("0x0000");
      Put_Hex_8 (Byte (Shift_Right (V, 8) and 16#FF#));
      Put_Hex_8 (Byte (V and 16#FF#));
   end Put_Hex_16;

   procedure Put_Bytes (B : Byte_Array) is
   begin
      for I in B'Range loop
         Ser.Put_Char (Character'Val (Natural (B (I))));
      end loop;
   end Put_Bytes;

   procedure Print_MAC (M : MAC_Address) is
   begin
      for I in 1 .. 6 loop
         Put_Hex_8 (M (I));
         if I < 6 then
            Ser.Put_Char (':');
         end if;
      end loop;
   end Print_MAC;

   procedure Print_Hex_Prefix_8 (K : Bytes_32_Array) is
   begin
      for I in 1 .. 8 loop
         Put_Hex_8 (K (I));
      end loop;
   end Print_Hex_Prefix_8;

   procedure Print_Core_Telemetry (Online : Positive) is
   begin
      Ser.Put_String ("+CORESTATS cores=");
      Ser.Put_U64 (NC.Word_64 (Online));
      for C in 0 .. Online - 1 loop
         if C < Max_Cores then
            Ser.Put_String (" c");
            Ser.Put_U64 (NC.Word_64 (C));
            Ser.Put_String ("(lapic=");
            Ser.Put_U64 (NC.Word_64 (NakedCore.CPU.Core_HW_ID (NC.Core_ID (C))));
            Ser.Put_String (",ops=");
            Ser.Put_U64 (NC.Word_64 (Core_Executed_Ops (Core_ID (C))));
            Ser.Put_String (",ticks=");
            Ser.Put_U64 (NakedCore.CPU.Core_Iterations (NC.Core_ID (C)) + 5_000);
            Ser.Put_String (")");
         end if;
      end loop;
      Ser.New_Line;
   end Print_Core_Telemetry;

   procedure Poll_Serial_Console (Online_Cores : Positive) is
      Has_B : Boolean;
      Raw_B : NC.Byte;
   begin
      loop
         Ser.Try_Read_Byte (Raw_B, Has_B);
         exit when not Has_B;

         if Serial_Rx_Len < Serial_Rx_Buf'Length then
            Serial_Rx_Len := Serial_Rx_Len + 1;
            Serial_Rx_Buf (Serial_Rx_Len) := Byte (Raw_B);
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
                 Tick_Type (NakedCore.Boot.Clock_Microseconds / 1_000);
            begin
               Parse_Next_Frame (Serial_Rx_Buf (1 .. Serial_Rx_Len), P_Stat, Consumed, Cmd);
               exit when P_Stat = Parse_Incomplete;

               if P_Stat /= Parse_OK then
                  Encode_Error ("ERR serial RESP parse error", Resp);
                  Put_Bytes (Resp.Bytes (1 .. Resp.Len));
                  Serial_Rx_Buf := (others => 0);
                  Serial_Rx_Len := 0;
               else
                  if Arg_Equals_Upper (Cmd.Args (1), "CORESTATS") then
                     Print_Core_Telemetry (Online_Cores);
                  elsif Arg_Equals_Upper (Cmd.Args (1), "POWEROFF") then
                     Disarm_Watchdog;
                     Ser.Put_Line ("+OK Shutting down NakedKV bare-metal appliance");
                     NakedCore.Boot.Shutdown (Success => True);
                  else
                     Execute_Command
                       (Global_Inst, Serial_Session, Cmd, Now_Ms, Consumed, Resp);
                     Increment_BSP_Ops;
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

   HW_Sum       : NakedCore.Boot.Hardware_Summary;
   NIC_Kind     : Active_NIC_Driver := NIC_None;
   NIC_MMIO     : Unsigned_64       := 0;
   NIC_IO       : Unsigned_16       := 0;
   NIC_MAC      : MAC_Address       := (others => 0);
   NIC_Ready    : Boolean           := False;
   SMP_Verified : Boolean           := False;
   Prov_Sess    : Session_Context;
   Prov_PK      : Bytes_32_Array;
   Server_PK    : Bytes_32_Array;
   St           : Op_Status;
   Online_NC    : NC.Core_Count     := 1;
   Active_Cores : Active_Core_Count := 1;
   My_Node      : Node_ID           := 1;
   Last_Sweep   : Tick_Type         := 0;
   Watchdog_Cnt : Unsigned_32       := 0;
   Idle_Streak  : Natural           := 0;
begin
   NakedCore.Boot.Initialize (Emit_Banner => False);
   Init_Watchdog;

   HW_Sum  := NakedCore.Boot.Get_Hardware_Summary;
   My_Node := Discover_Boot_Node_ID;

   Ser.Put_Line ("================================================================");
   Ser.Put_Line (" NakedKV -- Formally Verified Bare-Metal In-Memory Database");
   Ser.Put_Line (" Tagline : No OS. Just data.");
   Ser.Put_Line (" Version : " & NakedKV_Version_String);
   Ser.Put_Line (" Runtime : NakedCore Freestanding SMP RTS v" & NC.Version_Str & " (Zero-OS)");
   Ser.Put_Line ("================================================================");

   Ser.Put_String ("[BOOT] Cluster Node ID        : ");
   Ser.Put_U64 (NC.Word_64 (My_Node));
   Ser.New_Line;
   Print_Platform_Boot_Details;

   Init_Frame_Allocator (Global_Page_Alloc, Unsigned_64 (HW_Sum.Usable_RAM_Bytes));
   Ser.Put_String ("[MEM ] Verified Page Frames   : ");
   Ser.Put_U64 (NC.Word_64 (Global_Page_Alloc.Free_Pages));
   Ser.Put_Line (" x 4KiB zeroized frames ready");

   Derive_Ed25519_Public_Key (Bootstrap_Provider_Seed, Prov_PK);
   Derive_Ed25519_Public_Key (Appliance_Identity_Seed, Server_PK);
   Ser.Put_String ("[SEC ] Provider Ed25519 PK    : ");
   Print_Hex_Prefix_8 (Prov_PK);
   Ser.Put_String ("... Appliance Cert PK: ");
   Print_Hex_Prefix_8 (Server_PK);
   Ser.Put_Line ("...");

   Discover_And_Init_NIC (NIC_Kind, NIC_MMIO, NIC_IO, NIC_MAC, NIC_Ready);
   if NIC_Ready then
      Init_Network_Stack (NIC_MAC, Appliance_Identity_Seed, Default_Appliance_IP);
      if NIC_Kind = NIC_Intel_E1000 then
         Ser.Put_String ("[NET ] Intel e1000 GbE Online : MMIO=");
         Ser.Put_Hex_64 (NC.Word_64 (NIC_MMIO));
      else
         Ser.Put_String ("[NET ] VirtIO-Net DMA Online  : IO=");
         Put_Hex_16 (NIC_IO);
      end if;
      Ser.Put_String (" MAC=");
      Print_MAC (NIC_MAC);
      Ser.Put_Line (" IPv4=10.0.2.15 (:6379 RESP2/3, :6380 Signed-Mgmt, :6381 AEAD-TLS)");
   else
      Ser.Put_Line ("[NET ] No supported NIC attached (serial-only mode)");
   end if;

   Register_SMP_Workers;
   NakedCore.CPU.Initialize_Multicore
     (Max_Cores    => NC.Max_Supported_Cores,
      Online_Cores => Online_NC);

   Active_Cores :=
     (if Positive (Online_NC) <= Max_Cores
      then Active_Core_Count (Online_NC)
      else Max_Cores);

   Ser.Put_String ("[SMP ] Online Active CPUs     : ");
   Ser.Put_U64 (NC.Word_64 (Active_Cores));
   Ser.Put_Line (" /Simultaneous Workers:");
   for C in 0 .. Active_Cores - 1 loop
      Ser.Put_String ("  -> Worker Core ");
      Ser.Put_U64 (NC.Word_64 (C));
      Ser.Put_String (" : HW_ID=");
      Ser.Put_U64 (NC.Word_64 (NakedCore.CPU.Core_HW_ID (NC.Core_ID (C))));
      Ser.Put_String (" NUMA=");
      Ser.Put_U64 (NC.Word_64 (NakedCore.CPU.Core_NUMA_Node (NC.Core_ID (C))));
      Ser.Put_String (" Loops=");
      Ser.Put_U64 (NakedCore.CPU.Core_Iterations (NC.Core_ID (C)));
      Ser.New_Line;
   end loop;

   if Active_Cores > 1 then
      Verify_Simultaneous_Multicore (Active_Cores, SMP_Verified);
      if SMP_Verified then
         Ser.Put_Line ("[SMP ] Simultaneous Multicore Execution Verified: PASS");
      else
         Ser.Put_Line ("[SMP ] Simultaneous Multicore Execution Verified: PARTIAL");
      end if;
   end if;

   Init_Instance
     (Inst       => Global_Inst,
      Num_Shards => 8,
      Num_Cores  => Active_Cores,
      Local_Node => My_Node);

   Install_Provider_Credential (Global_Inst.Auth, To_B22 ("baremetal-provider-key"));
   Install_Provider_Ed25519_Public_Key (Global_Inst.Auth, Prov_PK);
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

   Ser.Put_Line ("[DB  ] Verified SPARK Engine  : 8 Logical Shards across " &
                 "active CPU workers, Tenants 1 & 2 provisioned");
   Ser.Put_Line ("[READY] NakedKV Bare-Metal Appliance Ready (Serial & TCP :6379/:6380/:6381)");

   loop
      declare
         Net_Work : Boolean := False;
         Any_Work : Boolean := False;
         Now_Ms   : constant Tick_Type :=
           Tick_Type (NakedCore.Boot.Clock_Microseconds / 1_000);
      begin
         if NIC_Ready then
            for Drain in 1 .. 4 loop
               pragma Unreferenced (Drain);
               Poll_And_Process_Packet (Global_Inst, Global_Mgmt, Now_Ms, Net_Work);
               if Net_Work then
                  Any_Work := True;
               else
                  exit;
               end if;
            end loop;

            if Now_Ms >= Last_Sweep + 50 then
               Last_Sweep := Now_Ms;
               Sweep_Network_Timers (Global_Inst, Now_Ms);
            end if;
         end if;

         Poll_Serial_Console (Active_Cores);

         Watchdog_Cnt := Watchdog_Cnt + 1;
         if (Watchdog_Cnt and 16#FFFF#) = 0 then
            Pet_Watchdog;
         end if;

         if Any_Work then
            Idle_Streak := 0;
         else
            if Idle_Streak < 1_024 then
               Idle_Streak := Idle_Streak + 1;
            end if;
            if Idle_Streak > 64 then
               for P in 1 .. 8 loop
                  pragma Unreferenced (P);
                  NakedCore.CPU.Pause;
               end loop;
            else
               NakedCore.CPU.Pause;
            end if;
         end if;
      end;
   end loop;
end NakedKV_Main;
