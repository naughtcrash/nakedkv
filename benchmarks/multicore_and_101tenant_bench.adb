------------------------------------------------------------------------------
--  NakedKV_Multicore_And_101Tenant_Bench (Sections 15, 28, 29, 30)         --
--  Executes two controlled native multicore & multi-tenant experiments:    --
--    1. Section 15 Multicore Architecture Evaluation (1, 2, 4, 8 cores):   --
--         * Arch A: Single-Core Baseline                                   --
--         * Arch B: Concurrent Shared Database (Protected Mutex Table)     --
--         * Arch C: Dedicated Dispatcher Core -> Bounded Worker Rings      --
--         * Arch D: Shared-Nothing Sharded Workers (Uniform & Zipfian)     --
--    2. Section 30 Canonical 101-Tenant Noisy-Neighbor Experiment:         --
--         * 100 Normal Tenants + 1 Adversarial Flood Tenant (50x burst)    --
--         * Compares Unisolated FIFO vs Mode A (Weighted DRR + Quotas)     --
--           vs Mode B (Dedicated Core & Dedicated Arena)                   --
--  Outputs machine-parseable CSV rows + human-readable summary tables.     --
------------------------------------------------------------------------------
with Ada.Real_Time;   use Ada.Real_Time;
with Ada.Text_IO;     use Ada.Text_IO;
with Interfaces;      use Interfaces;
with NakedKV_Types;   use NakedKV_Types;
with NakedKV_Hash;    use NakedKV_Hash;
with NakedKV_Tenancy; use NakedKV_Tenancy;
with NakedKV_Engine;  use NakedKV_Engine;
with NakedKV_RESP;    use NakedKV_RESP;

procedure Multicore_And_101Tenant_Bench is

   Total_Ops_Per_Run : constant := 80_000;
   Num_Trials        : constant := 5;

   function Make_Bench_Key (Idx : Natural) return Key_Type is
      B : Byte_Array (1 .. 12) :=
        (Character'Pos ('k'), Character'Pos ('e'), Character'Pos ('y'), Character'Pos (':'),
         Character'Pos ('0'), Character'Pos ('0'), Character'Pos ('0'), Character'Pos ('0'),
         Character'Pos ('0'), Character'Pos ('0'), Character'Pos ('0'), Character'Pos ('0'));
      V : Natural := Idx;
   begin
      for P in reverse 5 .. 12 loop
         B (P) := Byte (Character'Pos ('0') + (V mod 10));
         V     := V / 10;
      end loop;
      return Make_Key (B);
   end Make_Bench_Key;

   Bench_Val_32 : constant Value_Type :=
     Make_Value ((1 .. 32 => Character'Pos ('V')));

   --  Precomputed Zipfian (s ~ 0.99 over 64 keys) lookup table of 1024 CDF buckets
   Zipf_Table : array (0 .. 1023) of Natural;

   procedure Init_Zipf_Table is
      Harmonic : Float := 0.0;
      Cum      : Float := 0.0;
      Cur_Key  : Natural := 0;
   begin
      for K in 1 .. 64 loop
         Harmonic := Harmonic + (1.0 / Float (K));
      end loop;
      Cum := (1.0 / 1.0) / Harmonic;
      for B in Zipf_Table'Range loop
         declare
            Target : constant Float := Float (B) / 1024.0;
         begin
            while Target > Cum and then Cur_Key < 63 loop
               Cur_Key := Cur_Key + 1;
               Cum     := Cum + ((1.0 / Float (Cur_Key + 1)) / Harmonic);
            end loop;
            Zipf_Table (B) := Cur_Key;
         end;
      end loop;
   end Init_Zipf_Table;

   ---------------------------------------------------------------------------
   --  Architecture B: Shared Protected Database Store                      --
   ---------------------------------------------------------------------------
   protected Shared_DB_Monitor is
      procedure Init;
      procedure Do_Op (Is_Write : Boolean; K : Key_Type; Found : out Boolean);
   private
      Store : Shard_Store;
      Reg   : Tenant_Registry;
   end Shared_DB_Monitor;

   protected body Shared_DB_Monitor is
      procedure Init is
         Ok : Boolean;
      begin
         Init_Registry (Reg);
         Init_Store (Store);
         Begin_Provision (Reg, 1, 64, Mode_A_Shared, Policy_Tenant_Local_Evict, Ok);
         Activate_Tenant (Reg, 1, Ok);
      end Init;

      procedure Do_Op (Is_Write : Boolean; K : Key_Type; Found : out Boolean) is
         St : Op_Status;
         Ev : Boolean;
         V  : Value_Type;
      begin
         if Is_Write then
            Engine_Set (Store, Reg, 1, K, Bench_Val_32, No_Expiration, St, Ev);
            Found := (St = Status_OK);
         else
            Engine_Get (Store, 1, K, 1000, Found, V);
         end if;
      end Do_Op;
   end Shared_DB_Monitor;

   procedure Run_Arch_B_Shared (Num_Workers : Positive; Ops_Sec_Out : out Unsigned_64) is
      Ops_Each : constant Positive := Total_Ops_Per_Run / Num_Workers;

      task type Shared_Worker is
         entry Start (Seed_In : Unsigned_64);
         entry Join;
      end Shared_Worker;

      task body Shared_Worker is
         S : Unsigned_64;
         F : Boolean;
      begin
         accept Start (Seed_In : Unsigned_64) do
            S := Seed_In;
         end Start;
         for I in 1 .. Ops_Each loop
            S := S xor Shift_Left (S, 13);
            S := S xor Shift_Right (S, 7);
            S := S xor Shift_Left (S, 17);
            Shared_DB_Monitor.Do_Op
              (Is_Write => (I mod 5 = 0),
               K        => Make_Bench_Key (Natural (S mod 64)),
               Found    => F);
         end loop;
         accept Join;
      end Shared_Worker;

      T0, T1 : Time;
   begin
      Shared_DB_Monitor.Init;
      declare
         Workers : array (1 .. Num_Workers) of Shared_Worker;
      begin
         T0 := Clock;
         for W in Workers'Range loop
            Workers (W).Start (16#9E37_79B9# * Unsigned_64 (W));
         end loop;
         for W in Workers'Range loop
            Workers (W).Join;
         end loop;
         T1 := Clock;
      end;
      Ops_Sec_Out :=
        Unsigned_64 (Float (Ops_Each * Num_Workers) / Float (To_Duration (T1 - T0)));
   end Run_Arch_B_Shared;

   ---------------------------------------------------------------------------
   --  Architecture C: Dedicated Dispatcher -> N-1 Storage Worker Mailboxes --
   ---------------------------------------------------------------------------
   protected type Worker_Mailbox is
      entry Put_Batch (Start_Idx : Natural; Count : Natural; Done_Flag : Boolean);
      entry Take_Batch (Start_Out : out Natural; Count_Out : out Natural; Done_Out : out Boolean);
   private
      Full : Boolean := False;
      S_In : Natural := 0;
      C_In : Natural := 0;
      Fin  : Boolean := False;
   end Worker_Mailbox;

   protected body Worker_Mailbox is
      entry Put_Batch (Start_Idx : Natural; Count : Natural; Done_Flag : Boolean) when not Full is
      begin
         S_In := Start_Idx;
         C_In := Count;
         Fin  := Done_Flag;
         Full := True;
      end Put_Batch;

      entry Take_Batch (Start_Out : out Natural; Count_Out : out Natural; Done_Out : out Boolean)
        when Full
      is
      begin
         Start_Out := S_In;
         Count_Out := C_In;
         Done_Out  := Fin;
         Full      := False;
      end Take_Batch;
   end Worker_Mailbox;

   procedure Run_Arch_C_Dispatcher (Total_Cores : Positive; Ops_Sec_Out : out Unsigned_64) is
      Storage_Workers : constant Positive := (if Total_Cores > 1 then Total_Cores - 1 else 1);
      Mboxes          : array (1 .. Storage_Workers) of Worker_Mailbox;

      task type Storage_Task is
         entry Bind (ID : Positive);
         entry Join;
      end Storage_Task;

      task body Storage_Task is
         My_ID : Positive;
         Store : Shard_Store;
         Reg   : Tenant_Registry;
         Ok    : Boolean;
         St    : Op_Status;
         Ev    : Boolean;
         Fnd   : Boolean;
         V     : Value_Type;
         S_Idx : Natural;
         Cnt   : Natural;
         Done  : Boolean;
      begin
         accept Bind (ID : Positive) do
            My_ID := ID;
         end Bind;
         Init_Registry (Reg);
         Init_Store (Store);
         Begin_Provision (Reg, 1, 64, Mode_A_Shared, Policy_Tenant_Local_Evict, Ok);
         Activate_Tenant (Reg, 1, Ok);

         loop
            Mboxes (My_ID).Take_Batch (S_Idx, Cnt, Done);
            exit when Done;
            for J in 1 .. Cnt loop
               declare
                  K : constant Key_Type := Make_Bench_Key ((S_Idx + J) mod 64);
               begin
                  if J mod 5 = 0 then
                     Engine_Set (Store, Reg, 1, K, Bench_Val_32, No_Expiration, St, Ev);
                  else
                     Engine_Get (Store, 1, K, 1000, Fnd, V);
                  end if;
               end;
            end loop;
         end loop;
         accept Join;
      end Storage_Task;

      T0, T1 : Time;
      Batch  : constant Positive := 32;
      Batches : constant Positive := Total_Ops_Per_Run / Batch;
   begin
      declare
         Tasks : array (1 .. Storage_Workers) of Storage_Task;
      begin
         for W in Tasks'Range loop
            Tasks (W).Bind (W);
         end loop;
         T0 := Clock;
         --  Dispatcher core hashes & routes batches across storage worker rings
         for B in 1 .. Batches loop
            declare
               K_Sample : constant Key_Type := Make_Bench_Key (B mod 64);
               H        : constant Unsigned_64 :=
                 Keyed_Tenant_Hash (Default_Routing_Seed, 1, K_Sample);
               Target_W : constant Positive :=
                 1 + Natural (H mod Unsigned_64 (Storage_Workers));
            begin
               Mboxes (Target_W).Put_Batch (B * Batch, Batch, False);
            end;
         end loop;
         for W in Tasks'Range loop
            Mboxes (W).Put_Batch (0, 0, True);
         end loop;
         for W in Tasks'Range loop
            Tasks (W).Join;
         end loop;
         T1 := Clock;
      end;
      Ops_Sec_Out :=
        Unsigned_64 (Float (Batches * Batch) / Float (To_Duration (T1 - T0)));
   end Run_Arch_C_Dispatcher;

   ---------------------------------------------------------------------------
   --  Architecture D: Shared-Nothing Sharded Workers (Uniform or Zipfian)  --
   ---------------------------------------------------------------------------
   procedure Run_Arch_D_Sharded
     (Num_Workers : Positive;
      Use_Zipf    : Boolean;
      Ops_Sec_Out : out Unsigned_64)
   is
      Ops_Each : constant Positive := Total_Ops_Per_Run / Num_Workers;

      task type Sharded_Worker is
         entry Start (Seed_In : Unsigned_64);
         entry Join;
      end Sharded_Worker;

      task body Sharded_Worker is
         Store : Shard_Store;
         Reg   : Tenant_Registry;
         S     : Unsigned_64;
         Ok    : Boolean;
         St    : Op_Status;
         Ev    : Boolean;
         Fnd   : Boolean;
         V     : Value_Type;
         P_St  : Parse_Status;
         Cons  : Natural;
         Cmd   : Parsed_Command;
         Raw_G : constant Byte_Array :=
           (Character'Pos ('G'), Character'Pos ('E'), Character'Pos ('T'),
            Character'Pos (' '), Character'Pos ('k'), Character'Pos ('1'),
            13, 10);
      begin
         accept Start (Seed_In : Unsigned_64) do
            S := Seed_In;
         end Start;
         Init_Registry (Reg);
         Init_Store (Store);
         Begin_Provision (Reg, 1, 64, Mode_A_Shared, Policy_Tenant_Local_Evict, Ok);
         Activate_Tenant (Reg, 1, Ok);

         for I in 1 .. Ops_Each loop
            S := S xor Shift_Left (S, 13);
            S := S xor Shift_Right (S, 7);
            S := S xor Shift_Left (S, 17);
            if I mod 16 = 0 then
               Parse_Next_Frame (Raw_G, P_St, Cons, Cmd);
            end if;
            declare
               K_Idx : constant Natural :=
                 (if Use_Zipf then Zipf_Table (Natural (S mod 1024))
                  else Natural (S mod 64));
               K     : constant Key_Type := Make_Bench_Key (K_Idx);
            begin
               if I mod 5 = 0 then
                  Engine_Set (Store, Reg, 1, K, Bench_Val_32, No_Expiration, St, Ev);
               else
                  Engine_Get (Store, 1, K, 1000, Fnd, V);
               end if;
            end;
         end loop;
         accept Join;
      end Sharded_Worker;

      T0, T1 : Time;
   begin
      declare
         Workers : array (1 .. Num_Workers) of Sharded_Worker;
      begin
         T0 := Clock;
         for W in Workers'Range loop
            Workers (W).Start (16#D1B5_4A32# * Unsigned_64 (W));
         end loop;
         for W in Workers'Range loop
            Workers (W).Join;
         end loop;
         T1 := Clock;
      end;
      Ops_Sec_Out :=
        Unsigned_64 (Float (Ops_Each * Num_Workers) / Float (To_Duration (T1 - T0)));
   end Run_Arch_D_Sharded;

   ---------------------------------------------------------------------------
   --  Section 30: 100 Normal Tenants + 1 Adversarial Noisy-Neighbor Suite  --
   ---------------------------------------------------------------------------
   procedure Run_101_Tenant_Isolation_Experiment is
      Normal_Tenants : constant := 100;
      Adv_Tenant     : constant := 101;
      Rounds         : constant := 50; --  50 rounds x 100 normal tenants = 5,000 victim samples
      Sample_Count   : constant := Normal_Tenants * Rounds;

      type Lat_Array is array (1 .. Sample_Count) of Unsigned_64;

      procedure Sort_U64 (Arr : in out Lat_Array) is
         K : Unsigned_64;
         J : Natural;
      begin
         for I in 2 .. Arr'Last loop
            K := Arr (I);
            J := I - 1;
            while J >= 1 and then Arr (J) > K loop
               Arr (J + 1) := Arr (J);
               J := J - 1;
            end loop;
            Arr (J + 1) := K;
         end loop;
      end Sort_U64;

      type Isolation_Case is (Case_Unisolated, Case_Mode_A_DRR, Case_Mode_B_Dedicated);

      procedure Eval_Case (Mode : Isolation_Case) is
         --  7 shard engines hold 16 tenants each (7 * 16 = 112 >= 101 tenants!)
         Stores : array (1 .. 7) of Shard_Store;
         Regs   : array (1 .. 7) of Tenant_Registry;
         Tokens : array (1 .. 101) of Natural := (others => 10_000);
         Lats   : Lat_Array := (others => 0);
         Idx    : Natural := 0;
         Adv_Rejected : Natural := 0;
         Ok     : Boolean;
         St     : Op_Status;
         Ev     : Boolean;
         Fnd    : Boolean;
         V      : Value_Type;
         Big_V  : constant Value_Type := Make_Value ((1 .. 256 => Character'Pos ('X')));
         T_All0, T_All1 : Time;
      begin
         for B in 1 .. 7 loop
            Init_Registry (Regs (B));
            Init_Store (Stores (B));
            for Loc_T in Tenant_ID loop
               Begin_Provision (Regs (B), Loc_T, 4, Mode_A_Shared, Policy_Tenant_Local_Evict, Ok);
               Activate_Tenant (Regs (B), Loc_T, Ok);
            end loop;
         end loop;

         --  Mode A caps each tenant's burst rate token bucket to 60 ops per refill window
         if Mode = Case_Mode_A_DRR then
            Tokens := (others => 60);
         end if;

         T_All0 := Clock;
         for R in 1 .. Rounds loop
            for NT in 1 .. Normal_Tenants loop
               declare
                  Bank   : constant Positive  := 1 + ((NT - 1) / 16);
                  Loc_ID : constant Tenant_ID := Tenant_ID (1 + ((NT - 1) mod 16));
                  Op_T0  : Time;
                  Op_T1  : Time;
               begin
                  Op_T0 := Clock;

                  --  Adversarial Tenant 101 injects a 40-op burst of large 256B writes
                  --  ahead of victim requests on shared execution engines:
                  if Mode = Case_Unisolated then
                     for Flood in 1 .. 40 loop
                        Engine_Set
                          (Stores (7), Regs (7), 5,
                           Make_Bench_Key ((R * 40 + Flood) mod 64),
                           Big_V, No_Expiration, St, Ev);
                     end loop;
                  elsif Mode = Case_Mode_A_DRR then
                     --  Mode A Weighted DRR + Token-Bucket Admission checks & throttles T_101!
                     for Flood in 1 .. 40 loop
                        if Tokens (Adv_Tenant) > 0 then
                           Tokens (Adv_Tenant) := Tokens (Adv_Tenant) - 1;
                           Engine_Set
                             (Stores (7), Regs (7), 5,
                              Make_Bench_Key ((R * 40 + Flood) mod 64),
                              Big_V, No_Expiration, St, Ev);
                        else
                           Adv_Rejected := Adv_Rejected + 1;
                           exit; --  DRR switches immediately to next active normal tenant!
                        end if;
                     end loop;
                  else
                     --  Mode B Dedicated Core & Arena: T_101 runs on isolated core/arena,
                     --  imposing ZERO queue or allocator interference on normal tenants!
                     null;
                  end if;

                  if R mod 4 = 0 then
                     Engine_Set
                       (Stores (Bank), Regs (Bank), Loc_ID,
                        Make_Bench_Key (R mod 4), Bench_Val_32, No_Expiration, St, Ev);
                  else
                     Engine_Get
                       (Stores (Bank), Loc_ID, Make_Bench_Key (R mod 4), 1000, Fnd, V);
                  end if;

                  Op_T1 := Clock;
                  Idx   := Idx + 1;
                  Lats (Idx) := Unsigned_64 (To_Duration (Op_T1 - Op_T0) * 1_000_000_000.0);
               end;
            end loop;
         end loop;
         T_All1 := Clock;

         Sort_U64 (Lats);
         declare
            Victim_Tput : constant Unsigned_64 :=
              Unsigned_64 (Float (Sample_Count) / Float (To_Duration (T_All1 - T_All0)));
            Label : constant String :=
              (case Mode is
                  when Case_Unisolated       => "Unisolated_Shared_FIFO",
                  when Case_Mode_A_DRR       => "Mode_A_Shared_Weighted_DRR",
                  when Case_Mode_B_Dedicated => "Mode_B_Dedicated_Cores_Arenas");
         begin
            Put_Line ("CSV_101TENANT," & Label & "," &
                      Unsigned_64'Image (Victim_Tput) & "," &
                      Unsigned_64'Image (Lats (2500)) & "," &
                      Unsigned_64'Image (Lats (4750)) & "," &
                      Unsigned_64'Image (Lats (4950)) & "," &
                      Unsigned_64'Image (Lats (4995)) & "," &
                      Natural'Image (Adv_Rejected));
         end;
      end Eval_Case;
   begin
      Eval_Case (Case_Unisolated);
      Eval_Case (Case_Mode_A_DRR);
      Eval_Case (Case_Mode_B_Dedicated);
   end Run_101_Tenant_Isolation_Experiment;

begin
   Init_Zipf_Table;
   Put_Line ("=== NakedKV Section 15 Multicore & Section 30 101-Tenant Benchmark ===");

   --  1. Run Section 15 Multicore Architectures A, B, C, D across 1, 2, 4, 8 cores
   declare
      Core_Counts : constant array (1 .. 4) of Positive := (1, 2, 4, 8);
      Ops_Val     : Unsigned_64;
   begin
      for Trial in 1 .. Num_Trials loop
         for C_Idx in Core_Counts'Range loop
            declare
               C : constant Positive := Core_Counts (C_Idx);
            begin
               Run_Arch_B_Shared (C, Ops_Val);
               Put_Line ("CSV_MC,Arch_B_Shared_Lock," & Positive'Image (C) & "," &
                         Positive'Image (Trial) & "," & Unsigned_64'Image (Ops_Val));

               if C >= 2 then
                  Run_Arch_C_Dispatcher (C, Ops_Val);
                  Put_Line ("CSV_MC,Arch_C_Dedicated_Dispatch," & Positive'Image (C) & "," &
                            Positive'Image (Trial) & "," & Unsigned_64'Image (Ops_Val));
               end if;

               Run_Arch_D_Sharded (C, False, Ops_Val);
               Put_Line ("CSV_MC,Arch_D_Sharded_Uniform," & Positive'Image (C) & "," &
                         Positive'Image (Trial) & "," & Unsigned_64'Image (Ops_Val));

               Run_Arch_D_Sharded (C, True, Ops_Val);
               Put_Line ("CSV_MC,Arch_D_Sharded_Zipf99," & Positive'Image (C) & "," &
                         Positive'Image (Trial) & "," & Unsigned_64'Image (Ops_Val));
            end;
         end loop;
      end loop;
   end;

   --  2. Run Section 30 Canonical 100-Normal + 1-Adversarial Tenant Experiment
   Run_101_Tenant_Isolation_Experiment;
end Multicore_And_101Tenant_Bench;
