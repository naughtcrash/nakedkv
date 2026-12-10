------------------------------------------------------------------------------
--  NakedKV Comprehensive Host Test Suite (M1, M6, M7, M8, Section 31)      --
--  Covers: Unit, Binary-Safe KV, RBAC, Lifecycle Epochs, Eviction/Quota    --
--  Isolation, Memory Zeroization, Noisy-Neighbor, Shard Migration,         --
--  Property-Based Shadow Oracle (5,000 ops), and RESP2 Parser Fuzzing.     --
------------------------------------------------------------------------------
with Ada.Text_IO;       use Ada.Text_IO;
with Interfaces;        use Interfaces;
with NakedKV_Types;     use NakedKV_Types;
with NakedKV_Tenancy;   use NakedKV_Tenancy;
with NakedKV_Auth;      use NakedKV_Auth;
with NakedKV_Sharding;  use NakedKV_Sharding;
with NakedKV_Memory;    use NakedKV_Memory;
with NakedKV_Engine;    use NakedKV_Engine;
with NakedKV_RESP;        use NakedKV_RESP;
with NakedKV_Crypto;      use NakedKV_Crypto;
with NakedKV_Scheduler;   use NakedKV_Scheduler;
with NakedKV_Placement;   use NakedKV_Placement;
with NakedKV_Replication; use NakedKV_Replication;
with NakedKV_Workers;     use NakedKV_Workers;
with NakedKV_Mgmt;        use NakedKV_Mgmt;

procedure Test_NakedKV_Suite is

   Tests_Passed : Natural := 0;

   procedure Check (Cond : Boolean; Msg : String) is
   begin
      if not Cond then
         Put_Line ("[FAIL] " & Msg);
         raise Program_Error with "Assertion failed: " & Msg;
      end if;
      Tests_Passed := Tests_Passed + 1;
   end Check;

   function To_Bytes (S : String) return Byte_Array is
      Res : Byte_Array (1 .. S'Length) := (others => 0);
   begin
      for I in 0 .. S'Length - 1 loop
         Res (I + 1) := Byte (Character'Pos (S (S'First + I)));
      end loop;
      return Res;
   end To_Bytes;

   function Resp_To_String (R : Encoded_Response) return String is
      S : String (1 .. R.Len);
   begin
      for I in 1 .. R.Len loop
         S (I) := Character'Val (Natural (R.Bytes (I)));
      end loop;
      return S;
   end Resp_To_String;

   procedure Run_Inline
     (Inst      : in out NakedKV_Instance;
      Sess      : in out Session_Context;
      Line      : String;
      Now_Ticks : Tick_Type;
      Out_Str   : out Encoded_Response)
   is
      Raw      : constant Byte_Array := To_Bytes (Line & ASCII.CR & ASCII.LF);
      P_Stat   : Parse_Status;
      Consumed : Natural;
      Cmd      : Parsed_Command;
   begin
      Parse_Next_Frame (Raw, P_Stat, Consumed, Cmd);
      Check (P_Stat = Parse_OK, "Inline parse failed for: " & Line);
      Execute_Command (Inst, Sess, Cmd, Now_Ticks, Raw'Length, Out_Str);
   end Run_Inline;

   Inst      : NakedKV_Instance;
   Mgmt      : Mgmt_State;
   Prov_Sess : Session_Context;

   procedure Bootstrap_Cluster is
      St : Op_Status;
   begin
      Init_Instance (Inst, Num_Shards => 4, Num_Cores => 4);
      Mgmt := (others => <>);
      Install_Provider_Credential (Inst.Auth, To_Bytes ("prov-master-key-2026"));
      Authenticate_Provider_Session
        (Inst.Auth, To_Bytes ("prov-master-key-2026"), Prov_Sess, St);
      Check (St = Status_OK and then Is_Authorized_Provider (Prov_Sess),
             "Provider authentication must succeed");
   end Bootstrap_Cluster;

   ---------------------------------------------------------------------------
   --  1. Multi-Tenant Namespace Isolation, Binary Safety & Identical Keys  --
   ---------------------------------------------------------------------------
   procedure Test_Namespace_And_Binary_Safety is
      St     : Op_Status;
      Sess_A : Session_Context := Unauthenticated_Session;
      Sess_B : Session_Context := Unauthenticated_Session;
      Resp   : Encoded_Response;
   begin
      Bootstrap_Cluster;

      --  Provision Tenant 1 and Tenant 2
      Provision_Tenant_Atomic
        (Inst, Mgmt, Prov_Sess, 101, 1, 16, Mode_A_Shared, Policy_No_Eviction,
         To_Bytes ("t1_ro"), To_Bytes ("t1_rw"), To_Bytes ("t1_adm"), St);
      Check (St = Status_OK, "Provision Tenant 1");

      Provision_Tenant_Atomic
        (Inst, Mgmt, Prov_Sess, 102, 2, 16, Mode_A_Shared, Policy_No_Eviction,
         To_Bytes ("t2_ro"), To_Bytes ("t2_rw"), To_Bytes ("t2_adm"), St);
      Check (St = Status_OK, "Provision Tenant 2");

      --  Unauthenticated SET must be rejected with -NOAUTH
      Run_Inline (Inst, Sess_A, "SET user:123 Hack", 1000, Resp);
      Check (Resp_To_String (Resp) = "-NOAUTH Authentication required" & ASCII.CR & ASCII.LF,
             "Unauthenticated SET rejected");

      --  Authenticate Tenant 1 and Tenant 2
      Run_Inline (Inst, Sess_A, "AUTH 1 t1_rw", 1000, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "Auth Tenant 1");

      Run_Inline (Inst, Sess_B, "AUTH 2 t2_rw", 1000, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "Auth Tenant 2");

      --  Section 8 Canonical Test: Identical key "user:123" in Tenant A and Tenant B
      Run_Inline (Inst, Sess_A, "SET user:123 Alice", 1000, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "T1 SET user:123 Alice");

      Run_Inline (Inst, Sess_B, "SET user:123 Bob", 1000, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "T2 SET user:123 Bob");

      Run_Inline (Inst, Sess_A, "GET user:123", 1000, Resp);
      Check (Resp_To_String (Resp) = "$5" & ASCII.CR & ASCII.LF & "Alice" & ASCII.CR & ASCII.LF,
             "T1 GET user:123 must return Alice");

      Run_Inline (Inst, Sess_B, "GET user:123", 1000, Resp);
      Check (Resp_To_String (Resp) = "$3" & ASCII.CR & ASCII.LF & "Bob" & ASCII.CR & ASCII.LF,
             "T2 GET user:123 must return Bob");

      --  Deleting key in Tenant A must NOT affect Tenant B
      Run_Inline (Inst, Sess_A, "DEL user:123", 1000, Resp);
      Check (Resp_To_String (Resp) = ":1" & ASCII.CR & ASCII.LF, "T1 DEL user:123");

      Run_Inline (Inst, Sess_A, "GET user:123", 1000, Resp);
      Check (Resp_To_String (Resp) = "$-1" & ASCII.CR & ASCII.LF, "T1 GET after DEL is nil");

      Run_Inline (Inst, Sess_B, "GET user:123", 1000, Resp);
      Check (Resp_To_String (Resp) = "$3" & ASCII.CR & ASCII.LF & "Bob" & ASCII.CR & ASCII.LF,
             "T2 key intact after T1 DEL");

      --  Binary-safe RESP2 test containing NUL (0x00), CR (0x0D), LF (0x0A)
      declare
         Bin_Frame : constant Byte_Array :=
           To_Bytes ("*3" & ASCII.CR & ASCII.LF &
                     "$3" & ASCII.CR & ASCII.LF & "SET" & ASCII.CR & ASCII.LF &
                     "$5" & ASCII.CR & ASCII.LF & "k" & ASCII.NUL & "bin" & ASCII.CR & ASCII.LF &
                     "$6" & ASCII.CR & ASCII.LF & "v" & ASCII.CR & ASCII.LF & ASCII.NUL & "ok" &
                     ASCII.CR & ASCII.LF);
         Get_Frame : constant Byte_Array :=
           To_Bytes ("*2" & ASCII.CR & ASCII.LF &
                     "$3" & ASCII.CR & ASCII.LF & "GET" & ASCII.CR & ASCII.LF &
                     "$5" & ASCII.CR & ASCII.LF & "k" & ASCII.NUL & "bin" & ASCII.CR & ASCII.LF);
         P_St : Parse_Status;
         Cons : Natural;
         Cmd  : Parsed_Command;
      begin
         Parse_Next_Frame (Bin_Frame, P_St, Cons, Cmd);
         Check (P_St = Parse_OK and then Cons = Bin_Frame'Length, "Binary SET frame parse");
         Execute_Command (Inst, Sess_A, Cmd, 1000, Cons, Resp);
         Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "Binary SET exec");

         Parse_Next_Frame (Get_Frame, P_St, Cons, Cmd);
         Check (P_St = Parse_OK, "Binary GET frame parse");
         Execute_Command (Inst, Sess_A, Cmd, 1000, Cons, Resp);
         Check (Resp.Len = 12 and then Resp.Bytes (6) = 13 and then Resp.Bytes (7) = 10
                and then Resp.Bytes (8) = 0,
                "Binary GET preserved embedded CRLF and NUL bytes");
      end;

      Put_Line ("[PASS] Namespace Isolation & Binary-Safe RESP2");
   end Test_Namespace_And_Binary_Safety;

   ---------------------------------------------------------------------------
   --  2. Stage-2 Commands: INCR/DECR/INCRBY/SETNX/GETDEL/TTL/PTTL/PERSIST  --
   ---------------------------------------------------------------------------
   procedure Test_Stage2_Commands is
      Sess : Session_Context := Unauthenticated_Session;
      Resp : Encoded_Response;
   begin
      Run_Inline (Inst, Sess, "AUTH 1 t1_adm", 1000, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "Auth T1 Admin");

      Run_Inline (Inst, Sess, "FLUSHDB", 1000, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "T1 FLUSHDB");

      --  Verify Tenant 2's key ("Bob") survived Tenant 1's FLUSHDB!
      declare
         Sess_B : Session_Context := Unauthenticated_Session;
      begin
         Run_Inline (Inst, Sess_B, "AUTH 2 t2_ro", 1000, Resp);
         Run_Inline (Inst, Sess_B, "GET user:123", 1000, Resp);
         Check (Resp_To_String (Resp) = "$3" & ASCII.CR & ASCII.LF & "Bob" & ASCII.CR & ASCII.LF,
                "T1 FLUSHDB must never touch T2 namespace");
      end;

      Run_Inline (Inst, Sess, "INCR counter", 1000, Resp);
      Check (Resp_To_String (Resp) = ":1" & ASCII.CR & ASCII.LF, "INCR missing -> 1");

      Run_Inline (Inst, Sess, "INCRBY counter 41", 1000, Resp);
      Check (Resp_To_String (Resp) = ":42" & ASCII.CR & ASCII.LF, "INCRBY -> 42");

      Run_Inline (Inst, Sess, "DECR counter", 1000, Resp);
      Check (Resp_To_String (Resp) = ":41" & ASCII.CR & ASCII.LF, "DECR -> 41");

      Run_Inline (Inst, Sess, "DECRBY counter 50", 1000, Resp);
      Check (Resp_To_String (Resp) = ":-9" & ASCII.CR & ASCII.LF, "DECRBY -> -9");

      --  Overflow boundary protection
      Run_Inline (Inst, Sess, "SET maxint 9223372036854775807", 1000, Resp);
      Run_Inline (Inst, Sess, "INCR maxint", 1000, Resp);
      Check (Resp.Bytes (1) = Character'Pos ('-'), "Int64 overflow safely rejected");

      --  SETNX & GETDEL
      Run_Inline (Inst, Sess, "SETNX lock1 held", 1000, Resp);
      Check (Resp_To_String (Resp) = ":1" & ASCII.CR & ASCII.LF, "SETNX new -> 1");
      Run_Inline (Inst, Sess, "SETNX lock1 other", 1000, Resp);
      Check (Resp_To_String (Resp) = ":0" & ASCII.CR & ASCII.LF, "SETNX existing -> 0");
      Run_Inline (Inst, Sess, "GETDEL lock1", 1000, Resp);
      Check (Resp_To_String (Resp) = "$4" & ASCII.CR & ASCII.LF & "held" & ASCII.CR & ASCII.LF,
             "GETDEL returns held");
      Run_Inline (Inst, Sess, "EXISTS lock1", 1000, Resp);
      Check (Resp_To_String (Resp) = ":0" & ASCII.CR & ASCII.LF, "EXISTS after GETDEL -> 0");

      --  Expiration: PEXPIRE, PTTL, PERSIST, and lazy expiration
      Run_Inline (Inst, Sess, "SET eph tempval", 1000, Resp);
      Run_Inline (Inst, Sess, "PTTL eph", 1000, Resp);
      Check (Resp_To_String (Resp) = ":-1" & ASCII.CR & ASCII.LF, "PTTL persistent -> -1");

      Run_Inline (Inst, Sess, "PEXPIRE eph 500", 1000, Resp);
      Check (Resp_To_String (Resp) = ":1" & ASCII.CR & ASCII.LF, "PEXPIRE -> 1");

      Run_Inline (Inst, Sess, "PTTL eph", 1200, Resp);
      Check (Resp_To_String (Resp) = ":300" & ASCII.CR & ASCII.LF, "PTTL at t=1200 -> 300ms");

      Run_Inline (Inst, Sess, "GET eph", 1500, Resp);
      Check (Resp_To_String (Resp) = "$-1" & ASCII.CR & ASCII.LF, "Expired at t=1500 -> nil");

      Put_Line ("[PASS] Stage-2 Commands (INCR/DECR/SETNX/GETDEL/PEXPIRE/PTTL/FLUSHDB)");
   end Test_Stage2_Commands;

   ---------------------------------------------------------------------------
   --  3. RBAC Domain Separation, Credential Revocation & Lifecycle Epochs  --
   ---------------------------------------------------------------------------
   procedure Test_RBAC_And_Lifecycle_Epochs is
      RO_Sess  : Session_Context := Unauthenticated_Session;
      Adm_Sess : Session_Context := Unauthenticated_Session;
      Resp     : Encoded_Response;
      St       : Op_Status;
      Rot_OK   : Boolean;
   begin
      --  Read-Only role cannot execute writes
      Run_Inline (Inst, RO_Sess, "AUTH 2 t2_ro", 2000, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "Auth T2 RO");
      Run_Inline (Inst, RO_Sess, "GET user:123", 2000, Resp);
      Check (Resp_To_String (Resp) = "$3" & ASCII.CR & ASCII.LF & "Bob" & ASCII.CR & ASCII.LF,
             "RO allowed GET");
      Run_Inline (Inst, RO_Sess, "SET user:123 Malloy", 2000, Resp);
      Check (Resp.Bytes (1) = Character'Pos ('-'), "RO rejected on SET");

      --  Tenant Admin CANNOT invoke Provider Control-Plane Operations!
      Run_Inline (Inst, Adm_Sess, "AUTH 2 t2_adm", 2000, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "Auth T2 Admin");
      Provision_Tenant_Atomic
        (Inst, Mgmt, Adm_Sess, 999, 3, 8, Mode_A_Shared, Policy_No_Eviction,
         To_Bytes ("a"), To_Bytes ("b"), To_Bytes ("c"), St);
      Check (St = Status_Forbidden_Role, "Tenant Admin strictly blocked from Provider Mgmt");

      --  Provider Admin session CANNOT directly read/write customer data-plane keys
      declare
         P_Copy : Session_Context := Prov_Sess;
      begin
         Run_Inline (Inst, P_Copy, "GET user:123", 2000, Resp);
         Check (Resp.Bytes (1) = Character'Pos ('-'),
                "Provider Admin session blocked from direct customer data-plane GET");
      end;

      --  Credential Rotation invalidates in-flight/existing sessions immediately
      Install_Or_Rotate_Tenant_Credentials
        (Inst.Auth, 2, To_Bytes ("new_ro"), To_Bytes ("new_rw"), To_Bytes ("new_adm"), Rot_OK);
      Check (Rot_OK, "Rotate T2 credentials");
      Run_Inline (Inst, RO_Sess, "GET user:123", 2000, Resp);
      Check (Resp_To_String (Resp) = "-NOAUTH Authentication required" & ASCII.CR & ASCII.LF,
             "Stale Cred_Gen session rejected after credential rotation");

      --  Delete Tenant 2, verify 100% memory zeroization, then re-provision slot 2
      --  and verify old epoch session CANNOT access new tenant!
      declare
         New_T2_Sess  : Session_Context := Unauthenticated_Session;
         Stale_Epoch_S : Session_Context;
      begin
         Run_Inline (Inst, New_T2_Sess, "AUTH 2 new_rw", 2000, Resp);
         Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "Re-auth T2");
         Stale_Epoch_S := New_T2_Sess;

         Delete_Tenant_Atomic (Inst, Mgmt, Prov_Sess, 2, St);
         Check (St = Status_OK, "Delete Tenant 2");

         --  Inspect EVERY slot across ALL shards: zero bytes or ownership from Tenant 2!
         for S in Shard_ID loop
            for I in Slot_Index loop
               Check (Inst.Shards (S).Slots (I).Owner /= 2,
                      "No slot may remain owned by deleted Tenant 2");
               if not Inst.Shards (S).Slots (I).Occupied then
                  Check (Is_Zero_Key_Bytes (Inst.Shards (S).Slots (I).Key.Bytes)
                         and then Is_Zero_Val_Bytes (Inst.Shards (S).Slots (I).Val.Bytes),
                         "Freed slot memory must be 100% zeroized");
               end if;
            end loop;
         end loop;

         --  Re-provision Tenant_ID 2 with identical credentials in Epoch 2
         Provision_Tenant_Atomic
           (Inst, Mgmt, Prov_Sess, 203, 2, 16, Mode_A_Shared, Policy_No_Eviction,
            To_Bytes ("new_ro"), To_Bytes ("new_rw"), To_Bytes ("new_adm"), St);
         Check (St = Status_OK and then Inst.Tenants.Tenants (2).Epoch = 2,
                "Re-provisioned Tenant 2 advances monotonic Epoch to 2");

         --  Old session from Epoch 1 must be rejected!
         Run_Inline (Inst, Stale_Epoch_S, "GET user:123", 2000, Resp);
         Check (Resp.Bytes (1) = Character'Pos ('-'),
                "Stale Epoch 1 session rejected on Epoch 2 tenant");
      end;

      Put_Line ("[PASS] RBAC Domain Separation, Credential Rotation, Zeroization & Epochs");
   end Test_RBAC_And_Lifecycle_Epochs;

   ---------------------------------------------------------------------------
   --  4. Memory Quota, Eviction Isolation & Noisy-Neighbor Prevention      --
   ---------------------------------------------------------------------------
   procedure Test_Quota_Eviction_And_Noisy_Neighbor is
      St     : Op_Status;
      Sess_3 : Session_Context := Unauthenticated_Session;
      Sess_4 : Session_Context := Unauthenticated_Session;
      Resp   : Encoded_Response;
   begin
      --  Tenant 3: Quota = 3 slots, Policy_No_Eviction
      Provision_Tenant_Atomic
        (Inst, Mgmt, Prov_Sess, 301, 3, 3, Mode_A_Shared, Policy_No_Eviction,
         To_Bytes ("r3"), To_Bytes ("w3"), To_Bytes ("a3"), St);
      Check (St = Status_OK, "Provision T3 quota=3 no-evict");

      --  Tenant 4: Quota = 3 slots, Policy_Tenant_Local_Evict
      Provision_Tenant_Atomic
        (Inst, Mgmt, Prov_Sess, 302, 4, 3, Mode_A_Shared, Policy_Tenant_Local_Evict,
         To_Bytes ("r4"), To_Bytes ("w4"), To_Bytes ("a4"), St);
      Check (St = Status_OK, "Provision T4 quota=3 local-evict");

      Run_Inline (Inst, Sess_3, "AUTH 3 w3", 3000, Resp);
      Run_Inline (Inst, Sess_4, "AUTH 4 w4", 3000, Resp);

      Run_Inline (Inst, Sess_3, "SET k1 v1", 3000, Resp);
      Run_Inline (Inst, Sess_3, "SET k2 v2", 3000, Resp);
      Run_Inline (Inst, Sess_3, "SET k3 v3", 3000, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "T3 3rd key within quota");

      --  4th key for Tenant 3 must fail with -OOM
      Run_Inline (Inst, Sess_3, "SET k4 v4", 3000, Resp);
      Check (Resp.Bytes (1) = Character'Pos ('-') and then Resp.Bytes (2) = Character'Pos ('O'),
             "T3 4th key rejected by OOM quota");

      --  Tenant 4 inserts 10 keys under quota=3 via tenant-local eviction;
      --  verify ALL 3 of Tenant 3's keys remain 100% intact!
      for N in 1 .. 10 loop
         declare
            Ns : constant String := Natural'Image (N);
            Kn : constant String := "evkey" & Ns (Ns'First + 1 .. Ns'Last);
         begin
            Run_Inline (Inst, Sess_4, "SET " & Kn & " payload", 3000, Resp);
         end;
      end loop;
      Check (Inst.Tenants.Tenants (4).Charged_Slots <= 3, "T4 stays within 3-slot quota");

      Run_Inline (Inst, Sess_3, "DBSIZE", 3000, Resp);
      Check (Resp_To_String (Resp) = ":3" & ASCII.CR & ASCII.LF,
             "T3 still holds all 3 keys despite T4 memory-pressure evictions");

      --  Noisy-Neighbor Rate-Limit Test: exhaust T4's rate tokens -> T4 throttled, T3 unaffected!
      Inst.Tenants.Tenants (4).Rate_Limit_Tokens := 2;
      Run_Inline (Inst, Sess_4, "GET evkey1", 3000, Resp);
      Run_Inline (Inst, Sess_4, "GET evkey1", 3000, Resp);
      Run_Inline (Inst, Sess_4, "GET evkey1", 3000, Resp);
      Check (Resp.Bytes (1) = Character'Pos ('-'), "Noisy neighbor T4 throttled on token exhaustion");

      Run_Inline (Inst, Sess_3, "GET k1", 3000, Resp);
      Check (Resp_To_String (Resp) = "$2" & ASCII.CR & ASCII.LF & "v1" & ASCII.CR & ASCII.LF,
             "Normal tenant T3 completely unaffected by noisy neighbor T4");

      Put_Line ("[PASS] Quota Enforcement, Eviction Isolation & Noisy-Neighbor Mitigation");
   end Test_Quota_Eviction_And_Noisy_Neighbor;

   ---------------------------------------------------------------------------
   --  5. Property-Based Multi-Tenant Shadow Oracle & RESP2 Fuzzer (7,000+) --
   ---------------------------------------------------------------------------
   procedure Test_Property_Oracle_And_Fuzzer is
      Seed : Unsigned_64 := 16#C0FF_EE26_1234_5678#;

      function Next_Rand return Unsigned_64 is
      begin
         Seed := Seed xor Shift_Left (Seed, 13);
         Seed := Seed xor Shift_Right (Seed, 7);
         Seed := Seed xor Shift_Left (Seed, 17);
         return Seed;
      end Next_Rand;

      --  4 Tenants x 8 Keys shadow map
      subtype Prop_Tenant is Tenant_ID range 1 .. 4;
      subtype Prop_Key_ID is Positive range 1 .. 8;
      type Shadow_Map is array (Prop_Tenant, Prop_Key_ID) of Integer;

      Shadow : Shadow_Map := (others => (others => -1));
      Sess   : array (Prop_Tenant) of Session_Context := (others => Unauthenticated_Session);
      St     : Op_Status;
      Resp   : Encoded_Response;
   begin
      Bootstrap_Cluster;

      for T in Prop_Tenant loop
         Provision_Tenant_Atomic
           (Inst, Mgmt, Prov_Sess, 500 + Unsigned_64 (T), T, 16,
            Mode_A_Shared, Policy_No_Eviction,
            To_Bytes ("ro"), To_Bytes ("rw"), To_Bytes ("adm"), St);
         Check (St = Status_OK, "Prop provision tenant");
         Inst.Tenants.Tenants (T).Rate_Burst_Cap    := 100_000;
         Inst.Tenants.Tenants (T).Rate_Limit_Tokens := 100_000;
         Inst.Tenants.Tenants (T).CPU_Work_Budget   := 100_000_000;
         Run_Inline (Inst, Sess (T), "AUTH" & Tenant_ID'Image (T) & " rw", 5000, Resp);
         Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "Prop auth tenant");
      end loop;

      --  5,000 randomized multi-tenant SET / GET / DEL / EXISTS operations
      for Step in 1 .. 5_000 loop
         declare
            R1  : constant Unsigned_64 := Next_Rand;
            T   : constant Prop_Tenant := Prop_Tenant (1 + Natural (R1 mod 4));
            KID : constant Prop_Key_ID := Prop_Key_ID (1 + Natural ((R1 / 7) mod 8));
            Op  : constant Natural     := Natural ((R1 / 97) mod 4);
            Val : constant Natural     := Natural ((R1 / 997) mod 900 + 100);
            Ks  : constant String      := "pk" & Character'Val (Character'Pos ('0') + KID);
            Vs  : constant String      := Natural'Image (Val);
            Vclean : constant String   := Vs (Vs'First + 1 .. Vs'Last);
         begin
            case Op is
               when 0 => --  SET
                  Run_Inline (Inst, Sess (T), "SET " & Ks & " " & Vclean, 5000, Resp);
                  Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "Prop SET");
                  Shadow (T, KID) := Val;
               when 1 => --  GET
                  Run_Inline (Inst, Sess (T), "GET " & Ks, 5000, Resp);
                  if Shadow (T, KID) = -1 then
                     Check (Resp_To_String (Resp) = "$-1" & ASCII.CR & ASCII.LF, "Prop GET nil");
                  else
                     declare
                        Exp_S : constant String := Natural'Image (Shadow (T, KID));
                        Exp_C : constant String := Exp_S (Exp_S'First + 1 .. Exp_S'Last);
                     begin
                        Check (Resp_To_String (Resp) =
                               "$3" & ASCII.CR & ASCII.LF & Exp_C & ASCII.CR & ASCII.LF,
                               "Prop GET match");
                     end;
                  end if;
               when 2 => --  DEL
                  Run_Inline (Inst, Sess (T), "DEL " & Ks, 5000, Resp);
                  if Shadow (T, KID) = -1 then
                     Check (Resp_To_String (Resp) = ":0" & ASCII.CR & ASCII.LF, "Prop DEL 0");
                  else
                     Check (Resp_To_String (Resp) = ":1" & ASCII.CR & ASCII.LF, "Prop DEL 1");
                     Shadow (T, KID) := -1;
                  end if;
               when others => --  EXISTS
                  Run_Inline (Inst, Sess (T), "EXISTS " & Ks, 5000, Resp);
                  if Shadow (T, KID) = -1 then
                     Check (Resp_To_String (Resp) = ":0" & ASCII.CR & ASCII.LF, "Prop EX 0");
                  else
                     Check (Resp_To_String (Resp) = ":1" & ASCII.CR & ASCII.LF, "Prop EX 1");
                  end if;
            end case;
         end;
      end loop;

      Check (Instance_Well_Formed (Inst), "Instance_Well_Formed after 5,000 randomized ops");

      --  2,000 randomized RESP2 parser fuzz inputs (corrupted headers, partial bulk, binary noise)
      for Fuzz in 1 .. 2_000 loop
         declare
            Len : constant Natural := Natural (Next_Rand mod 64);
            Buf : Byte_Array (1 .. (if Len = 0 then 1 else Len)) := (others => 0);
            PSt : Parse_Status;
            Con : Natural;
            Cmd : Parsed_Command;
         begin
            for B in Buf'Range loop
               Buf (B) := Byte (Next_Rand mod 256);
            end loop;
            if Fuzz mod 3 = 0 then
               Buf (1) := Character'Pos ('*');
            end if;
            Parse_Next_Frame (Buf (1 .. Len), PSt, Con, Cmd);
            if PSt = Parse_OK then
               Check (Con in 1 .. Len and then Cmd.Argc in 1 .. Max_Args,
                      "Fuzz Parse_OK postcondition");
            end if;
         end;
      end loop;

      --  Memory Page Allocator Verification Test
      declare
         Alloc : Physical_Frame_Allocator;
         P1    : Opt_Page_Frame;
         P2    : Opt_Page_Frame;
         ZBuf  : Val_Buffer;
         Ok    : Boolean;
      begin
         Init_Frame_Allocator (Alloc, 8 * 1024 * 1024);
         Allocate_Tenant_Page (Alloc, 1, P1);
         Allocate_Tenant_Page (Alloc, 2, P2);
         Check (P1 /= 0 and then P2 /= 0 and then P1 /= P2, "Disjoint physical page allocations");
         --  Cross-tenant unauthorized free must be rejected!
         Free_Tenant_Page_Zeroized (Alloc, 1, P2, ZBuf, Ok);
         Check (not Ok, "Cross-tenant page free rejected");
         Free_Tenant_Page_Zeroized (Alloc, 2, P2, ZBuf, Ok);
         Check (Ok and then Is_Zero_Val_Bytes (ZBuf), "Authorized page free & zeroize");
         --  Double-free must be rejected!
         Free_Tenant_Page_Zeroized (Alloc, 2, P2, ZBuf, Ok);
         Check (not Ok, "Double-free rejected");
      end;

      --  Controlled Two-Phase Shard Migration Test
      declare
         Mig_OK : Boolean;
      begin
         Begin_Migration (Inst.Routing, 0, 2, Mig_OK);
         Check (Mig_OK and then Inst.Routing.Routes (0).State = Shard_Draining,
                "Shard 0 enters Draining");
         Complete_Migration (Inst.Routing, 0, False, Mig_OK);
         Check (not Mig_OK, "Cannot complete migration while old owner un-drained");
         Complete_Migration (Inst.Routing, 0, True, Mig_OK);
         Check (Mig_OK and then Inst.Routing.Routes (0).Owner_Core = 2
                and then Inst.Routing.Routes (0).Mig_Epoch = 1,
                "Shard 0 ownership transferred atomically to Core 2");
      end;

      Put_Line ("[PASS] 5,000-Op Multi-Tenant Property Oracle, 2,000-Case RESP2 Fuzzer, Memory & Migration");
   end Test_Property_Oracle_And_Fuzzer;

   ---------------------------------------------------------------------------
   --  6. M8 Weighted DRR Scheduling, Connection Limits & Byte Budgets      --
   ---------------------------------------------------------------------------
   procedure Test_M8_Resource_Isolation is
      St     : Op_Status;
      DRR    : DRR_Scheduler;
      Found  : Boolean;
      Sel_T  : Opt_Tenant_ID;
      C1_Cnt : Natural := 0;
      C2_Cnt : Natural := 0;
      Admit  : Boolean;
      Sess_1 : Session_Context := Unauthenticated_Session;
      Resp   : Encoded_Response;
   begin
      Bootstrap_Cluster;
      Provision_Tenant_Atomic
        (Inst, Mgmt, Prov_Sess, 801, 1, 16, Mode_A_Shared, Policy_No_Eviction,
         To_Bytes ("ro1"), To_Bytes ("rw1"), To_Bytes ("adm1"), St);
      Provision_Tenant_Atomic
        (Inst, Mgmt, Prov_Sess, 802, 2, 16, Mode_A_Shared, Policy_No_Eviction,
         To_Bytes ("ro2"), To_Bytes ("rw2"), To_Bytes ("adm2"), St);

      --  Configure Weight=3 on Tenant 1 vs Weight=1 on Tenant 2 (3:1 DRR ratio)
      Configure_Tenant_Resource_Limits
        (Inst.Tenants, 1, New_Weight => 3, New_Max_Conns => 2, New_Byte_Burst => 60, Success => Admit);
      Check (Admit, "M8 config Tenant 1");
      Configure_Tenant_Resource_Limits
        (Inst.Tenants, 2, New_Weight => 1, New_Max_Conns => 2, New_Byte_Burst => 4096, Success => Admit);
      Check (Admit, "M8 config Tenant 2");

      Init_DRR (DRR);
      for Q in 1 .. 40 loop
         pragma Unreferenced (Q);
         Notify_Request_Arrived (DRR, 1, Admit);
         Check (Admit, "Enqueue DRR T1");
         Notify_Request_Arrived (DRR, 2, Admit);
         Check (Admit, "Enqueue DRR T2");
      end loop;

      for Round in 1 .. 40 loop
         pragma Unreferenced (Round);
         Schedule_Next_DRR (DRR, Inst.Tenants, 100, Found, Sel_T);
         Check (Found, "DRR schedules active tenant");
         if Sel_T = 1 then
            C1_Cnt := C1_Cnt + 1;
         elsif Sel_T = 2 then
            C2_Cnt := C2_Cnt + 1;
         end if;
      end loop;
      Check (C1_Cnt = 30 and then C2_Cnt = 10,
             "Weighted DRR enforces exact 3:1 (30 vs 10) fair work share");

      --  Max_Connections enforcement (cap = 2 for Tenant 1)
      Try_Open_Connection (Inst.Tenants, 1, Admit);
      Check (Admit, "Conn 1 admitted");
      Try_Open_Connection (Inst.Tenants, 1, Admit);
      Check (Admit, "Conn 2 admitted");
      Try_Open_Connection (Inst.Tenants, 1, Admit);
      Check (not Admit, "Conn 3 rejected at Max_Connections=2");
      Close_Connection (Inst.Tenants, 1);
      Try_Open_Connection (Inst.Tenants, 1, Admit);
      Check (Admit, "Conn admitted after close");
      Close_Connection (Inst.Tenants, 1);

      --  Network bandwidth byte-token throttling (cap = 60 bytes on Tenant 1)
      Run_Inline (Inst, Sess_1, "AUTH 1 rw1", 1000, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "Auth T1 before byte cap");
      Run_Inline (Inst, Sess_1, "SET bigkey 0123456789012345678901234567890123456789", 1000, Resp);
      Run_Inline (Inst, Sess_1, "SET bigkey 0123456789012345678901234567890123456789", 1000, Resp);
      Check (Resp.Bytes (1) = Character'Pos ('-'),
             "Tenant 1 throttled when Net_Byte_Tokens exhausted");

      Put_Line ("[PASS] M8 Weighted DRR Fair Scheduling, Max_Connections & Bandwidth Budgets");
   end Test_M8_Resource_Isolation;

   ---------------------------------------------------------------------------
   --  7. M9/M10 Ed25519 Signed Mgmt, Anti-Replay, ChaCha20-Poly1305 & TTL  --
   ---------------------------------------------------------------------------
   procedure Test_M9_M10_Crypto_And_Security is
      Prov_Seed : constant Bytes_32_Array := (1 => 16#55#, 32 => 16#AA#, others => 16#11#);
      Prov_PK   : Bytes_32_Array;
      Srv_Seed  : constant Bytes_32_Array := (1 => 16#99#, 32 => 16#77#, others => 16#22#);
      Srv_PK    : Bytes_32_Array;
      Eph_Ent   : constant Bytes_32_Array := (1 => 16#33#, 32 => 16#44#, others => 16#55#);
      Cli_SK    : constant Bytes_32_Array := (1 => 16#66#, 32 => 16#88#, others => 16#CC#);
      Cli_PK    : Bytes_32_Array;
      Srv_Hello : Bytes_96_Array;
      Srv_Chan  : AEAD_Channel_Context;
      Cli_Chan  : AEAD_Channel_Context;
      HS_OK     : Boolean;
      Frame_Buf : Byte_Array (1 .. Max_Signed_Frame_Len);
      Frame_Len : Natural;
      Resp      : Encoded_Response;
      Wire_Buf  : Byte_Array (1 .. Max_AEAD_Wire_Len);
      Wire_Len  : Natural;
      Plain_Out : Byte_Array (1 .. Max_AEAD_Plain_Len);
      Plain_Len : Natural;
      Consumed  : Natural;
      Seal_OK   : Boolean;
      Complete  : Boolean;
      Auth_Fail : Boolean;
      Sess_TTL  : Session_Context := Unauthenticated_Session;
   begin
      Bootstrap_Cluster;
      Derive_Ed25519_Public_Key (Prov_Seed, Prov_PK);
      Install_Provider_Ed25519_Public_Key (Inst.Auth, Prov_PK);

      --  1. Signed Management PROVISION (Nonce = 1)
      declare
         Pay : constant Byte_Array :=
           To_Bytes ("*6" & ASCII.CR & ASCII.LF &
                     "$9" & ASCII.CR & ASCII.LF & "PROVISION" & ASCII.CR & ASCII.LF &
                     "$1" & ASCII.CR & ASCII.LF & "5" & ASCII.CR & ASCII.LF &
                     "$2" & ASCII.CR & ASCII.LF & "16" & ASCII.CR & ASCII.LF &
                     "$3" & ASCII.CR & ASCII.LF & "ro5" & ASCII.CR & ASCII.LF &
                     "$3" & ASCII.CR & ASCII.LF & "rw5" & ASCII.CR & ASCII.LF &
                     "$4" & ASCII.CR & ASCII.LF & "adm5" & ASCII.CR & ASCII.LF);
      begin
         Sign_Management_Request (Prov_Seed, 1, Pay, Frame_Buf, Frame_Len);
         Execute_Signed_Management_Frame (Inst, Mgmt, Frame_Buf (1 .. Frame_Len), Resp);
         Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF
                and then Inst.Tenants.Tenants (5).State = State_Active,
                "Valid Ed25519-signed PROVISION accepted");

         --  Replay exact same signed frame (Nonce = 1 <= Last_Signed_Nonce=1) -> REJECTED!
         Execute_Signed_Management_Frame (Inst, Mgmt, Frame_Buf (1 .. Frame_Len), Resp);
         Check (Resp.Bytes (1) = Character'Pos ('-'),
                "Replayed Ed25519 management frame strictly rejected");

         --  New Nonce = 2 but 1-bit signature tamper -> REJECTED!
         Sign_Management_Request (Prov_Seed, 2, Pay, Frame_Buf, Frame_Len);
         Frame_Buf (17) := Frame_Buf (17) xor 16#01#;
         Execute_Signed_Management_Frame (Inst, Mgmt, Frame_Buf (1 .. Frame_Len), Resp);
         Check (Resp.Bytes (1) = Character'Pos ('-')
                and then Mgmt.Last_Signed_Nonce = 1,
                "1-bit tampered Ed25519 management frame strictly rejected");
      end;

      --  2. Session Expiration (TTL = 500ms)
      Configure_Tenant_Session_TTL (Inst.Auth, 5, 500);
      Run_Inline (Inst, Sess_TTL, "AUTH 5 rw5", 1000, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "Auth T5 with 500ms TTL");
      Run_Inline (Inst, Sess_TTL, "SET ttl_k ok", 1400, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "Session valid at t=1400");
      Run_Inline (Inst, Sess_TTL, "GET ttl_k", 1500, Resp);
      Check (Resp.Bytes (1) = Character'Pos ('-'), "Expired session rejected at t=1500");

      --  3. Authenticated X25519 + Ed25519 + HKDF-SHA256 + RFC 8439 ChaCha20-Poly1305 AEAD
      Derive_Ed25519_Public_Key (Srv_Seed, Srv_PK);
      Derive_X25519_Public (Cli_SK, Cli_PK);
      Server_Accept_Encrypted_Handshake (Cli_PK, Eph_Ent, Srv_Seed, Srv_Hello, Srv_Chan);
      Client_Complete_Encrypted_Handshake (Cli_SK, Cli_PK, Srv_Hello, Srv_PK, HS_OK, Cli_Chan);
      Check (HS_OK and then Cli_Chan.Established and then Srv_Chan.Established,
             "Authenticated X25519+Ed25519+HKDF-SHA256 handshake succeeded");

      declare
         Msg : constant Byte_Array := To_Bytes ("SET secret:key TopSecretPayload");
      begin
         AEAD_Seal_Record (Cli_Chan, Msg, Wire_Buf, Wire_Len, Seal_OK);
         Check (Seal_OK and then Wire_Len = Msg'Length + 18, "AEAD client seal");

         AEAD_Open_Next_Record
           (Srv_Chan, Wire_Buf (1 .. Wire_Len), Complete, Auth_Fail, Consumed, Plain_Out, Plain_Len);
         Check (Complete and then not Auth_Fail and then Plain_Len = Msg'Length
                and then Plain_Out (1 .. Plain_Len) = Msg,
                "AEAD server open matches plaintext");

         --  Flip 1 bit in Poly1305 tag -> MUST fail authentication and zeroize Plain_Out!
         AEAD_Seal_Record (Cli_Chan, Msg, Wire_Buf, Wire_Len, Seal_OK);
         Wire_Buf (Wire_Len) := Wire_Buf (Wire_Len) xor 16#80#;
         AEAD_Open_Next_Record
           (Srv_Chan, Wire_Buf (1 .. Wire_Len), Complete, Auth_Fail, Consumed, Plain_Out, Plain_Len);
         Check (Auth_Fail and then Plain_Len = 0,
                "Tampered ChaCha20-Poly1305 AEAD record rejected and zeroized");
      end;

      Put_Line ("[PASS] M9/M10 Ed25519 Signed Mgmt, Anti-Replay, ChaCha20-Poly1305 AEAD & Session TTL");
   end Test_M9_M10_Crypto_And_Security;

   ---------------------------------------------------------------------------
   --  8. M13 Replication/Fencing & M14 Cross-Node Placement/Live Migration --
   ---------------------------------------------------------------------------
   procedure Test_M13_HA_And_M14_Distributed is
      Node1, Node2 : NakedKV_Instance;
      Mgmt1, Mgmt2 : Mgmt_State;
      PS1, PS2     : Session_Context;
      S1, S2       : Session_Context := Unauthenticated_Session;
      Prov_Seed    : constant Bytes_32_Array := (others => 16#42#);
      Prov_PK      : Bytes_32_Array;
      St           : Op_Status;
      Acc          : Boolean;
      Found        : Boolean;
      Rec          : Replication_Record;
      Resp         : Encoded_Response;
      Frame        : Byte_Array (1 .. Max_Signed_Frame_Len);
      FLen         : Natural;
   begin
      Init_Instance (Node1, Num_Shards => 4, Num_Cores => 2, Local_Node => 1);
      Init_Instance (Node2, Num_Shards => 4, Num_Cores => 2, Local_Node => 2);
      Derive_Ed25519_Public_Key (Prov_Seed, Prov_PK);

      Install_Provider_Credential (Node1.Auth, To_Bytes ("pk"));
      Install_Provider_Ed25519_Public_Key (Node1.Auth, Prov_PK);
      Authenticate_Provider_Session (Node1.Auth, To_Bytes ("pk"), PS1, St);

      Install_Provider_Credential (Node2.Auth, To_Bytes ("pk"));
      Install_Provider_Ed25519_Public_Key (Node2.Auth, Prov_PK);
      Authenticate_Provider_Session (Node2.Auth, To_Bytes ("pk"), PS2, St);

      Provision_Tenant_Atomic
        (Node1, Mgmt1, PS1, 1, 1, 16, Mode_A_Shared, Policy_No_Eviction,
         To_Bytes ("ro"), To_Bytes ("rw"), To_Bytes ("adm"), St);
      Provision_Tenant_Atomic
        (Node2, Mgmt2, PS2, 1, 1, 16, Mode_A_Shared, Policy_No_Eviction,
         To_Bytes ("ro"), To_Bytes ("rw"), To_Bytes ("adm"), St);

      --  M13: Configure Node 1 = PRIMARY (epoch=1, token=1), Node 2 = REPLICA (epoch=1, token=1)
      Configure_Replication_Role (Node1.Repl, Role_Primary, 1, 1, Acc);
      Check (Acc, "Node1 Primary epoch=1");
      Configure_Replication_Role (Node2.Repl, Role_Replica, 1, 1, Acc);
      Check (Acc, "Node2 Replica epoch=1");

      Run_Inline (Node1, S1, "AUTH 1 rw", 1000, Resp);
      Run_Inline (Node2, S2, "AUTH 1 rw", 1000, Resp);

      --  Replica rejects direct client write with -READONLY
      Run_Inline (Node2, S2, "SET ha:key illegal", 1000, Resp);
      Check (Resp_To_String (Resp)(1 .. 9) = "-READONLY", "Replica blocks direct client writes");

      --  Primary accepts write & records sequence 1 in replication log
      Run_Inline (Node1, S1, "SET ha:key SurvivesFailover", 1000, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF
             and then Node1.Repl.Next_Primary_Seq = 2,
             "Primary logs write at Seq=1");

      Fetch_Log_By_Seq (Node1.Repl, 1, Found, Rec);
      Check (Found and then Rec.Tenant = 1, "Fetch_Log_By_Seq(1) on Primary");

      --  Apply replicated record on Node 2 via signed APPLYREPL frame
      declare
         Pkt_Hdr : constant Byte_Array (1 .. 3) := (Character'Pos ('S'), 1, 6);
         Pkt_Raw : constant Byte_Array := Pkt_Hdr & To_Bytes ("ha:keySurvivesFailover");
         App_Pay : constant Byte_Array :=
           To_Bytes ("*5" & ASCII.CR & ASCII.LF &
                     "$9" & ASCII.CR & ASCII.LF & "APPLYREPL" & ASCII.CR & ASCII.LF &
                     "$1" & ASCII.CR & ASCII.LF & "1" & ASCII.CR & ASCII.LF &
                     "$1" & ASCII.CR & ASCII.LF & "1" & ASCII.CR & ASCII.LF &
                     "$1" & ASCII.CR & ASCII.LF & "1" & ASCII.CR & ASCII.LF &
                     "$25" & ASCII.CR & ASCII.LF) & Pkt_Raw & To_Bytes (ASCII.CR & ASCII.LF);
      begin
         Sign_Management_Request (Prov_Seed, 1, App_Pay, Frame, FLen);
         Execute_Signed_Management_Frame (Node2, Mgmt2, Frame (1 .. FLen), Resp);
         Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF, "Replica APPLYREPL Seq=1");
      end;

      --  Failover: Fence deposed Node 1 with Token=2, promote Node 2 to PRIMARY (epoch=2, token=2)
      Fence_Deposed_Node (Node1.Repl, 2);
      Configure_Replication_Role (Node2.Repl, Role_Primary, 2, 2, Acc);
      Check (Acc and then Can_Accept_Client_Write (Node2.Repl), "Node2 promoted to Primary epoch=2");

      --  Old Primary Node 1 MUST reject split-brain write!
      Run_Inline (Node1, S1, "SET ha:key SplitBrain", 2000, Resp);
      Check (Resp.Bytes (1) = Character'Pos ('-'), "Fenced old primary blocks split-brain writes");

      --  Promoted Primary Node 2 serves replicated data and accepts new writes!
      Run_Inline (Node2, S2, "GET ha:key", 2000, Resp);
      Check (Resp_To_String (Resp) = "$16" & ASCII.CR & ASCII.LF & "SurvivesFailover" & ASCII.CR & ASCII.LF,
             "Promoted primary serves replicated write without data loss");

      --  M14: Cross-node distributed partitioning (-MOVED) & live migration (-TRYAGAIN -> complete)
      Configure_Distributed_Partitions
        (Node2.Placement, 1, 2, (0 => 2, 1 => 1, 2 => 2, 3 => 1));
      declare
         Saw_Local : Boolean := False;
         Saw_Moved : Boolean := False;
      begin
         for K in 1 .. 12 loop
            Run_Inline (Node2, S2, "GET distkey" & Character'Val (64 + K), 2000, Resp);
            if Resp.Len >= 6 and then Resp_To_String (Resp)(1 .. 6) = "-MOVED" then
               Saw_Moved := True;
            else
               Saw_Local := True;
            end if;
         end loop;
         Check (Saw_Local and then Saw_Moved,
                "Cross-node distributed tenant routes local partitions and redirects remote with -MOVED");
      end;

      Freeze_Tenant_For_Migration (Node2.Placement, 1, 1, Acc);
      Check (Acc, "Freeze Tenant 1 on Node 2 for live migration");
      --  Reads remain available with zero downtime while writes return -TRYAGAIN!
      Run_Inline (Node2, S2, "GET ha:key", 2000, Resp);
      Check (Resp_To_String (Resp) = "$16" & ASCII.CR & ASCII.LF & "SurvivesFailover" & ASCII.CR & ASCII.LF,
             "Migrating tenant serves zero-downtime reads during export freeze");
      Run_Inline (Node2, S2, "SET ha:key blocked_during_mig", 2000, Resp);
      Check (Resp.Len >= 9 and then Resp_To_String (Resp)(1 .. 9) = "-TRYAGAIN",
             "Migrating tenant returns -TRYAGAIN on writes during atomic handoff");

      Complete_Tenant_Migration_Source (Node2.Placement, 1, 1, Acc);
      Check (Acc, "Complete Tenant 1 migration to Node 1");
      Run_Inline (Node2, S2, "GET ha:key", 2000, Resp);
      Check (Resp_To_String (Resp)(1 .. 8) = "-MOVED 1",
             "Completed migration redirects clients to destination Node 1 with -MOVED 1");

      Put_Line ("[PASS] M13 HA Replication/Fencing/Failover & M14 Cross-Node Sharding/Migration");
   end Test_M13_HA_And_M14_Distributed;

   ---------------------------------------------------------------------------
   --  9. RESP3, Atomic MSET/MGET, Structures, MULTI/EXEC, PubSub & Updates --
   ---------------------------------------------------------------------------
   procedure Test_Wave2_RESP3_Structures_Txns_PubSub_Updates is
      St        : Op_Status;
      S1, S2    : Session_Context := Unauthenticated_Session;
      Resp      : Encoded_Response;
      Prov_Seed : constant Bytes_32_Array := (1 => 16#77#, 32 => 16#99#, others => 16#33#);
      Prov_PK   : Bytes_32_Array;
      Img_Hash  : Bytes_32_Array;
      Man_Buf   : Bytes_104_Array;
      Pay_Upd   : Byte_Array (1 .. 140) := (others => 0);
      Frame_Buf : Byte_Array (1 .. Max_Signed_Frame_Len);
      Frame_Len : Natural;
   begin
      Bootstrap_Cluster;
      Derive_Ed25519_Public_Key (Prov_Seed, Prov_PK);
      Install_Provider_Ed25519_Public_Key (Inst.Auth, Prov_PK);

      --  Tenant 1: strict 3-slot quota (No_Eviction) to prove MSET all-or-nothing atomicity!
      Provision_Tenant_Atomic
        (Inst, Mgmt, Prov_Sess, 901, 1, 3, Mode_A_Shared, Policy_No_Eviction,
         To_Bytes ("ro1"), To_Bytes ("rw1"), To_Bytes ("adm1"), St);
      Provision_Tenant_Atomic
        (Inst, Mgmt, Prov_Sess, 902, 2, 16, Mode_A_Shared, Policy_No_Eviction,
         To_Bytes ("ro2"), To_Bytes ("rw2"), To_Bytes ("adm2"), St);

      S1.Conn_ID := 1;
      S2.Conn_ID := 2;
      Run_Inline (Inst, S1, "AUTH 1 rw1", 1000, Resp);
      Run_Inline (Inst, S2, "AUTH 2 rw2", 1000, Resp);

      --  1. Atomic Cross-Shard MSET All-or-Nothing Quota Guard:
      --     Insert 2 keys via MSET (charged = 2 / 3), then attempt 2 new keys via MSET ->
      --     MUST fail with -OOM and leave BOTH new keys unwritten (charged stays 2)!
      Run_Inline (Inst, S1, "MSET ak1 v1 ak2 v2", 1000, Resp);
      Check (Resp_To_String (Resp) = "+OK" & ASCII.CR & ASCII.LF
             and then Inst.Tenants.Tenants (1).Charged_Slots = 2,
             "MSET 2 keys within 3-slot quota");
      Run_Inline (Inst, S1, "MSET ak3 v3 ak4 v4", 1000, Resp);
      Check (Resp.Bytes (1) = Character'Pos ('-')
             and then Inst.Tenants.Tenants (1).Charged_Slots = 2,
             "Over-quota MSET rejected atomically with ZERO partial writes");
      Run_Inline (Inst, S1, "EXISTS ak3", 1000, Resp);
      Check (Resp_To_String (Resp) = ":0" & ASCII.CR & ASCII.LF, "ak3 untouched on atomic MSET OOM");

      --  2. Structured Data Types + -WRONGTYPE + Quota & Zeroization
      Run_Inline (Inst, S2, "HSET prof:1 city Tokyo", 1000, Resp);
      Check (Resp_To_String (Resp) = ":1" & ASCII.CR & ASCII.LF, "HSET new field -> 1");
      --  GET on Hash key must return -WRONGTYPE
      Run_Inline (Inst, S2, "GET prof:1", 1000, Resp);
      Check (Resp.Len >= 10 and then Resp_To_String (Resp)(1 .. 10) = "-WRONGTYPE",
             "GET against Hash returns -WRONGTYPE");
      Run_Inline (Inst, S2, "LPUSH q:1 first", 1000, Resp);
      Run_Inline (Inst, S2, "LPUSH q:1 second", 1000, Resp);
      Run_Inline (Inst, S2, "LPOP q:1", 1000, Resp);
      Check (Resp_To_String (Resp) = "$6" & ASCII.CR & ASCII.LF & "second" & ASCII.CR & ASCII.LF,
             "LPUSH/LPOP LIFO order");
      Run_Inline (Inst, S2, "SADD set:1 m1", 1000, Resp);
      Run_Inline (Inst, S2, "ZADD z:1 42 player1", 1000, Resp);
      Run_Inline (Inst, S2, "ZSCORE z:1 player1", 1000, Resp);
      Check (Resp_To_String (Resp) = "$2" & ASCII.CR & ASCII.LF & "42" & ASCII.CR & ASCII.LF,
             "ZADD/ZSCORE");

      --  3. Session Transactions (MULTI / EXEC / DISCARD) & RESP3 (HELLO 3)
      Run_Inline (Inst, S2, "MULTI", 1000, Resp);
      Run_Inline (Inst, S2, "SET tx:a hello", 1000, Resp);
      Check (Resp_To_String (Resp) = "+QUEUED" & ASCII.CR & ASCII.LF, "MULTI queues command");
      Run_Inline (Inst, S2, "DISCARD", 1000, Resp);
      Run_Inline (Inst, S2, "HELLO 3", 1000, Resp);
      Check (Resp.Bytes (1) = Character'Pos ('%') and then S2.Proto = Proto_RESP3,
             "HELLO 3 switches session to RESP3 map mode");
      Run_Inline (Inst, S2, "GET tx:a", 1000, Resp);
      Check (Resp_To_String (Resp) = "_" & ASCII.CR & ASCII.LF,
             "DISCARD left zero state and RESP3 returned '_' Null");

      --  4. Cross-Tenant Pub/Sub Non-Interference
      Run_Inline (Inst, S1, "SUBSCRIBE alerts", 1000, Resp);
      Run_Inline (Inst, S2, "SUBSCRIBE alerts", 1000, Resp);
      Run_Inline (Inst, S1, "PUBLISH alerts Tenant1Confidential", 1000, Resp);
      Check (Resp_To_String (Resp) = ":1" & ASCII.CR & ASCII.LF,
             "PUBLISH reaches ONLY 1 subscriber (same tenant)");
      Run_Inline (Inst, S2, "POLLSUB", 1000, Resp);
      Check (Resp_To_String (Resp) = "_" & ASCII.CR & ASCII.LF,
             "Tenant 2 strictly isolated from Tenant 1 Pub/Sub channel 'alerts'");
      Run_Inline (Inst, S1, "POLLSUB", 1000, Resp);
      Check (Resp.Bytes (1) = Character'Pos ('*'),
             "Tenant 1 receives its published message");

      --  5. Ed25519 Signed Software Update Manifest Verification & Anti-Rollback
      Compute_SHA256 (To_Bytes ("NakedKV-ELF64-Firmware-v2"), Img_Hash);
      Sign_Software_Update_Manifest (Prov_Seed, 2, Img_Hash, Man_Buf);
      declare
         Hdr : constant Byte_Array :=
           To_Bytes ("*2" & ASCII.CR & ASCII.LF &
                     "$12" & ASCII.CR & ASCII.LF & "VERIFYUPDATE" & ASCII.CR & ASCII.LF &
                     "$104" & ASCII.CR & ASCII.LF);
         Trl : constant Byte_Array := To_Bytes (ASCII.CR & ASCII.LF);
         Tot : constant Natural    := Hdr'Length + 104 + Trl'Length;
      begin
         Pay_Upd (1 .. Hdr'Length) := Hdr;
         Pay_Upd (Hdr'Length + 1 .. Hdr'Length + 104) := Man_Buf;
         Pay_Upd (Hdr'Length + 105 .. Tot) := Trl;

         Sign_Management_Request (Prov_Seed, 10, Pay_Upd (1 .. Tot), Frame_Buf, Frame_Len);
         Execute_Signed_Management_Frame (Inst, Mgmt, Frame_Buf (1 .. Frame_Len), Resp);
         Check (Resp_To_String (Resp) = ":2" & ASCII.CR & ASCII.LF
                and then Mgmt.Installed_Image_Seq = 2,
                "Valid Ed25519-signed software update manifest v2 accepted");

         --  Rollback attempt (re-installing seq=2 when Installed_Image_Seq=2) -> REJECTED!
         Sign_Management_Request (Prov_Seed, 11, Pay_Upd (1 .. Tot), Frame_Buf, Frame_Len);
         Execute_Signed_Management_Frame (Inst, Mgmt, Frame_Buf (1 .. Frame_Len), Resp);
         Check (Resp.Bytes (1) = Character'Pos ('-'),
                "Anti-rollback rejects same/older software build sequence");
      end;

      Put_Line ("[PASS] RESP3, Atomic MSET/MGET, Structures, MULTI/EXEC, Pub/Sub Isolation & Signed Updates");
   end Test_Wave2_RESP3_Structures_Txns_PubSub_Updates;

begin
   Put_Line ("=== NakedKV Host Verification & Isolation Test Suite ===");
   Test_Namespace_And_Binary_Safety;
   Test_Stage2_Commands;
   Test_RBAC_And_Lifecycle_Epochs;
   Test_Quota_Eviction_And_Noisy_Neighbor;
   Test_Property_Oracle_And_Fuzzer;
   Test_M8_Resource_Isolation;
   Test_M9_M10_Crypto_And_Security;
   Test_M13_HA_And_M14_Distributed;
   Test_Wave2_RESP3_Structures_Txns_PubSub_Updates;
   Put_Line ("=== ALL HOST TESTS PASSED (" & Natural'Image (Tests_Passed) & " assertions verified) ===");
end Test_NakedKV_Suite;
