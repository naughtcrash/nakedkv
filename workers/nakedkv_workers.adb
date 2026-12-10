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
      Init_Struct_Arena (Inst.Structures);
      Init_PubSub_Bus (Inst.PubSub);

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
         when Status_Wrong_Type =>
            Encode_Error ("WRONGTYPE Operation against a key holding the wrong kind of value", Resp);
         when Status_Unsupported_Command | Status_OK | Status_Not_Found =>
            Encode_Error ("ERR unsupported command or status", Resp);
      end case;
   end Encode_Status_Error;

   function Is_Read_Only_Verb (Verb : Resp_Arg) return Boolean is
   begin
      return Arg_Equals_Upper (Verb, "GET")
        or else Arg_Equals_Upper (Verb, "MGET")
        or else Arg_Equals_Upper (Verb, "EXISTS")
        or else Arg_Equals_Upper (Verb, "TYPE")
        or else Arg_Equals_Upper (Verb, "TTL")
        or else Arg_Equals_Upper (Verb, "PTTL")
        or else Arg_Equals_Upper (Verb, "DBSIZE")
        or else Arg_Equals_Upper (Verb, "HGET")
        or else Arg_Equals_Upper (Verb, "HEXISTS")
        or else Arg_Equals_Upper (Verb, "HLEN")
        or else Arg_Equals_Upper (Verb, "LLEN")
        or else Arg_Equals_Upper (Verb, "SISMEMBER")
        or else Arg_Equals_Upper (Verb, "SCARD")
        or else Arg_Equals_Upper (Verb, "ZSCORE")
        or else Arg_Equals_Upper (Verb, "ZCARD")
        or else Arg_Equals_Upper (Verb, "ZRANK")
        or else Arg_Equals_Upper (Verb, "SUBSCRIBE")
        or else Arg_Equals_Upper (Verb, "UNSUBSCRIBE")
        or else Arg_Equals_Upper (Verb, "POLLSUB");
   end Is_Read_Only_Verb;

   procedure Encode_PubSub_Control_Frame
     (Kind_Str : String;
      Channel  : Key_Type;
      Cnt      : Natural;
      Resp     : out Encoded_Response)
     with Pre  => Kind_Str'Length in 1 .. 16
                  and then Cnt <= 99,
          Post => Resp.Len in 1 .. Max_Wire_Resp
   is
      Item    : Encoded_Response;
      K_Bytes : Byte_Array (1 .. Kind_Str'Length) := (others => 0);
      Ovf     : Boolean;
   begin
      for I in 0 .. Kind_Str'Length - 1 loop
         K_Bytes (1 + I) := Byte (Character'Pos (Kind_Str (Kind_Str'First + I)));
      end loop;
      Begin_Array_Header (3, Resp);
      Encode_Bulk_Bytes (K_Bytes, Item);
      Append_Response_Slice (Resp, Item, Ovf);
      Encode_Bulk_Bytes (Channel.Bytes (1 .. Channel.Len), Item);
      Append_Response_Slice (Resp, Item, Ovf);
      Encode_Integer (Integer_64 (Cnt), Item);
      Append_Response_Slice (Resp, Item, Ovf);
   end Encode_PubSub_Control_Frame;

   ---------------------------------------------------------------------------
   --  Core Single/Multi-Key Command Executor (invoked directly or via EXEC)--
   ---------------------------------------------------------------------------
   procedure Execute_Core_Command
     (Inst       : in out NakedKV_Instance;
      Session    : in out Session_Context;
      Cmd        : Parsed_Command;
      Now_Ticks  : Tick_Type;
      Wire_Bytes : Natural;
      Charge_Adm : Boolean;
      Resp       : out Encoded_Response)
     with Pre  => Instance_Well_Formed (Inst)
                  and then Cmd.Argc in 1 .. Max_Args
                  and then Wire_Bytes <= 65_536,
          Post => Instance_Well_Formed (Inst)
                  and then Resp.Len in 1 .. Max_Wire_Resp
   is
      Verb  : constant Resp_Arg       := Cmd.Args (1);
      Cur_P : constant Resp_Proto_Ver := Session.Proto;
      Cur_C : constant Natural        := Session.Conn_ID;
   begin
      --  1. HELLO [2|3 [AUTH <tid> <secret>]] (RESP2 / RESP3 Negotiation, Section 3)
      if Arg_Equals_Upper (Verb, "HELLO") then
         if Cmd.Argc = 1 then
            Encode_Hello_Handshake (Session.Proto, Resp);
            return;
         elsif Cmd.Argc in 2 | 5 then
            declare
               Target_P : Resp_Proto_Ver;
            begin
               if Arg_Equals_Upper (Cmd.Args (2), "3") then
                  Target_P := Proto_RESP3;
               elsif Arg_Equals_Upper (Cmd.Args (2), "2") then
                  Target_P := Proto_RESP2;
               else
                  Encode_Error ("NOPROTO unsupported protocol version", Resp);
                  return;
               end if;

               if Cmd.Argc = 5 then
                  if not Arg_Equals_Upper (Cmd.Args (3), "AUTH")
                    or else Cmd.Args (5).Len not in 1 .. Max_Arg_Bytes
                  then
                     Encode_Error ("ERR Syntax error in HELLO option", Resp);
                     return;
                  end if;
                  declare
                     T_Valid : Boolean;
                     TID     : Tenant_ID;
                     St      : Op_Status;
                  begin
                     Parse_Tenant_ID_Arg (Cmd.Args (4), T_Valid, TID);
                     if not T_Valid then
                        Encode_Error ("WRONGPASS invalid tenant id or password", Resp);
                        return;
                     end if;
                     if Session.Authenticated and then Session.Tenant in Tenant_ID then
                        Close_Connection (Inst.Tenants, Session.Tenant);
                     end if;
                     Authenticate_Tenant_Session
                       (Inst.Auth, Inst.Tenants, TID,
                        Cmd.Args (5).Bytes (1 .. Cmd.Args (5).Len),
                        Session, St, Now_Ticks);
                     Session.Conn_ID := Cur_C;
                     if St /= Status_OK then
                        Session.Proto := Cur_P;
                        Encode_Error ("WRONGPASS invalid tenant id or password", Resp);
                        return;
                     end if;
                     declare
                        Conn_OK : Boolean;
                     begin
                        Try_Open_Connection (Inst.Tenants, TID, Conn_OK);
                        if not Conn_OK then
                           Session := Unauthenticated_Session;
                           Session.Proto   := Cur_P;
                           Session.Conn_ID := Cur_C;
                           Encode_Error ("ERR max number of tenant connections reached", Resp);
                           return;
                        end if;
                     end;
                  end;
               end if;

               Session.Proto := Target_P;
               Encode_Hello_Handshake (Target_P, Resp);
               return;
            end;
         else
            Encode_Error ("ERR wrong number of arguments for 'hello' command", Resp);
            return;
         end if;
      end if;

      --  2. AUTH <tenant_id> <secret>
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
               Session         := Unauthenticated_Session;
               Session.Proto   := Cur_P;
               Session.Conn_ID := Cur_C;
               Encode_Error ("WRONGPASS invalid tenant id or password", Resp);
               return;
            end if;

            if Session.Authenticated and then Session.Tenant in Tenant_ID then
               Close_Connection (Inst.Tenants, Session.Tenant);
            end if;

            Authenticate_Tenant_Session
              (Mgr       => Inst.Auth,
               Reg       => Inst.Tenants,
               T         => TID,
               Secret    => Cmd.Args (3).Bytes (1 .. Cmd.Args (3).Len),
               Session   => Session,
               Status    => St,
               Now_Ticks => Now_Ticks);
            Session.Proto   := Cur_P;
            Session.Conn_ID := Cur_C;

            if St = Status_OK then
               declare
                  Conn_OK : Boolean;
               begin
                  Try_Open_Connection (Inst.Tenants, TID, Conn_OK);
                  if Conn_OK then
                     Encode_Simple_String ("OK", Resp);
                  else
                     Session         := Unauthenticated_Session;
                     Session.Proto   := Cur_P;
                     Session.Conn_ID := Cur_C;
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

      --  3. PING [msg]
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

      --  4. Explicitly disable unrestricted global scans & cross-tenant commands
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

      --  5. RBAC & Fencing Authorization
      declare
         Is_Read_Cmd  : constant Boolean := Is_Read_Only_Verb (Verb);
         Is_Admin_Cmd : constant Boolean := Arg_Equals_Upper (Verb, "FLUSHDB");
         Needs_Write  : constant Boolean := not Is_Read_Cmd;
         Auth_Stat    : constant Op_Status :=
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

         if Needs_Write and then not Can_Accept_Client_Write (Inst.Repl) then
            Encode_Error
              ("READONLY You can't write against a read only replica or fenced primary",
               Resp);
            return;
         end if;
      end;

      --  Authorized Tenant_ID is now proven active & bound to Session.Tenant!
      declare
         T          : constant Tenant_ID := Session.Tenant;
         Is_Read_Op : constant Boolean   := Is_Read_Only_Verb (Verb);
         Cost       : constant Work_Unit_Cost :=
           Estimate_Work_Cost (Base_Units => 10, Payload_Len => Wire_Bytes);
         Allowed    : Boolean := True;
      begin
         if Charge_Adm then
            Try_Admit_Work_And_Network (Inst.Tenants, T, Cost, Wire_Bytes, Allowed);
            if not Allowed then
               Record_Rejection (Inst.Metrics, T, True);
               Encode_Status_Error (Status_Rate_Limited, Resp);
               return;
            end if;
         end if;

         --  Tenant-scoped DBSIZE (String KV Shards + Structured Objects)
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
               Total_Keys := Total_Keys + Struct_Tenant_DBSize (Inst.Structures, T);
               Encode_Integer (Integer_64 (Total_Keys), Resp);
               Record_Read (Inst.Metrics, T, 0, True, Wire_Bytes, Resp.Len, Cost);
               return;
            end;
         end if;

         --  Tenant-scoped FLUSHDB (purges String Shards + Structured Objects)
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
               Purge_Tenant_Structures (Inst.Structures, Inst.Tenants, T, Purged);
               Append_Primary_Log
                 (Inst.Repl, T, ROp_Flush_Tenant, Zero_Key_Record, Empty_Value, No_Expiration);
               Encode_Simple_String ("OK", Resp);
               Record_Write
                 (Inst.Metrics, T, 0, Inst.Tenants.Tenants (T).Charged_Slots,
                  False, Wire_Bytes, Resp.Len, Cost);
               return;
            end;
         end if;

         --  Tenant-Isolated Pub/Sub POLLSUB (retrieves & zeroizes next queued message)
         if Arg_Equals_Upper (Verb, "POLLSUB") then
            declare
               Has_M : Boolean;
               Ch_K  : Key_Type;
               Msg_V : Value_Type;
               Item  : Encoded_Response;
               Ovf   : Boolean;
            begin
               PubSub_Poll_Message (Inst.PubSub, T, Session.Conn_ID, Has_M, Ch_K, Msg_V);
               if not Has_M then
                  Encode_Null (Session.Proto, Resp);
               else
                  Begin_Array_Header (3, Resp);
                  Encode_Bulk_Bytes
                    ((Character'Pos ('m'), Character'Pos ('e'), Character'Pos ('s'),
                      Character'Pos ('s'), Character'Pos ('a'), Character'Pos ('g'),
                      Character'Pos ('e')),
                     Item);
                  Append_Response_Slice (Resp, Item, Ovf);
                  Encode_Bulk_Bytes (Ch_K.Bytes (1 .. Ch_K.Len), Item);
                  Append_Response_Slice (Resp, Item, Ovf);
                  Encode_Bulk_Value (Msg_V, Item);
                  Append_Response_Slice (Resp, Item, Ovf);
               end if;
               return;
            end;
         end if;

         --  Cross-Shard Atomic MGET k1 [k2 ...] (Specified in MultiKeyTransactions.tla)
         if Arg_Equals_Upper (Verb, "MGET") then
            if Cmd.Argc < 2 then
               Encode_Error ("ERR wrong number of arguments for 'mget' command", Resp);
               return;
            end if;
            declare
               Num_K : constant Positive := Cmd.Argc - 1;
               Keys  : array (1 .. Max_Args) of Key_Type := (others => Zero_Key_Record);
               Valid : Boolean;
               P_Dec : Placement_Decision;
               T_Nod : Node_ID;
               Item  : Encoded_Response;
               Ovf   : Boolean := False;
            begin
               for I in 1 .. Num_K loop
                  pragma Loop_Invariant
                    (for all J in 1 .. I - 1 => Is_Canonical_Key (Keys (J)));
                  Arg_To_Key (Cmd.Args (I + 1), Valid, Keys (I));
                  if not Valid then
                     Encode_Error ("ERR key length must be between 1 and 64 bytes", Resp);
                     return;
                  end if;
                  Check_Node_Ownership (Inst.Placement, T, Keys (I), P_Dec, T_Nod);
                  if P_Dec = Route_Moved_Remote then
                     Encode_Error
                       ("MOVED " & Character'Val (Character'Pos ('0') + Natural (T_Nod)), Resp);
                     return;
                  end if;
               end loop;

               Begin_Array_Header (Num_K, Resp);
               for I in 1 .. Num_K loop
                  pragma Loop_Invariant
                    (Instance_Well_Formed (Inst)
                     and then Resp.Len in 1 .. Max_Wire_Resp);
                  declare
                     Shd   : constant Shard_ID :=
                       Resolve_Logical_Shard (Inst.Routing, T, Keys (I));
                     Found : Boolean;
                     Val   : Value_Type;
                  begin
                     if Struct_Get_Kind (Inst.Structures, T, Keys (I)) /= Kind_None then
                        Encode_Null (Session.Proto, Item);
                     else
                        Engine_Get (Inst.Shards (Shd), T, Keys (I), Now_Ticks, Found, Val);
                        if Found then
                           Encode_Bulk_Value (Val, Item);
                        else
                           Encode_Null (Session.Proto, Item);
                        end if;
                     end if;
                     Append_Response_Slice (Resp, Item, Ovf);
                     if Ovf then
                        Encode_Error ("ERR MGET response exceeds wire frame limit", Resp);
                        return;
                     end if;
                  end;
               end loop;
               Record_Read (Inst.Metrics, T, 0, True, Wire_Bytes, Resp.Len, Cost);
               return;
            end;
         end if;

         --  Cross-Shard Atomic MSET k1 v1 [k2 v2 ...] (Specified in MultiKeyTransactions.tla)
         if Arg_Equals_Upper (Verb, "MSET") then
            if Cmd.Argc < 3 or else (Cmd.Argc - 1) mod 2 /= 0 then
               Encode_Error ("ERR wrong number of arguments for 'mset' command", Resp);
               return;
            end if;
            declare
               Pairs   : constant Positive := (Cmd.Argc - 1) / 2;
               Keys    : array (1 .. Max_Args / 2) of Key_Type   := (others => Zero_Key_Record);
               Vals    : array (1 .. Max_Args / 2) of Value_Type := (others => Empty_Value);
               Valid   : Boolean;
               P_Dec   : Placement_Decision;
               T_Nod   : Node_ID;
               Net_New : Natural := 0;
            begin
               --  Pre-Pass 1: Validate all keys, node ownership & compute net-new distinct slots
               for P in 1 .. Pairs loop
                  pragma Loop_Invariant
                    (Net_New <= P - 1
                     and then (for all J in 1 .. P - 1 =>
                                 Is_Canonical_Key (Keys (J))
                                 and then Is_Canonical_Value (Vals (J))));
                  Arg_To_Key (Cmd.Args (2 * P), Valid, Keys (P));
                  if not Valid then
                     Encode_Error ("ERR key length must be between 1 and 64 bytes", Resp);
                     return;
                  end if;
                  Arg_To_Value (Cmd.Args (2 * P + 1), Vals (P));
                  Check_Node_Ownership (Inst.Placement, T, Keys (P), P_Dec, T_Nod);
                  if P_Dec = Route_Moved_Remote then
                     Encode_Error
                       ("MOVED " & Character'Val (Character'Pos ('0') + Natural (T_Nod)), Resp);
                     return;
                  elsif P_Dec = Route_Frozen_Migrating then
                     Encode_Error ("TRYAGAIN Tenant migrating to peer node", Resp);
                     return;
                  end if;

                  declare
                     Dup_Earlier : Boolean := False;
                     Shd_P       : constant Shard_ID :=
                       Resolve_Logical_Shard (Inst.Routing, T, Keys (P));
                     Ex_Str      : constant Boolean :=
                       Engine_Exists (Inst.Shards (Shd_P), T, Keys (P), Now_Ticks);
                     Ex_Obj      : constant Boolean :=
                       (Struct_Get_Kind (Inst.Structures, T, Keys (P)) /= Kind_None);
                  begin
                     for Prev in 1 .. P - 1 loop
                        if Keys_Equal (Keys (Prev), Keys (P)) then
                           Dup_Earlier := True;
                        end if;
                     end loop;
                     if not Dup_Earlier and then not Ex_Str and then not Ex_Obj then
                        Net_New := Net_New + 1;
                     end if;
                  end;
               end loop;

               --  Pre-Pass 2: All-or-Nothing Quota Guard (Zero Shards Mutated on OOM!)
               if Inst.Tenants.Tenants (T).Eviction = Policy_No_Eviction
                 and then Inst.Tenants.Tenants (T).Charged_Slots + Net_New >
                          Inst.Tenants.Tenants (T).Quota_Slots
               then
                  Record_Rejection (Inst.Metrics, T, False);
                  Encode_Status_Error (Status_Quota_Exceeded, Resp);
                  return;
               end if;

               --  Commit Pass 3: Apply all pairs across logical shards
               for P in 1 .. Pairs loop
                  pragma Loop_Invariant (Instance_Well_Formed (Inst));
                  declare
                     Shd_P   : constant Shard_ID :=
                       Resolve_Logical_Shard (Inst.Routing, T, Keys (P));
                     Rm_Obj  : Boolean;
                     St_Set  : Op_Status;
                     Did_Ev  : Boolean;
                  begin
                     --  Redis MSET overwrites any existing structured key of same name
                     Struct_Del (Inst.Structures, Inst.Tenants, T, Keys (P), Rm_Obj);
                     Engine_Set
                       (Inst.Shards (Shd_P), Inst.Tenants, T, Keys (P), Vals (P),
                        No_Expiration, St_Set, Did_Ev);
                     if St_Set /= Status_OK then
                        Encode_Status_Error (St_Set, Resp);
                        return;
                     end if;
                     Append_Primary_Log
                       (Inst.Repl, T, ROp_Set, Keys (P), Vals (P), No_Expiration);
                  end;
               end loop;

               Encode_Simple_String ("OK", Resp);
               Record_Write
                 (Inst.Metrics, T, 0, Inst.Tenants.Tenants (T).Charged_Slots,
                  False, Wire_Bytes, Resp.Len, Cost);
               return;
            end;
         end if;

         --  All remaining supported commands take Key/Channel as Args(2)
         if Cmd.Argc < 2 then
            Encode_Error ("ERR wrong number of arguments", Resp);
            return;
         end if;

         declare
            K_Valid : Boolean;
            Key     : Key_Type;
            Shd     : Shard_ID;
            Owner_C : Core_ID;
            S_Kind  : Struct_Kind;
            Str_Ex  : Boolean;
         begin
            Arg_To_Key (Cmd.Args (2), K_Valid, Key);
            if not K_Valid then
               Encode_Error ("ERR key length must be between 1 and 64 bytes", Resp);
               return;
            end if;

            --  Tenant-Isolated Pub/Sub: SUBSCRIBE / UNSUBSCRIBE / PUBLISH
            if Arg_Equals_Upper (Verb, "SUBSCRIBE") then
               if Cmd.Argc /= 2 then
                  Encode_Error ("ERR wrong number of arguments for 'subscribe' command", Resp);
                  return;
               end if;
               declare
                  Sub_Cnt : Natural;
                  Sub_OK  : Boolean;
               begin
                  PubSub_Subscribe (Inst.PubSub, T, Session.Conn_ID, Key, Sub_Cnt, Sub_OK);
                  if Sub_OK then
                     Encode_PubSub_Control_Frame ("subscribe", Key, Sub_Cnt, Resp);
                  else
                     Encode_Status_Error (Status_Arena_Full, Resp);
                  end if;
                  return;
               end;
            elsif Arg_Equals_Upper (Verb, "UNSUBSCRIBE") then
               if Cmd.Argc /= 2 then
                  Encode_Error ("ERR wrong number of arguments for 'unsubscribe' command", Resp);
                  return;
               end if;
               declare
                  Sub_Cnt : Natural;
               begin
                  PubSub_Unsubscribe (Inst.PubSub, T, Session.Conn_ID, Key, Sub_Cnt);
                  Encode_PubSub_Control_Frame ("unsubscribe", Key, Sub_Cnt, Resp);
                  return;
               end;
            elsif Arg_Equals_Upper (Verb, "PUBLISH") then
               if Cmd.Argc /= 3 then
                  Encode_Error ("ERR wrong number of arguments for 'publish' command", Resp);
                  return;
               end if;
               declare
                  Msg_V : Value_Type;
                  Deliv : Natural;
               begin
                  Arg_To_Value (Cmd.Args (3), Msg_V);
                  PubSub_Publish (Inst.PubSub, T, Key, Msg_V, Deliv);
                  Encode_Integer (Integer_64 (Deliv), Resp);
                  return;
               end;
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
            S_Kind  := Struct_Get_Kind (Inst.Structures, T, Key);
            Str_Ex  := Engine_Exists (Inst.Shards (Shd), T, Key, Now_Ticks);

            --  TYPE key
            if Arg_Equals_Upper (Verb, "TYPE") then
               if Cmd.Argc /= 2 then
                  Encode_Error ("ERR wrong number of arguments for 'type' command", Resp);
                  return;
               end if;
               if Str_Ex then
                  Encode_Simple_String ("string", Resp);
               else
                  case S_Kind is
                     when Kind_None => Encode_Simple_String ("none", Resp);
                     when Kind_Hash => Encode_Simple_String ("hash", Resp);
                     when Kind_List => Encode_Simple_String ("list", Resp);
                     when Kind_Set  => Encode_Simple_String ("set", Resp);
                     when Kind_ZSet => Encode_Simple_String ("zset", Resp);
                  end case;
               end if;
               return;

            --  Structured Data Types: Hashes, Lists, Sets, Sorted Sets
            elsif Arg_Equals_Upper (Verb, "HSET") then
               if Cmd.Argc /= 4 or else Cmd.Args (4).Len > Max_Key_Len then
                  Encode_Error ("ERR wrong number/size of arguments for 'hset' command", Resp);
                  return;
               elsif Str_Ex then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
               declare
                  F_OK  : Boolean;
                  F_Key : Key_Type;
                  Added : Natural;
                  St    : Op_Status;
               begin
                  Arg_To_Key (Cmd.Args (3), F_OK, F_Key);
                  if not F_OK then
                     Encode_Status_Error (Status_Invalid_Argument, Resp);
                     return;
                  end if;
                  Struct_HSet
                    (Inst.Structures, Inst.Tenants, T, Key, F_Key,
                     Cmd.Args (4).Bytes (1 .. Cmd.Args (4).Len), Added, St);
                  if St = Status_OK then
                     Encode_Integer (Integer_64 (Added), Resp);
                  else
                     Encode_Status_Error (St, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "HGET") then
               if Cmd.Argc /= 3 then
                  Encode_Error ("ERR wrong number of arguments for 'hget' command", Resp);
                  return;
               elsif Str_Ex then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
               declare
                  F_OK  : Boolean;
                  F_Key : Key_Type;
                  Found : Boolean;
                  V     : Value_Type;
                  St    : Op_Status;
               begin
                  Arg_To_Key (Cmd.Args (3), F_OK, F_Key);
                  if not F_OK then
                     Encode_Null (Session.Proto, Resp);
                     return;
                  end if;
                  Struct_HGet (Inst.Structures, T, Key, F_Key, Found, V, St);
                  if St /= Status_OK then
                     Encode_Status_Error (St, Resp);
                  elsif Found then
                     Encode_Bulk_Value (V, Resp);
                  else
                     Encode_Null (Session.Proto, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "HDEL") then
               if Cmd.Argc /= 3 then
                  Encode_Error ("ERR wrong number of arguments for 'hdel' command", Resp);
                  return;
               elsif Str_Ex then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
               declare
                  F_OK  : Boolean;
                  F_Key : Key_Type;
                  Rem_N : Natural;
                  St    : Op_Status;
               begin
                  Arg_To_Key (Cmd.Args (3), F_OK, F_Key);
                  if not F_OK then
                     Encode_Integer (0, Resp);
                     return;
                  end if;
                  Struct_HDel (Inst.Structures, Inst.Tenants, T, Key, F_Key, Rem_N, St);
                  if St = Status_OK then
                     Encode_Integer (Integer_64 (Rem_N), Resp);
                  else
                     Encode_Status_Error (St, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "HEXISTS") then
               if Cmd.Argc /= 3 then
                  Encode_Error ("ERR wrong number of arguments for 'hexists' command", Resp);
                  return;
               elsif Str_Ex then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
               declare
                  F_OK : Boolean;
                  F_K  : Key_Type;
                  Ex   : Boolean;
                  St   : Op_Status;
               begin
                  Arg_To_Key (Cmd.Args (3), F_OK, F_K);
                  if not F_OK then
                     Encode_Integer (0, Resp);
                     return;
                  end if;
                  Struct_HExists (Inst.Structures, T, Key, F_K, Ex, St);
                  if St = Status_OK then
                     Encode_Integer ((if Ex then 1 else 0), Resp);
                  else
                     Encode_Status_Error (St, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "HLEN")
              or else Arg_Equals_Upper (Verb, "LLEN")
              or else Arg_Equals_Upper (Verb, "SCARD")
              or else Arg_Equals_Upper (Verb, "ZCARD")
            then
               if Cmd.Argc /= 2 then
                  Encode_Error ("ERR wrong number of arguments", Resp);
                  return;
               elsif Str_Ex then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
               declare
                  Exp_K : constant Struct_Kind :=
                    (if Arg_Equals_Upper (Verb, "HLEN") then Kind_Hash
                     elsif Arg_Equals_Upper (Verb, "LLEN") then Kind_List
                     elsif Arg_Equals_Upper (Verb, "SCARD") then Kind_Set
                     else Kind_ZSet);
                  Ln    : Natural;
                  St    : Op_Status;
               begin
                  Struct_Len_By_Kind (Inst.Structures, T, Key, Exp_K, Ln, St);
                  if St = Status_OK then
                     Encode_Integer (Integer_64 (Ln), Resp);
                  else
                     Encode_Status_Error (St, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "LPUSH") or else Arg_Equals_Upper (Verb, "RPUSH") then
               if Cmd.Argc /= 3 or else Cmd.Args (3).Len > Max_Key_Len then
                  Encode_Error ("ERR wrong number/size of arguments for list push", Resp);
                  return;
               elsif Str_Ex then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
               declare
                  N_Len : Natural;
                  St    : Op_Status;
               begin
                  Struct_List_Push
                    (Inst.Structures, Inst.Tenants, T, Key,
                     Cmd.Args (3).Bytes (1 .. Cmd.Args (3).Len),
                     Arg_Equals_Upper (Verb, "LPUSH"), N_Len, St);
                  if St = Status_OK then
                     Encode_Integer (Integer_64 (N_Len), Resp);
                  else
                     Encode_Status_Error (St, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "LPOP") or else Arg_Equals_Upper (Verb, "RPOP") then
               if Cmd.Argc /= 2 then
                  Encode_Error ("ERR wrong number of arguments for list pop", Resp);
                  return;
               elsif Str_Ex then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
               declare
                  Found : Boolean;
                  V     : Value_Type;
                  St    : Op_Status;
               begin
                  Struct_List_Pop
                    (Inst.Structures, Inst.Tenants, T, Key,
                     Arg_Equals_Upper (Verb, "LPOP"), Found, V, St);
                  if St /= Status_OK then
                     Encode_Status_Error (St, Resp);
                  elsif Found then
                     Encode_Bulk_Value (V, Resp);
                  else
                     Encode_Null (Session.Proto, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "SADD") or else Arg_Equals_Upper (Verb, "SREM") then
               if Cmd.Argc /= 3 then
                  Encode_Error ("ERR wrong number of arguments for set command", Resp);
                  return;
               elsif Str_Ex then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
               declare
                  M_OK : Boolean;
                  M_K  : Key_Type;
                  Cnt  : Natural;
                  St   : Op_Status;
               begin
                  Arg_To_Key (Cmd.Args (3), M_OK, M_K);
                  if not M_OK then
                     Encode_Status_Error (Status_Invalid_Argument, Resp);
                     return;
                  end if;
                  if Arg_Equals_Upper (Verb, "SADD") then
                     Struct_SAdd (Inst.Structures, Inst.Tenants, T, Key, M_K, Cnt, St);
                  else
                     Struct_SRem (Inst.Structures, Inst.Tenants, T, Key, M_K, Cnt, St);
                  end if;
                  if St = Status_OK then
                     Encode_Integer (Integer_64 (Cnt), Resp);
                  else
                     Encode_Status_Error (St, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "SISMEMBER") then
               if Cmd.Argc /= 3 then
                  Encode_Error ("ERR wrong number of arguments for 'sismember' command", Resp);
                  return;
               elsif Str_Ex then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
               declare
                  M_OK : Boolean;
                  M_K  : Key_Type;
                  Is_M : Boolean;
                  St   : Op_Status;
               begin
                  Arg_To_Key (Cmd.Args (3), M_OK, M_K);
                  if not M_OK then
                     Encode_Integer (0, Resp);
                     return;
                  end if;
                  Struct_SIsMember (Inst.Structures, T, Key, M_K, Is_M, St);
                  if St = Status_OK then
                     Encode_Integer ((if Is_M then 1 else 0), Resp);
                  else
                     Encode_Status_Error (St, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "ZADD") then
               if Cmd.Argc /= 4 then
                  Encode_Error ("ERR wrong number of arguments for 'zadd' command", Resp);
                  return;
               elsif Str_Ex then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
               declare
                  Sc_V : Value_Type;
                  Sc_O : Boolean;
                  Sc_I : Integer_64;
                  M_OK : Boolean;
                  M_K  : Key_Type;
                  Add  : Natural;
                  St   : Op_Status;
               begin
                  Arg_To_Value (Cmd.Args (3), Sc_V);
                  Parse_Int64 (Sc_V, Sc_O, Sc_I);
                  Arg_To_Key (Cmd.Args (4), M_OK, M_K);
                  if not Sc_O or else not M_OK then
                     Encode_Error ("ERR value is not a valid integer score or member", Resp);
                     return;
                  end if;
                  Struct_ZAdd (Inst.Structures, Inst.Tenants, T, Key, Sc_I, M_K, Add, St);
                  if St = Status_OK then
                     Encode_Integer (Integer_64 (Add), Resp);
                  else
                     Encode_Status_Error (St, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "ZREM") then
               if Cmd.Argc /= 3 then
                  Encode_Error ("ERR wrong number of arguments for 'zrem' command", Resp);
                  return;
               elsif Str_Ex then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
               declare
                  M_OK : Boolean;
                  M_K  : Key_Type;
                  RemN : Natural;
                  St   : Op_Status;
               begin
                  Arg_To_Key (Cmd.Args (3), M_OK, M_K);
                  if not M_OK then
                     Encode_Integer (0, Resp);
                     return;
                  end if;
                  Struct_ZRem (Inst.Structures, Inst.Tenants, T, Key, M_K, RemN, St);
                  if St = Status_OK then
                     Encode_Integer (Integer_64 (RemN), Resp);
                  else
                     Encode_Status_Error (St, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "ZSCORE") then
               if Cmd.Argc /= 3 then
                  Encode_Error ("ERR wrong number of arguments for 'zscore' command", Resp);
                  return;
               elsif Str_Ex then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
               declare
                  M_OK  : Boolean;
                  M_K   : Key_Type;
                  Found : Boolean;
                  Sc_I  : Integer_64;
                  Fmt_V : Value_Type;
                  St    : Op_Status;
               begin
                  Arg_To_Key (Cmd.Args (3), M_OK, M_K);
                  if not M_OK then
                     Encode_Null (Session.Proto, Resp);
                     return;
                  end if;
                  Struct_ZScore (Inst.Structures, T, Key, M_K, Found, Sc_I, St);
                  if St /= Status_OK then
                     Encode_Status_Error (St, Resp);
                  elsif Found then
                     Format_Int64 (Sc_I, Fmt_V);
                     Encode_Bulk_Value (Fmt_V, Resp);
                  else
                     Encode_Null (Session.Proto, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "ZRANK") then
               if Cmd.Argc /= 3 then
                  Encode_Error ("ERR wrong number of arguments for 'zrank' command", Resp);
                  return;
               elsif Str_Ex then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
               declare
                  M_OK  : Boolean;
                  M_K   : Key_Type;
                  Found : Boolean;
                  Rnk   : Natural;
                  St    : Op_Status;
               begin
                  Arg_To_Key (Cmd.Args (3), M_OK, M_K);
                  if not M_OK then
                     Encode_Null (Session.Proto, Resp);
                     return;
                  end if;
                  Struct_ZRank (Inst.Structures, T, Key, M_K, Found, Rnk, St);
                  if St /= Status_OK then
                     Encode_Status_Error (St, Resp);
                  elsif Found then
                     Encode_Integer (Integer_64 (Rnk), Resp);
                  else
                     Encode_Null (Session.Proto, Resp);
                  end if;
               end;

            elsif Arg_Equals_Upper (Verb, "GET") then
               if Cmd.Argc /= 2 then
                  Encode_Error ("ERR wrong number of arguments for 'get' command", Resp);
                  return;
               elsif S_Kind /= Kind_None then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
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
                     Encode_Null (Session.Proto, Resp);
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
                  Rm_Struct : Boolean;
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

                  if S_Kind /= Kind_None then
                     Struct_Del (Inst.Structures, Inst.Tenants, T, Key, Rm_Struct);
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
               elsif S_Kind /= Kind_None then
                  Encode_Integer (0, Resp);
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
                  Removed_S : Boolean;
                  Removed_O : Boolean;
                  Removed   : Boolean;
               begin
                  Engine_Del (Inst.Shards (Shd), Inst.Tenants, T, Key, Removed_S);
                  Struct_Del (Inst.Structures, Inst.Tenants, T, Key, Removed_O);
                  Removed := Removed_S or else Removed_O;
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
               elsif S_Kind /= Kind_None then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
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
                     Encode_Null (Session.Proto, Resp);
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
                  Ex : constant Boolean := Str_Ex or else (S_Kind /= Kind_None);
               begin
                  Encode_Integer ((if Ex then 1 else 0), Resp);
                  Record_Read (Inst.Metrics, T, Owner_C, Ex, Wire_Bytes, Resp.Len, Cost);
               end;

            elsif Arg_Equals_Upper (Verb, "INCR")
              or else Arg_Equals_Upper (Verb, "DECR")
              or else Arg_Equals_Upper (Verb, "INCRBY")
              or else Arg_Equals_Upper (Verb, "DECRBY")
            then
               if S_Kind /= Kind_None then
                  Encode_Status_Error (Status_Wrong_Type, Resp);
                  return;
               end if;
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
                    (if S_Kind /= Kind_None then -1
                     else Engine_PTTL (Inst.Shards (Shd), T, Key, Now_Ticks));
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
                  Engine_Persist
                    (Inst.Shards (Shd), Inst.Tenants, T, Key, Now_Ticks, Persisted);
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
   end Execute_Core_Command;

   ---------------------------------------------------------------------------
   --  Top-Level Command Coordinator (MULTI / EXEC / DISCARD + Core Engine) --
   ---------------------------------------------------------------------------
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
      --  1. MULTI: Open per-session transaction buffer
      if Arg_Equals_Upper (Verb, "MULTI") then
         if Cmd.Argc /= 1 then
            Encode_Error ("ERR wrong number of arguments for 'multi' command", Resp);
            return;
         elsif Session.In_Multi then
            Encode_Error ("ERR MULTI calls can not be nested", Resp);
            return;
         elsif Authorize_Customer_Request
                 (Inst.Auth, Inst.Tenants, Session, False, False, Now_Ticks) /= Status_OK
         then
            Encode_Status_Error (Status_Unauthenticated, Resp);
            return;
         end if;
         Session.In_Multi  := True;
         Session.Txn_Count := 0;
         Session.Txn_Cmds  := Empty_Txn_Queue;
         Encode_Simple_String ("OK", Resp);
         return;
      end if;

      --  2. DISCARD: Abort and zeroize queued transaction commands
      if Arg_Equals_Upper (Verb, "DISCARD") then
         if Cmd.Argc /= 1 then
            Encode_Error ("ERR wrong number of arguments for 'discard' command", Resp);
            return;
         elsif not Session.In_Multi then
            Encode_Error ("ERR DISCARD without MULTI", Resp);
            return;
         end if;
         Session.In_Multi  := False;
         Session.Txn_Count := 0;
         Session.Txn_Cmds  := Empty_Txn_Queue;
         Encode_Simple_String ("OK", Resp);
         return;
      end if;

      --  3. EXEC: Execute all queued commands atomically in sequence
      if Arg_Equals_Upper (Verb, "EXEC") then
         if Cmd.Argc /= 1 then
            Encode_Error ("ERR wrong number of arguments for 'exec' command", Resp);
            return;
         elsif not Session.In_Multi then
            Encode_Error ("ERR EXEC without MULTI", Resp);
            return;
         end if;

         declare
            N_Queued : constant Txn_Count_Type   := Session.Txn_Count;
            Saved_Q  : constant Queued_Txn_Array := Session.Txn_Cmds;
            Auth_St  : constant Op_Status :=
              Authorize_Customer_Request
                (Inst.Auth, Inst.Tenants, Session, False, False, Now_Ticks);
            Item     : Encoded_Response;
            Ovf      : Boolean;
         begin
            --  Scrub session transaction state immediately before executing batch
            Session.In_Multi  := False;
            Session.Txn_Count := 0;
            Session.Txn_Cmds  := Empty_Txn_Queue;

            if Auth_St /= Status_OK then
               Encode_Status_Error (Auth_St, Resp);
               return;
            end if;

            if N_Queued = 0 then
               Begin_Array_Header (0, Resp);
               return;
            end if;

            declare
               T       : constant Tenant_ID := Session.Tenant;
               Cost    : constant Work_Unit_Cost :=
                 Estimate_Work_Cost (10 * N_Queued, Wire_Bytes);
               Allowed : Boolean;
            begin
               Try_Admit_Work_And_Network (Inst.Tenants, T, Cost, Wire_Bytes, Allowed);
               if not Allowed then
                  Record_Rejection (Inst.Metrics, T, True);
                  Encode_Status_Error (Status_Rate_Limited, Resp);
                  return;
               end if;
            end;

            Begin_Array_Header (N_Queued, Resp);
            for Q_Idx in 1 .. N_Queued loop
               pragma Loop_Invariant
                 (Instance_Well_Formed (Inst)
                  and then Resp.Len in 1 .. Max_Wire_Resp);
               declare
                  Sub_Cmd : Parsed_Command := (Argc => 0, Args => (others => (others => <>)));
                  Q_Entry : constant Queued_Txn_Cmd := Saved_Q (Q_Idx);
               begin
                  if Q_Entry.Argc in 1 .. Max_Txn_Cmd_Args then
                     Sub_Cmd.Argc := Q_Entry.Argc;
                     for A in 1 .. Q_Entry.Argc loop
                        Sub_Cmd.Args (A).Len := Q_Entry.Args (A).Len;
                        if Q_Entry.Args (A).Len > 0 then
                           for B in 1 .. Q_Entry.Args (A).Len loop
                              Sub_Cmd.Args (A).Bytes (B) := Q_Entry.Args (A).Bytes (B);
                           end loop;
                        end if;
                     end loop;
                     Execute_Core_Command
                       (Inst, Session, Sub_Cmd, Now_Ticks, 0, False, Item);
                  else
                     Encode_Error ("ERR invalid queued command", Item);
                  end if;

                  Append_Response_Slice (Resp, Item, Ovf);
                  if Ovf then
                     Encode_Error ("ERR EXEC batch response exceeds wire limit", Resp);
                     return;
                  end if;
               end;
            end loop;
            return;
         end;
      end if;

      --  4. Queue command when Session.In_Multi is active
      if Session.In_Multi then
         if Arg_Equals_Upper (Verb, "AUTH") or else Arg_Equals_Upper (Verb, "HELLO") then
            Encode_Error ("ERR AUTH/HELLO not allowed inside MULTI", Resp);
            return;
         elsif Session.Txn_Count = Max_Txn_Queue_Depth then
            Session.In_Multi  := False;
            Session.Txn_Count := 0;
            Session.Txn_Cmds  := Empty_Txn_Queue;
            Encode_Error ("EXECABORT Transaction discarded: max queue depth exceeded", Resp);
            return;
         elsif Cmd.Argc > Max_Txn_Cmd_Args then
            Session.In_Multi  := False;
            Session.Txn_Count := 0;
            Session.Txn_Cmds  := Empty_Txn_Queue;
            Encode_Error ("EXECABORT Transaction discarded: too many arguments in queued command", Resp);
            return;
         end if;

         for A in 1 .. Cmd.Argc loop
            if Cmd.Args (A).Len > Max_Key_Len then
               Session.In_Multi  := False;
               Session.Txn_Count := 0;
               Session.Txn_Cmds  := Empty_Txn_Queue;
               Encode_Error ("EXECABORT Transaction discarded: queued arg > 64 bytes", Resp);
               return;
            end if;
         end loop;

         declare
            Slot  : constant Txn_Slot_Index := Session.Txn_Count + 1;
            Entry_C : Queued_Txn_Cmd := Zero_Txn_Cmd;
         begin
            Entry_C.Argc := Cmd.Argc;
            for A in 1 .. Cmd.Argc loop
               Entry_C.Args (A).Len := Cmd.Args (A).Len;
               if Cmd.Args (A).Len > 0 then
                  for B in 1 .. Cmd.Args (A).Len loop
                     Entry_C.Args (A).Bytes (B) := Cmd.Args (A).Bytes (B);
                  end loop;
               end if;
            end loop;
            Session.Txn_Cmds (Slot) := Entry_C;
            Session.Txn_Count       := Slot;
            Encode_Simple_String ("QUEUED", Resp);
            return;
         end;
      end if;

      --  5. Standard immediate execution
      Execute_Core_Command
        (Inst, Session, Cmd, Now_Ticks, Wire_Bytes, True, Resp);
   end Execute_Command;

end NakedKV_Workers;
