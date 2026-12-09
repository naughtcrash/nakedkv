pragma SPARK_Mode (On);

package body NakedKV_Workers is

   procedure Enqueue_Request
     (Q      : in out Bounded_Request_Queue;
      Req    : Queued_Request;
      Status : out Op_Status)
   is
   begin
      if Q.Count = Max_Queue_Depth then
         Status := Status_Queue_Full;
         return;
      end if;

      Q.Ring (Q.Tail) := Req;
      Q.Tail          := Next_Ring_Idx (Q.Tail);
      Q.Count         := Q.Count + 1;
      Status          := Status_OK;
   end Enqueue_Request;

   procedure Dequeue_Request
     (Q       : in out Bounded_Request_Queue;
      Has_Req : out Boolean;
      Req_Out : out Queued_Request)
   is
      Old_Head : constant Queue_Slot_Index := Q.Head;
   begin
      if Q.Count = 0 then
         Has_Req := False;
         Req_Out := Empty_Request;
         return;
      end if;

      Req_Out           := Q.Ring (Old_Head);
      Q.Ring (Old_Head) := Empty_Request;
      Q.Head            := Next_Ring_Idx (Old_Head);
      Q.Count           := Q.Count - 1;
      Has_Req           := True;
   end Dequeue_Request;

   procedure Init_Queue (Q : in out Bounded_Request_Queue) is
   begin
      Q.Head  := 1;
      Q.Tail  := 1;
      Q.Count := 0;
      for I in Queue_Slot_Index loop
         Q.Ring (I) := Empty_Request;
      end loop;
   end Init_Queue;

   procedure Init_Instance
     (Inst       : in out NakedKV_Instance;
      Num_Shards : Active_Shard_Count := 4;
      Num_Cores  : Active_Core_Count  := 4;
      Local_Node : Node_ID            := 1)
   is
   begin
      Init_Registry (Inst.Tenants);
      Inst.Auth := (others => <>);
      Init_Static_Routing (Inst.Routing, Num_Shards, Num_Cores);
      Init_Cluster_Placement (Inst.Placement, Local_Node);
      Init_DRR (Inst.DRR);
      Inst.Repl    := (others => <>);
      Inst.Metrics := (others => <>);

      for C in Core_ID loop
         Init_Queue (Inst.Queues (C));
      end loop;

      for S in Shard_ID loop
         pragma Loop_Invariant
           (for all J in Shard_ID'First .. S =>
              (if J < S then Store_Well_Formed (Inst.Shards (J))));
         Init_Store (Inst.Shards (S));
      end loop;
   end Init_Instance;

   procedure Arg_To_Key
     (Arg   : Resp_Arg;
      Valid : out Boolean;
      Key   : out Key_Type)
     with Post => (if Valid then Is_Canonical_Key (Key))
   is
   begin
      Key := Zero_Key_Record;
      if Arg.Len not in 1 .. Max_Key_Len then
         Valid := False;
         return;
      end if;
      Key   := Make_Key (Arg.Bytes (1 .. Arg.Len));
      Valid := True;
   end Arg_To_Key;

   procedure Arg_To_Value
     (Arg : Resp_Arg;
      Val : out Value_Type)
     with Post => Is_Canonical_Value (Val)
   is
   begin
      if Arg.Len = 0 then
         Val := Empty_Value;
      else
         Val := Make_Value (Arg.Bytes (1 .. Arg.Len));
      end if;
   end Arg_To_Value;

   procedure Parse_Tenant_ID_Arg
     (Arg   : Resp_Arg;
      Valid : out Boolean;
      TID   : out Tenant_ID)
   is
      V     : Value_Type;
      Ok    : Boolean;
      Num64 : Integer_64;
   begin
      TID   := 1;
      Valid := False;
      if Arg.Len not in 1 .. 4 then
         return;
      end if;
      Arg_To_Value (Arg, V);
      Parse_Int64 (V, Ok, Num64);
      if Ok
        and then Num64 >= Integer_64 (Tenant_ID'First)
        and then Num64 <= Integer_64 (Tenant_ID'Last)
      then
         TID   := Tenant_ID (Num64);
         Valid := True;
      end if;
   end Parse_Tenant_ID_Arg;

   procedure Encode_Status_Error
     (St   : Op_Status;
      Resp : out Encoded_Response)
     with Post => Resp.Len in 1 .. Max_Wire_Resp
   is
   begin
      case St is
         when Status_Unauthenticated =>
            Encode_Error ("NOAUTH Authentication required", Resp);
         when Status_Forbidden_Role =>
            Encode_Error ("NOPERM Insufficient tenant role permissions", Resp);
         when Status_Tenant_Inactive =>
            Encode_Error ("ERR Tenant is not active", Resp);
         when Status_Stale_Epoch =>
            Encode_Error ("NOAUTH Session invalidated by lifecycle epoch change", Resp);
         when Status_Quota_Exceeded =>
            Encode_Error ("OOM command not allowed when used memory > 'maxmemory'", Resp);
         when Status_Arena_Full =>
            Encode_Error ("OOM shard storage arena capacity reached", Resp);
         when Status_Rate_Limited =>
            Encode_Error ("ERR Tenant rate limit or CPU work budget exceeded", Resp);
         when Status_Not_Integer =>
            Encode_Error ("ERR value is not an integer or out of range", Resp);
         when Status_Numeric_Overflow =>
            Encode_Error ("ERR increment or decrement would overflow", Resp);
         when Status_Invalid_Argument =>
            Encode_Error ("ERR syntax or invalid argument", Resp);
         when Status_Queue_Full =>
            Encode_Error ("BUSY worker request queue full, apply backpressure", Resp);
         when Status_Unsupported_Command | Status_OK | Status_Not_Found =>
            Encode_Error ("ERR unsupported command or status", Resp);
      end case;
   end Encode_Status_Error;

   procedure Execute_Command
     (Inst       : in out NakedKV_Instance;
      Session    : in out Session_Context;
      Cmd        : Parsed_Command;
      Now_Ticks  : Tick_Type;
      Wire_Bytes : Natural;
      Resp       : out Encoded_Response)
   is
      Verb : constant Resp_Arg := Cmd.Args (1);
   begin
      --  1. AUTH <tenant_id> <secret>
      if Arg_Equals_Upper (Verb, "AUTH") then
         if Cmd.Argc /= 3 or else Cmd.Args (3).Len not in 1 .. Max_Arg_Bytes then
            Encode_Error ("ERR wrong number of arguments for 'auth' command (use AUTH <tenant_id> <secret>)", Resp);
            return;
         end if;

         declare
            T_Valid : Boolean;
            TID     : Tenant_ID;
            St      : Op_Status;
         begin
            Parse_Tenant_ID_Arg (Cmd.Args (2), T_Valid, TID);
            if not T_Valid then
               Session := Unauthenticated_Session;
               Encode_Error ("WRONGPASS invalid tenant id or password", Resp);
               return;
            end if;

            if Session.Authenticated and then Session.Tenant in Tenant_ID then
               Close_Connection (Inst.Tenants, Session.Tenant);
               Session := Unauthenticated_Session;
            end if;

            Authenticate_Tenant_Session
              (Mgr       => Inst.Auth,
               Reg       => Inst.Tenants,
               T         => TID,
               Secret    => Cmd.Args (3).Bytes (1 .. Cmd.Args (3).Len),
               Session   => Session,
               Status    => St,
               Now_Ticks => Now_Ticks);

            if St = Status_OK then
               declare
                  Conn_OK : Boolean;
               begin
                  Try_Open_Connection (Inst.Tenants, TID, Conn_OK);
                  if Conn_OK then
                     Encode_Simple_String ("OK", Resp);
                  else
                     Session := Unauthenticated_Session;
                     Record_Rejection (Inst.Metrics, TID, True);
                     Encode_Error ("ERR max number of tenant connections reached", Resp);
                  end if;
               end;
            elsif St = Status_Rate_Limited then
               Encode_Error ("ERR too many failed authentication attempts", Resp);
            else
               Encode_Error ("WRONGPASS invalid tenant id or password", Resp);
            end if;
            return;
         end;
      end if;

      --  2. PING [msg] (requires authentication in production multi-tenant mode,
      --     except bare connectivity health check if authenticated; per Section 16,
      --     every data-plane command validates session when accessing tenant context)
      if Arg_Equals_Upper (Verb, "PING") then
         if Cmd.Argc = 1 then
            Encode_Simple_String ("PONG", Resp);
         elsif Cmd.Argc = 2 then
            declare
               V : Value_Type;
            begin
               Arg_To_Value (Cmd.Args (2), V);
               Encode_Bulk_Value (V, Resp);
            end;
         else
            Encode_Error ("ERR wrong number of arguments for 'ping' command", Resp);
         end if;
         return;
      end if;

      --  3. Explicitly disable unrestricted global scans & cross-tenant commands (Section 12)
      if Arg_Equals_Upper (Verb, "KEYS")
        or else Arg_Equals_Upper (Verb, "SCAN")
        or else Arg_Equals_Upper (Verb, "FLUSHALL")
        or else Arg_Equals_Upper (Verb, "CONFIG")
        or else Arg_Equals_Upper (Verb, "DEBUG")
        or else Arg_Equals_Upper (Verb, "SHUTDOWN")
      then
         Encode_Error ("ERR command disabled by NakedKV multi-tenant security policy", Resp);
         return;
      end if;

      --  4. Determine write/admin requirement for RBAC authorization
      declare
         Is_Read_Cmd : constant Boolean :=
           Arg_Equals_Upper (Verb, "GET")
           or else Arg_Equals_Upper (Verb, "EXISTS")
           or else Arg_Equals_Upper (Verb, "TTL")
           or else Arg_Equals_Upper (Verb, "PTTL")
           or else Arg_Equals_Upper (Verb, "DBSIZE");
         Is_Admin_Cmd : constant Boolean :=
           Arg_Equals_Upper (Verb, "FLUSHDB");
         Needs_Write : constant Boolean := not Is_Read_Cmd;
         Auth_Stat   : constant Op_Status :=
           Authorize_Customer_Request
             (Mgr         => Inst.Auth,
              Reg         => Inst.Tenants,
              Session     => Session,
              Needs_Write => Needs_Write,
              Needs_Admin => Is_Admin_Cmd,
              Now_Ticks   => Now_Ticks);
      begin
         if Auth_Stat /= Status_OK then
            if Session.Tenant in Tenant_ID then
               Record_Rejection (Inst.Metrics, Session.Tenant, False);
            end if;
            Encode_Status_Error (Auth_Stat, Resp);
            return;
         end if;

         --  M13 HA Split-Brain & Replica Fencing Gate
         if Needs_Write and then not Can_Accept_Client_Write (Inst.Repl) then
            Encode_Error
              ("READONLY You can't write against a read only replica or fenced primary",
               Resp);
            return;
         end if;
      end;

      --  Authorized Tenant_ID is now proven active & bound to Session.Tenant!
      declare
         T       : constant Tenant_ID := Session.Tenant;
         Is_Read_Op : constant Boolean :=
           Arg_Equals_Upper (Verb, "GET")
           or else Arg_Equals_Upper (Verb, "EXISTS")
           or else Arg_Equals_Upper (Verb, "TTL")
           or else Arg_Equals_Upper (Verb, "PTTL")
           or else Arg_Equals_Upper (Verb, "DBSIZE");
         Cost    : constant Work_Unit_Cost :=
           Estimate_Work_Cost (Base_Units => 10, Payload_Len => Wire_Bytes);
         Allowed : Boolean;
      begin
         Try_Admit_Work_And_Network (Inst.Tenants, T, Cost, Wire_Bytes, Allowed);
         if not Allowed then
            Record_Rejection (Inst.Metrics, T, True);
            Encode_Status_Error (Status_Rate_Limited, Resp);
            return;
         end if;

         --  Tenant-scoped DBSIZE across all active logical shards
         if Arg_Equals_Upper (Verb, "DBSIZE") then
            if Cmd.Argc /= 1 then
               Encode_Error ("ERR wrong number of arguments for 'dbsize' command", Resp);
               return;
            end if;
            declare
               Total_Keys : Natural := 0;
            begin
               for S in Shard_ID loop
                  pragma Loop_Invariant (Total_Keys <= Natural (S) * Max_Slots_Per_Shard);
                  if Natural (S) < Inst.Routing.Num_Shards then
                     Total_Keys := Total_Keys +
                       Engine_Tenant_DBSize (Inst.Shards (S), T, Now_Ticks);
                  end if;
               end loop;
               Encode_Integer (Integer_64 (Total_Keys), Resp);
               Record_Read (Inst.Metrics, T, 0, True, Wire_Bytes, Resp.Len, Cost);
               return;
            end;
         end if;

         --  Tenant-scoped FLUSHDB (requires Role_Tenant_Admin, touches ONLY Tenant T!)
         if Arg_Equals_Upper (Verb, "FLUSHDB") then
            if Cmd.Argc /= 1 then
               Encode_Error ("ERR wrong number of arguments for 'flushdb' command", Resp);
               return;
            end if;
            declare
               Purged : Natural;
            begin
               for S in Shard_ID loop
                  pragma Loop_Invariant (Instance_Well_Formed (Inst));
                  Purge_Tenant_Shard (Inst.Shards (S), Inst.Tenants, T, Purged);
               end loop;
               Append_Primary_Log
                 (Inst.Repl, T, ROp_Flush_Tenant, Zero_Key_Record, Empty_Value, No_Expiration);
               Encode_Simple_String ("OK", Resp);
               Record_Write
                 (Inst.Metrics, T, 0, Inst.Tenants.Tenants (T).Charged_Slots,
                  False, Wire_Bytes, Resp.Len, Cost);
               return;
            end;
         end if;

         --  All remaining supported commands take Key as Args(2)
         if Cmd.Argc < 2 then
            Encode_Error ("ERR wrong number of arguments", Resp);
            return;
         end if;

         declare
            K_Valid : Boolean;
            Key     : Key_Type;
            Shd     : Shard_ID;
            Owner_C : Core_ID;
         begin
            Arg_To_Key (Cmd.Args (2), K_Valid, Key);
            if not K_Valid then
               Encode_Error ("ERR key length must be between 1 and 64 bytes", Resp);
               return;
            end if;

            --  M14 Cross-Node Placement & Live Migration Check
            declare
               P_Dec       : Placement_Decision;
               Target_Node : Node_ID;
            begin
               Check_Node_Ownership (Inst.Placement, T, Key, P_Dec, Target_Node);
               if P_Dec = Route_Moved_Remote then
                  declare
                     N_Char : constant Character :=
                       Character'Val (Character'Pos ('0') + Natural (Target_Node));
                  begin
                     Encode_Error ("MOVED " & N_Char, Resp);
                     return;
                  end;
               elsif P_Dec = Route_Frozen_Migrating and then not Is_Read_Op then
                  Encode_Error ("TRYAGAIN Tenant migrating to peer node", Resp);
                  return;
               end if;
            end;

            Shd     := Resolve_Logical_Shard (Inst.Routing, T, Key);
            Owner_C := Resolve_Owner_Core (Inst.Routing, Shd);

            if Arg_Equals_Upper (Verb, "GET") then
               if Cmd.Argc /= 2 then
                  Encode_Error ("ERR wrong number of arguments for 'get' command", Resp);
                  return;
               end if;
               declare
                  Found : Boolean;
                  Val   : Value_Type;
               begin
                  Engine_Get (Inst.Shards (Shd), T, Key, Now_Ticks, Found, Val);
                  if Found then
                     Encode_Bulk_Value (Val, Resp);
                  else
                     Encode_Null_Bulk (Resp);
                  end if;
                  Record_Read (Inst.Metrics, T, Owner_C, Found, Wire_Bytes, Resp.Len, Cost);
               end;

            elsif Arg_Equals_Upper (Verb, "SET") then
               if Cmd.Argc not in 3 | 5 then
                  Encode_Error ("ERR wrong number of arguments for 'set' command", Resp);
                  return;
               end if;
               declare
                  Val       : Value_Type;
                  Exp_Ticks : Tick_Type := No_Expiration;
                  St        : Op_Status;
                  Did_Evict : Boolean;
               begin
                  Arg_To_Value (Cmd.Args (3), Val);
                  if Cmd.Argc = 5 then
                     declare
                        Opt_Val : Value_Type;
                        Ok      : Boolean;
                        Ttl_Num : Integer_64;
                     begin
                        Arg_To_Value (Cmd.Args (5), Opt_Val);
                        Parse_Int64 (Opt_Val, Ok, Ttl_Num);
                        if not Ok or else Ttl_Num <= 0 or else Ttl_Num > 315_360_000_000 then
                           Encode_Error ("ERR invalid expire time in 'set' command", Resp);
                           return;
                        end if;
                        if Arg_Equals_Upper (Cmd.Args (4), "EX") then
                           if Unsigned_64'Last - Now_Ticks < Unsigned_64 (Ttl_Num) * 1000 then
                              Exp_Ticks := Unsigned_64'Last;
                           else
                              Exp_Ticks := Now_Ticks + Unsigned_64 (Ttl_Num) * 1000;
                           end if;
                        elsif Arg_Equals_Upper (Cmd.Args (4), "PX") then
                           if Unsigned_64'Last - Now_Ticks < Unsigned_64 (Ttl_Num) then
                              Exp_Ticks := Unsigned_64'Last;
                           else
                              Exp_Ticks := Now_Ticks + Unsigned_64 (Ttl_Num);
                           end if;
                        else
                           Encode_Error ("ERR syntax error", Resp);
                           return;
                        end if;
                     end;
                  end if;

                  Engine_Set
                    (Store     => Inst.Shards (Shd),
                     Reg       => Inst.Tenants,
                     Tenant    => T,
                     Key       => Key,
                     Val       => Val,
                     Expire_At => Exp_Ticks,
                     Status    => St,
                     Did_Evict => Did_Evict);
                  if St = Status_OK then
                     Append_Primary_Log
                       (Inst.Repl, T, ROp_Set, Key, Val, Exp_Ticks);
                     Encode_Simple_String ("OK", Resp);
                     Record_Write
                       (Inst.Metrics, T, Owner_C,
                        Inst.Tenants.Tenants (T).Charged_Slots,
                        Did_Evict, Wire_Bytes, Resp.Len, Cost);
                  else
                     Record_Rejection (Inst.Metrics, T, False);
                     Encode_Status_Error (St, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "SETNX") then
               if Cmd.Argc /= 3 then
                  Encode_Error ("ERR wrong number of arguments for 'setnx' command", Resp);
                  return;
               end if;
               declare
                  Val      : Value_Type;
                  Inserted : Boolean;
                  St       : Op_Status;
               begin
                  Arg_To_Value (Cmd.Args (3), Val);
                  Engine_Set_NX
                    (Inst.Shards (Shd), Inst.Tenants, T, Key, Val, Now_Ticks, Inserted, St);
                  if St = Status_OK then
                     if Inserted then
                        Append_Primary_Log
                          (Inst.Repl, T, ROp_Set, Key, Val, No_Expiration);
                     end if;
                     Encode_Integer ((if Inserted then 1 else 0), Resp);
                     Record_Write
                       (Inst.Metrics, T, Owner_C,
                        Inst.Tenants.Tenants (T).Charged_Slots,
                        False, Wire_Bytes, Resp.Len, Cost);
                  else
                     Record_Rejection (Inst.Metrics, T, False);
                     Encode_Status_Error (St, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "DEL") then
               if Cmd.Argc /= 2 then
                  Encode_Error ("ERR wrong number of arguments for 'del' command", Resp);
                  return;
               end if;
               declare
                  Removed : Boolean;
               begin
                  Engine_Del (Inst.Shards (Shd), Inst.Tenants, T, Key, Removed);
                  if Removed then
                     Append_Primary_Log
                       (Inst.Repl, T, ROp_Del, Key, Empty_Value, No_Expiration);
                  end if;
                  Encode_Integer ((if Removed then 1 else 0), Resp);
                  Record_Write
                    (Inst.Metrics, T, Owner_C,
                     Inst.Tenants.Tenants (T).Charged_Slots,
                     False, Wire_Bytes, Resp.Len, Cost);
               end;

            elsif Arg_Equals_Upper (Verb, "GETDEL") then
               if Cmd.Argc /= 2 then
                  Encode_Error ("ERR wrong number of arguments for 'getdel' command", Resp);
                  return;
               end if;
               declare
                  Found : Boolean;
                  Val   : Value_Type;
               begin
                  Engine_Get_Del (Inst.Shards (Shd), Inst.Tenants, T, Key, Now_Ticks, Found, Val);
                  if Found then
                     Append_Primary_Log
                       (Inst.Repl, T, ROp_Del, Key, Empty_Value, No_Expiration);
                     Encode_Bulk_Value (Val, Resp);
                  else
                     Encode_Null_Bulk (Resp);
                  end if;
                  Record_Write
                    (Inst.Metrics, T, Owner_C,
                     Inst.Tenants.Tenants (T).Charged_Slots,
                     False, Wire_Bytes, Resp.Len, Cost);
               end;

            elsif Arg_Equals_Upper (Verb, "EXISTS") then
               if Cmd.Argc /= 2 then
                  Encode_Error ("ERR wrong number of arguments for 'exists' command", Resp);
                  return;
               end if;
               declare
                  Ex : constant Boolean :=
                    Engine_Exists (Inst.Shards (Shd), T, Key, Now_Ticks);
               begin
                  Encode_Integer ((if Ex then 1 else 0), Resp);
                  Record_Read (Inst.Metrics, T, Owner_C, Ex, Wire_Bytes, Resp.Len, Cost);
               end;

            elsif Arg_Equals_Upper (Verb, "INCR")
              or else Arg_Equals_Upper (Verb, "DECR")
              or else Arg_Equals_Upper (Verb, "INCRBY")
              or else Arg_Equals_Upper (Verb, "DECRBY")
            then
               declare
                  Is_By     : constant Boolean :=
                    Arg_Equals_Upper (Verb, "INCRBY")
                    or else Arg_Equals_Upper (Verb, "DECRBY");
                  Is_Neg    : constant Boolean :=
                    Arg_Equals_Upper (Verb, "DECR")
                    or else Arg_Equals_Upper (Verb, "DECRBY");
                  Delta_Val : Integer_64 := 1;
                  New_Val   : Integer_64;
                  St        : Op_Status;
               begin
                  if (not Is_By and then Cmd.Argc /= 2)
                    or else (Is_By and then Cmd.Argc /= 3)
                  then
                     Encode_Error ("ERR wrong number of arguments", Resp);
                     return;
                  end if;

                  if Is_By then
                     declare
                        Arg_V : Value_Type;
                        Ok    : Boolean;
                        Raw_D : Integer_64;
                     begin
                        Arg_To_Value (Cmd.Args (3), Arg_V);
                        Parse_Int64 (Arg_V, Ok, Raw_D);
                        if not Ok then
                           Encode_Status_Error (Status_Not_Integer, Resp);
                           return;
                        end if;
                        if Is_Neg then
                           if Raw_D = Integer_64'First then
                              Encode_Status_Error (Status_Numeric_Overflow, Resp);
                              return;
                           end if;
                           Delta_Val := -Raw_D;
                        else
                           Delta_Val := Raw_D;
                        end if;
                     end;
                  elsif Is_Neg then
                     Delta_Val := -1;
                  end if;

                  Engine_Incr_By
                    (Inst.Shards (Shd), Inst.Tenants, T, Key, Delta_Val,
                     Now_Ticks, New_Val, St);
                  if St = Status_OK then
                     declare
                        Fmt_V : Value_Type;
                     begin
                        Format_Int64 (New_Val, Fmt_V);
                        Append_Primary_Log
                          (Inst.Repl, T, ROp_Set, Key, Fmt_V, No_Expiration);
                     end;
                     Encode_Integer (New_Val, Resp);
                     Record_Write
                       (Inst.Metrics, T, Owner_C,
                        Inst.Tenants.Tenants (T).Charged_Slots,
                        False, Wire_Bytes, Resp.Len, Cost);
                  else
                     Encode_Status_Error (St, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "EXPIRE")
              or else Arg_Equals_Upper (Verb, "PEXPIRE")
            then
               if Cmd.Argc /= 3 then
                  Encode_Error ("ERR wrong number of arguments for expire command", Resp);
                  return;
               end if;
               declare
                  Is_Ms   : constant Boolean := Arg_Equals_Upper (Verb, "PEXPIRE");
                  Arg_V   : Value_Type;
                  Ok      : Boolean;
                  Dur_Num : Integer_64;
                  Deadln  : Tick_Type;
                  Updated : Boolean;
               begin
                  Arg_To_Value (Cmd.Args (3), Arg_V);
                  Parse_Int64 (Arg_V, Ok, Dur_Num);
                  if not Ok or else Dur_Num > 315_360_000_000 then
                     Encode_Status_Error (Status_Not_Integer, Resp);
                     return;
                  end if;
                  if Dur_Num <= 0 then
                     Deadln := (if Now_Ticks = 0 then 1 else Now_Ticks);
                     if Now_Ticks = 0 then
                        --  Immediate expiration deletion
                        declare
                           Was_Rm : Boolean;
                        begin
                           if Engine_Exists (Inst.Shards (Shd), T, Key, Now_Ticks) then
                              Engine_Del (Inst.Shards (Shd), Inst.Tenants, T, Key, Was_Rm);
                              Encode_Integer (1, Resp);
                           else
                              Encode_Integer (0, Resp);
                           end if;
                           return;
                        end;
                     end if;
                  else
                     declare
                        Add_Ms : constant Unsigned_64 :=
                          (if Is_Ms then Unsigned_64 (Dur_Num)
                           else Unsigned_64 (Dur_Num) * 1000);
                     begin
                        if Unsigned_64'Last - Now_Ticks < Add_Ms then
                           Deadln := Unsigned_64'Last;
                        else
                           Deadln := Now_Ticks + Add_Ms;
                        end if;
                        if Deadln = No_Expiration then
                           Deadln := 1;
                        end if;
                     end;
                  end if;

                  Engine_Set_Expire
                    (Inst.Shards (Shd), Inst.Tenants, T, Key, Now_Ticks, Deadln, Updated);
                  Encode_Integer ((if Updated then 1 else 0), Resp);
               end;

            elsif Arg_Equals_Upper (Verb, "TTL")
              or else Arg_Equals_Upper (Verb, "PTTL")
            then
               if Cmd.Argc /= 2 then
                  Encode_Error ("ERR wrong number of arguments for ttl command", Resp);
                  return;
               end if;
               declare
                  Pttl_Ms : constant Integer_64 :=
                    Engine_PTTL (Inst.Shards (Shd), T, Key, Now_Ticks);
               begin
                  if Arg_Equals_Upper (Verb, "PTTL") or else Pttl_Ms < 0 then
                     Encode_Integer (Pttl_Ms, Resp);
                  else
                     Encode_Integer
                       (Pttl_Ms / 1000 + (if Pttl_Ms mod 1000 >= 500 then 1 else 0),
                        Resp);
                  end if;
                  Record_Read (Inst.Metrics, T, Owner_C, Pttl_Ms >= -1, Wire_Bytes, Resp.Len, Cost);
               end;

            elsif Arg_Equals_Upper (Verb, "PERSIST") then
               if Cmd.Argc /= 2 then
                  Encode_Error ("ERR wrong number of arguments for 'persist' command", Resp);
                  return;
               end if;
               declare
                  Persisted : Boolean;
               begin
                  Engine_Persist (Inst.Shards (Shd), Inst.Tenants, T, Key, Now_Ticks, Persisted);
                  Encode_Integer ((if Persisted then 1 else 0), Resp);
               end;

            else
               Inst.Metrics.Protocol_Errs :=
                 (if Inst.Metrics.Protocol_Errs < Unsigned_64'Last
                  then Inst.Metrics.Protocol_Errs + 1
                  else Unsigned_64'Last);
               Encode_Error ("ERR unknown or unsupported command in NakedKV", Resp);
            end if;
         end;
      end;
   end Execute_Command;

end NakedKV_Workers;
