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
with NakedKV_RESP;      use NakedKV_RESP;
with NakedKV_Workers;   use NakedKV_Workers;
with NakedKV_Mgmt;      use NakedKV_Mgmt;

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

begin
   Put_Line ("=== NakedKV Host Verification & Isolation Test Suite ===");
   Test_Namespace_And_Binary_Safety;
   Test_Stage2_Commands;
   Test_RBAC_And_Lifecycle_Epochs;
   Test_Quota_Eviction_And_Noisy_Neighbor;
   Test_Property_Oracle_And_Fuzzer;
   Put_Line ("=== ALL HOST TESTS PASSED (" & Natural'Image (Tests_Passed) & " assertions verified) ===");
end Test_NakedKV_Suite;
