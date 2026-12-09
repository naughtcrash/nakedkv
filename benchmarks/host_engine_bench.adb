------------------------------------------------------------------------------
--  NakedKV Host Engine Benchmark (Experiment E2 Baseline & Isolation Test) --
--  Measures single-tenant & multi-tenant throughput, tail latency (p50,    --
--  p95, p99, p99.9), and static memory footprint on host hardware.         --
------------------------------------------------------------------------------
with Ada.Real_Time;   use Ada.Real_Time;
with Ada.Text_IO;     use Ada.Text_IO;
with Interfaces;      use Interfaces;
with NakedKV_Types;   use NakedKV_Types;
with NakedKV_Tenancy; use NakedKV_Tenancy;
with NakedKV_Auth;    use NakedKV_Auth;
with NakedKV_Engine;  use NakedKV_Engine;
with NakedKV_RESP;    use NakedKV_RESP;
with NakedKV_Workers; use NakedKV_Workers;
with NakedKV_Mgmt;    use NakedKV_Mgmt;

procedure Host_Engine_Bench is

   Num_Samples : constant := 10_000;
   type Latency_Array is array (1 .. Num_Samples) of Duration;

   procedure Sort_Latencies (Arr : in out Latency_Array) is
      Key_D : Duration;
      J     : Natural;
   begin
      for I in 2 .. Arr'Last loop
         Key_D := Arr (I);
         J     := I - 1;
         while J >= 1 and then Arr (J) > Key_D loop
            Arr (J + 1) := Arr (J);
            J := J - 1;
         end loop;
         Arr (J + 1) := Key_D;
      end loop;
   end Sort_Latencies;

   function To_Bytes (S : String) return Byte_Array is
      Res : Byte_Array (1 .. S'Length) := (others => 0);
   begin
      for I in 0 .. S'Length - 1 loop
         Res (I + 1) := Byte (Character'Pos (S (S'First + I)));
      end loop;
      return Res;
   end To_Bytes;

   function To_Ns (D : Duration) return Unsigned_64 is
   begin
      return Unsigned_64 (D * 1_000_000_000.0);
   end To_Ns;

   Inst      : NakedKV_Instance;
   Mgmt      : Mgmt_State;
   Prov_Sess : Session_Context;
   Sess_T1   : Session_Context := Unauthenticated_Session;
   Sess_Adv  : Session_Context := Unauthenticated_Session;
   St        : Op_Status;
   Lats      : Latency_Array;

begin
   Put_Line ("=== NakedKV Experiment E2 (Host-Compiled SPARK Engine) Benchmark ===");
   Put_Line ("Slot_Entry static size (bits/bytes) :" &
             Integer'Image (Slot_Entry'Size) & " bits /" &
             Integer'Image (Slot_Entry'Size / 8) & " bytes");
   Put_Line ("NakedKV_Instance total footprint    :" &
             Integer'Image (NakedKV_Instance'Size / 8) & " bytes");

   Init_Instance (Inst, Num_Shards => 16, Num_Cores => 4);
   Install_Provider_Credential (Inst.Auth, To_Bytes ("bench-provider-secret"));
   Authenticate_Provider_Session
     (Inst.Auth, To_Bytes ("bench-provider-secret"), Prov_Sess, St);

   Provision_Tenant_Atomic
     (Inst, Mgmt, Prov_Sess, 1, 1, 256, Mode_A_Shared, Policy_Tenant_Local_Evict,
      To_Bytes ("ro1"), To_Bytes ("rw1"), To_Bytes ("adm1"), St);
   Inst.Tenants.Tenants (1).Rate_Burst_Cap     := 1_000_000;
   Inst.Tenants.Tenants (1).Rate_Limit_Tokens  := 1_000_000;
   Inst.Tenants.Tenants (1).Net_Byte_Burst_Cap := 1_000_000_000;
   Inst.Tenants.Tenants (1).Net_Byte_Tokens    := 1_000_000_000;
   Inst.Tenants.Tenants (1).CPU_Work_Budget    := 1_000_000_000;

   Provision_Tenant_Atomic
     (Inst, Mgmt, Prov_Sess, 2, 2, 16, Mode_A_Shared, Policy_Tenant_Local_Evict,
      To_Bytes ("ro2"), To_Bytes ("rw2"), To_Bytes ("adm2"), St);
   Inst.Tenants.Tenants (2).Rate_Burst_Cap    := 500;
   Inst.Tenants.Tenants (2).Rate_Limit_Tokens := 500;

   Authenticate_Tenant_Session
     (Inst.Auth, Inst.Tenants, 1, To_Bytes ("rw1"), Sess_T1, St);
   Authenticate_Tenant_Session
     (Inst.Auth, Inst.Tenants, 2, To_Bytes ("rw2"), Sess_Adv, St);

   --  Pre-build parsed RESP2 SET and GET commands (32-byte value workload)
   declare
      Set_Cmd   : Parsed_Command;
      Get_Cmd   : Parsed_Command;
      P_St      : Parse_Status;
      Cons      : Natural;
      Resp      : Encoded_Response;
      T_Start   : Time;
      T_End     : Time;
      Op_T0     : Time;
      Op_T1     : Time;
      Total_Sec : Duration;
      Ops_Sec   : Unsigned_64;
      Set_Frame : constant Byte_Array :=
        To_Bytes ("*3" & ASCII.CR & ASCII.LF &
                  "$3" & ASCII.CR & ASCII.LF & "SET" & ASCII.CR & ASCII.LF &
                  "$12" & ASCII.CR & ASCII.LF & "bench:key:01" & ASCII.CR & ASCII.LF &
                  "$32" & ASCII.CR & ASCII.LF & "0123456789abcdef0123456789abcdef" &
                  ASCII.CR & ASCII.LF);
      Get_Frame : constant Byte_Array :=
        To_Bytes ("*2" & ASCII.CR & ASCII.LF &
                  "$3" & ASCII.CR & ASCII.LF & "GET" & ASCII.CR & ASCII.LF &
                  "$12" & ASCII.CR & ASCII.LF & "bench:key:01" & ASCII.CR & ASCII.LF);
   begin
      Parse_Next_Frame (Set_Frame, P_St, Cons, Set_Cmd);
      Parse_Next_Frame (Get_Frame, P_St, Cons, Get_Cmd);

      --  1. Mixed 50% SET / 50% GET Single-Tenant Benchmark (10,000 timed ops)
      T_Start := Clock;
      for I in 1 .. Num_Samples loop
         Op_T0 := Clock;
         if I mod 2 = 1 then
            Execute_Command (Inst, Sess_T1, Set_Cmd, 1000, Set_Frame'Length, Resp);
         else
            Execute_Command (Inst, Sess_T1, Get_Cmd, 1000, Get_Frame'Length, Resp);
         end if;
         Op_T1    := Clock;
         Lats (I) := To_Duration (Op_T1 - Op_T0);
      end loop;
      T_End := Clock;

      Total_Sec := To_Duration (T_End - T_Start);
      Ops_Sec   := Unsigned_64 (Float (Num_Samples) / Float (Total_Sec));
      Sort_Latencies (Lats);

      Put_Line ("[E2 Single-Tenant 50/50 SET+GET (32B payload), N=10,000]");
      Put_Line ("  Throughput : " & Unsigned_64'Image (Ops_Sec) & " ops/sec");
      Put_Line ("  p50  lat   : " & Unsigned_64'Image (To_Ns (Lats (5000))) & " ns");
      Put_Line ("  p95  lat   : " & Unsigned_64'Image (To_Ns (Lats (9500))) & " ns");
      Put_Line ("  p99  lat   : " & Unsigned_64'Image (To_Ns (Lats (9900))) & " ns");
      Put_Line ("  p99.9 lat  : " & Unsigned_64'Image (To_Ns (Lats (9990))) & " ns");

      --  2. Interleaved Noisy-Neighbor Benchmark (Tenant 2 saturating quota/rate limit)
      Inst.Tenants.Tenants (1).Rate_Limit_Tokens := 1_000_000;
      Inst.Tenants.Tenants (1).CPU_Work_Consumed := 0;

      for I in 1 .. Num_Samples loop
         --  Adversarial Tenant 2 attempts 2 ops for every 1 op of Tenant 1
         Execute_Command (Inst, Sess_Adv, Set_Cmd, 2000, Set_Frame'Length, Resp);
         Execute_Command (Inst, Sess_Adv, Set_Cmd, 2000, Set_Frame'Length, Resp);

         Op_T0 := Clock;
         Execute_Command (Inst, Sess_T1, Get_Cmd, 2000, Get_Frame'Length, Resp);
         Op_T1    := Clock;
         Lats (I) := To_Duration (Op_T1 - Op_T0);
      end loop;
      Sort_Latencies (Lats);

      Put_Line ("[E2 Multi-Tenant Noisy-Neighbor Contention (Tenant 1 victim GETs), N=10,000]");
      Put_Line ("  Tenant 2 throttled rejections :" &
                Unsigned_64'Image (Inst.Metrics.Tenants (2).Rejected_Requests));
      Put_Line ("  Tenant 1 p50  lat             :" &
                Unsigned_64'Image (To_Ns (Lats (5000))) & " ns");
      Put_Line ("  Tenant 1 p99  lat             :" &
                Unsigned_64'Image (To_Ns (Lats (9900))) & " ns");
      Put_Line ("  Tenant 1 p99.9 lat            :" &
                Unsigned_64'Image (To_Ns (Lats (9990))) & " ns");
   end;
end Host_Engine_Bench;
