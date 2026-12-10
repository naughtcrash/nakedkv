pragma SPARK_Mode (On);

with NakedKV_Engine;      use NakedKV_Engine;
with NakedKV_Metrics;     use NakedKV_Metrics;
with NakedKV_Sharding;    use NakedKV_Sharding;
with NakedKV_Placement;   use NakedKV_Placement;
with NakedKV_Replication; use NakedKV_Replication;

package body NakedKV_Mgmt is

   procedure Bump_Version (M : in out Mgmt_State; Idem : Unsigned_64)
     with Post => M.Last_Signed_Nonce = M'Old.Last_Signed_Nonce
   is
   begin
      if M.Config_Version < Unsigned_64'Last then
         M.Config_Version := M.Config_Version + 1;
      end if;
      if Idem /= 0 then
         M.Last_Idempotency := Idem;
      end if;
   end Bump_Version;

   procedure Provision_Tenant_Atomic
     (Inst            : in out NakedKV_Instance;
      Mgmt            : in out Mgmt_State;
      Provider_Sess   : Session_Context;
      Idempotency_Key : Unsigned_64;
      T               : Tenant_ID;
      Quota_Slots     : Slot_Count_Type;
      Mode            : Isolation_Mode;
      Eviction        : Eviction_Policy;
      RO_Secret       : Byte_Array;
      RW_Secret       : Byte_Array;
      Adm_Secret      : Byte_Array;
      Status          : out Op_Status)
   is
      Ok_Prov : Boolean;
      Ok_Cred : Boolean;
      Ok_Act  : Boolean;
      Ok_Roll : Boolean;
   begin
      if not Is_Authorized_Provider (Provider_Sess) then
         Status := Status_Forbidden_Role;
         return;
      end if;

      if Mgmt.Last_Idempotency = Idempotency_Key
        and then Inst.Tenants.Tenants (T).State = State_Active
      then
         Status := Status_OK;
         return;
      end if;

      Begin_Provision (Inst.Tenants, T, Quota_Slots, Mode, Eviction, Ok_Prov);
      if not Ok_Prov then
         Status := Status_Quota_Exceeded;
         return;
      end if;

      Install_Or_Rotate_Tenant_Credentials
        (Inst.Auth, T, RO_Secret, RW_Secret, Adm_Secret, Ok_Cred);
      if not Ok_Cred then
         Rollback_Provision (Inst.Tenants, T, Ok_Roll);
         Status := Status_Invalid_Argument;
         return;
      end if;

      Activate_Tenant (Inst.Tenants, T, Ok_Act);
      if not Ok_Act then
         Revoke_Tenant_Credentials (Inst.Auth, T);
         Rollback_Provision (Inst.Tenants, T, Ok_Roll);
         Status := Status_Tenant_Inactive;
         return;
      end if;

      Inst.Placement.Tenants (T) :=
        (Num_Partitions => 1,
         Partition_Node => (others => Inst.Placement.Local_Node),
         Mig_State      => TMig_Local_Active,
         Mig_Target     => Inst.Placement.Local_Node,
         Place_Epoch    => Inst.Tenants.Tenants (T).Epoch);

      Reset_Tenant_Metrics (Inst.Metrics, T);
      Bump_Version (Mgmt, Idempotency_Key);
      Status := Status_OK;
   end Provision_Tenant_Atomic;

   procedure Delete_Tenant_Atomic
     (Inst          : in out NakedKV_Instance;
      Mgmt          : in out Mgmt_State;
      Provider_Sess : Session_Context;
      T             : Tenant_ID;
      Status        : out Op_Status)
   is
      Old_Tenants : constant Tenant_Array := Inst.Tenants.Tenants with Ghost;
      Ok_Del      : Boolean;
      Ok_Fin      : Boolean;
      Purged      : Natural;
   begin
      if not Is_Authorized_Provider (Provider_Sess) then
         Status := Status_Forbidden_Role;
         return;
      end if;

      Begin_Delete_Tenant (Inst.Tenants, T, Ok_Del);
      if not Ok_Del then
         Status := Status_Tenant_Inactive;
         return;
      end if;

      Revoke_Tenant_Credentials (Inst.Auth, T);

      for S in Shard_ID loop
         pragma Loop_Invariant
           (Instance_Well_Formed (Inst)
            and then Inst.Tenants.Tenants (T).State = State_Deleting
            and then not Inst.Auth.Tenants (T).Installed
            and then (for all J in Shard_ID'First .. S =>
                        (if J < S then
                           (for all I in Slot_Index =>
                              not (Inst.Shards (J).Slots (I).Occupied
                                   and then Inst.Shards (J).Slots (I).Owner = T))))
            and then (for all Other in Tenant_ID =>
                        (if Other /= T then
                           Inst.Tenants.Tenants (Other) = Old_Tenants (Other))));
         Purge_Tenant_Shard (Inst.Shards (S), Inst.Tenants, T, Purged);
      end loop;

      Purge_Tenant_Structures (Inst.Structures, Inst.Tenants, T, Purged);
      PubSub_Purge_Tenant (Inst.PubSub, T);

      while Inst.Tenants.Tenants (T).Charged_Slots > 0 loop
         pragma Loop_Variant (Decreases => Inst.Tenants.Tenants (T).Charged_Slots);
         pragma Loop_Invariant
           (Instance_Well_Formed (Inst)
            and then Inst.Tenants.Tenants (T).State = State_Deleting
            and then not Inst.Auth.Tenants (T).Installed
            and then (for all S in Shard_ID =>
                        (for all I in Slot_Index =>
                           not (Inst.Shards (S).Slots (I).Occupied
                                and then Inst.Shards (S).Slots (I).Owner = T)))
            and then (for all K in Struct_Index =>
                        not (Inst.Structures.Objs (K).Occupied
                             and then Inst.Structures.Objs (K).Owner = T))
            and then (for all P in PubSub_Index =>
                        not (Inst.PubSub.Subs (P).Active
                             and then Inst.PubSub.Subs (P).Tenant = T))
            and then (for all Other in Tenant_ID =>
                        (if Other /= T then
                           Inst.Tenants.Tenants (Other) = Old_Tenants (Other))));
         Release_Charged_Slot (Inst.Tenants, T);
      end loop;

      Finalize_Delete_Tenant (Inst.Tenants, T, Ok_Fin);
      pragma Assert (Ok_Fin);
      Bump_Version (Mgmt, 0);
      Status := Status_OK;
   end Delete_Tenant_Atomic;

   procedure Configure_Tenant_Resource_Limits
     (Reg            : in out Tenant_Registry;
      T              : Tenant_ID;
      New_Weight     : Positive;
      New_Max_Conns  : Natural;
      New_Byte_Burst : Natural;
      Success        : out Boolean)
   is
      Old_Arr : constant Tenant_Array := Reg.Tenants with Ghost;
   begin
      if Reg.Tenants (T).State not in State_Active | State_Suspended
        or else New_Weight not in 1 .. 100
        or else New_Max_Conns > Max_Conns_Per_Tenant
        or else New_Max_Conns < Reg.Tenants (T).Active_Connections
        or else New_Byte_Burst > Max_Net_Byte_Burst
      then
         Success := False;
         return;
      end if;

      Reg.Tenants (T).Weight             := New_Weight;
      Reg.Tenants (T).Max_Connections    := New_Max_Conns;
      Reg.Tenants (T).Net_Byte_Burst_Cap := New_Byte_Burst;
      Reg.Tenants (T).Net_Byte_Tokens    := New_Byte_Burst;
      Lemma_Quotas_Unchanged (Old_Arr, Reg.Tenants);
      Success := True;
   end Configure_Tenant_Resource_Limits;

   procedure Parse_Arg_Nat
     (Arg   : Resp_Arg;
      Max_V : Natural;
      Valid : out Boolean;
      Res   : out Natural)
     with Post => (if Valid then Res <= Max_V)
   is
      V   : Value_Type := Empty_Value;
      Ok  : Boolean;
      I64 : Integer_64;
   begin
      Valid := False;
      Res   := 0;
      if Arg.Len not in 1 .. 18 then
         return;
      end if;
      V := Make_Value (Arg.Bytes (1 .. Arg.Len));
      Parse_Int64 (V, Ok, I64);
      if Ok and then I64 >= 0 and then I64 <= Integer_64 (Max_V) then
         Res   := Natural (I64);
         Valid := True;
      end if;
   end Parse_Arg_Nat;

   procedure Parse_Arg_U64
     (Arg   : Resp_Arg;
      Valid : out Boolean;
      Res   : out Unsigned_64)
   is
      V   : Value_Type := Empty_Value;
      Ok  : Boolean;
      I64 : Integer_64;
   begin
      Valid := False;
      Res   := 0;
      if Arg.Len not in 1 .. 19 then
         return;
      end if;
      V := Make_Value (Arg.Bytes (1 .. Arg.Len));
      Parse_Int64 (V, Ok, I64);
      if Ok and then I64 >= 0 then
         Res   := Unsigned_64 (I64);
         Valid := True;
      end if;
   end Parse_Arg_U64;

   procedure Execute_Signed_Management_Frame
     (Inst         : in out NakedKV_Instance;
      Mgmt         : in out Mgmt_State;
      Signed_Frame : Byte_Array;
      Resp         : out Encoded_Response)
   is
      Verified_OK : Boolean;
      Pay_Buf     : Byte_Array (1 .. Max_Mgmt_Payload_Len) := (others => 0);
      Pay_Len     : Natural;
      P_Stat      : Parse_Status;
      Consumed    : Natural;
      Cmd         : Parsed_Command;
      Internal_PS : constant Session_Context :=
        (Authenticated => True,
         Tenant        => No_Tenant,
         Epoch         => 0,
         Cred_Gen      => 0,
         Role          => Role_Provider_Admin,
         Expires_At    => No_Expiration,
         Proto         => Proto_RESP2,
         Conn_ID       => 0,
         In_Multi      => False,
         Txn_Count     => 0,
         Txn_Cmds      => Empty_Txn_Queue);
   begin
      Verify_Signed_Management_Request
        (Provider_PK  => Inst.Auth.Provider_Ed25519_PK,
         Last_Nonce   => Mgmt.Last_Signed_Nonce,
         Signed_Frame => Signed_Frame,
         Verified_OK  => Verified_OK,
         Payload_Out  => Pay_Buf,
         Payload_Len  => Pay_Len);

      if not Verified_OK then
         Encode_Error ("NOAUTH Invalid Ed25519 signature or replayed nonce", Resp);
         return;
      end if;

      Parse_Next_Frame (Pay_Buf (1 .. Pay_Len), P_Stat, Consumed, Cmd);
      Pay_Buf := (others => 0);

      if P_Stat /= Parse_OK then
         Zeroize_Command (Cmd);
         Encode_Error ("ERR Malformed management command payload", Resp);
         return;
      end if;

      declare
         Verb : constant Resp_Arg := Cmd.Args (1);
      begin
         if Arg_Equals_Upper (Verb, "PING") then
            Encode_Simple_String ("MGMT_PONG", Resp);

         elsif Arg_Equals_Upper (Verb, "NODESTATUS") then
            Encode_Integer (Integer_64 (Inst.Repl.Applied_Seq_No and 16#7FFF_FFFF#), Resp);

         --  PROVISION <tid> <quota> <ro> <rw> <adm>
         elsif Arg_Equals_Upper (Verb, "PROVISION") and then Cmd.Argc = 6 then
            declare
               Ok_T, Ok_Q : Boolean;
               T_Nat, Q_N : Natural;
               St         : Op_Status;
            begin
               Parse_Arg_Nat (Cmd.Args (2), Max_Tenants, Ok_T, T_Nat);
               Parse_Arg_Nat (Cmd.Args (3), Total_System_Slots, Ok_Q, Q_N);
               if Ok_T and then T_Nat >= 1 and then Ok_Q and then Q_N >= 1
                 and then Cmd.Args (4).Len in 1 .. 256
                 and then Cmd.Args (5).Len in 1 .. 256
                 and then Cmd.Args (6).Len in 1 .. 256
               then
                  Provision_Tenant_Atomic
                    (Inst            => Inst,
                     Mgmt            => Mgmt,
                     Provider_Sess   => Internal_PS,
                     Idempotency_Key => Mgmt.Last_Signed_Nonce,
                     T               => Tenant_ID (T_Nat),
                     Quota_Slots     => Q_N,
                     Mode            => Mode_A_Shared,
                     Eviction        => Policy_Tenant_Local_Evict,
                     RO_Secret       => Cmd.Args (4).Bytes (1 .. Cmd.Args (4).Len),
                     RW_Secret       => Cmd.Args (5).Bytes (1 .. Cmd.Args (5).Len),
                     Adm_Secret      => Cmd.Args (6).Bytes (1 .. Cmd.Args (6).Len),
                     Status          => St);
                  if St = Status_OK then
                     Encode_Simple_String ("OK", Resp);
                  else
                     Encode_Error ("ERR Provision failed (quota or state)", Resp);
                  end if;
               else
                  Encode_Error ("ERR Invalid PROVISION arguments", Resp);
               end if;
            end;

         --  SUSPEND <tid> / RESUME <tid> / DELETE <tid>
         elsif (Arg_Equals_Upper (Verb, "SUSPEND")
                or else Arg_Equals_Upper (Verb, "RESUME")
                or else Arg_Equals_Upper (Verb, "DELETE"))
           and then Cmd.Argc = 2
         then
            declare
               Ok_T  : Boolean;
               T_Nat : Natural;
               Ok_Op : Boolean := False;
               St    : Op_Status;
            begin
               Parse_Arg_Nat (Cmd.Args (2), Max_Tenants, Ok_T, T_Nat);
               if Ok_T and then T_Nat >= 1 then
                  if Arg_Equals_Upper (Verb, "SUSPEND") then
                     Suspend_Tenant (Inst.Tenants, Tenant_ID (T_Nat), Ok_Op);
                  elsif Arg_Equals_Upper (Verb, "RESUME") then
                     Resume_Tenant (Inst.Tenants, Tenant_ID (T_Nat), Ok_Op);
                  else
                     Delete_Tenant_Atomic
                       (Inst, Mgmt, Internal_PS, Tenant_ID (T_Nat), St);
                     Ok_Op := (St = Status_OK);
                  end if;
               end if;
               if Ok_Op then
                  Bump_Version (Mgmt, Mgmt.Last_Signed_Nonce);
                  Encode_Simple_String ("OK", Resp);
               else
                  Encode_Error ("ERR Lifecycle transition rejected", Resp);
               end if;
            end;

         --  RESIZE <tid> <new_quota>
         elsif Arg_Equals_Upper (Verb, "RESIZE") and then Cmd.Argc = 3 then
            declare
               Ok_T, Ok_Q : Boolean;
               T_Nat, Q_N : Natural;
               Ok_Op      : Boolean := False;
            begin
               Parse_Arg_Nat (Cmd.Args (2), Max_Tenants, Ok_T, T_Nat);
               Parse_Arg_Nat (Cmd.Args (3), Total_System_Slots, Ok_Q, Q_N);
               if Ok_T and then T_Nat >= 1 and then Ok_Q and then Q_N >= 1 then
                  Resize_Tenant_Quota (Inst.Tenants, Tenant_ID (T_Nat), Q_N, Ok_Op);
               end if;
               if Ok_Op then
                  Bump_Version (Mgmt, Mgmt.Last_Signed_Nonce);
                  Encode_Simple_String ("OK", Resp);
               else
                  Encode_Error ("ERR Quota resize rejected", Resp);
               end if;
            end;

         --  ROTATE <tid> <ro> <rw> <adm>
         elsif Arg_Equals_Upper (Verb, "ROTATE") and then Cmd.Argc = 5 then
            declare
               Ok_T  : Boolean;
               T_Nat : Natural;
               Ok_Op : Boolean := False;
            begin
               Parse_Arg_Nat (Cmd.Args (2), Max_Tenants, Ok_T, T_Nat);
               if Ok_T and then T_Nat >= 1
                 and then Cmd.Args (3).Len in 1 .. 256
                 and then Cmd.Args (4).Len in 1 .. 256
                 and then Cmd.Args (5).Len in 1 .. 256
               then
                  Install_Or_Rotate_Tenant_Credentials
                    (Inst.Auth, Tenant_ID (T_Nat),
                     Cmd.Args (3).Bytes (1 .. Cmd.Args (3).Len),
                     Cmd.Args (4).Bytes (1 .. Cmd.Args (4).Len),
                     Cmd.Args (5).Bytes (1 .. Cmd.Args (5).Len),
                     Ok_Op);
               end if;
               if Ok_Op then
                  Bump_Version (Mgmt, Mgmt.Last_Signed_Nonce);
                  Encode_Simple_String ("OK", Resp);
               else
                  Encode_Error ("ERR Credential rotation failed", Resp);
               end if;
            end;

         --  CONFIGM8 <tid> <weight> <max_conns> <net_byte_burst>
         elsif Arg_Equals_Upper (Verb, "CONFIGM8") and then Cmd.Argc = 5 then
            declare
               Ok_T, Ok_W, Ok_C, Ok_B : Boolean;
               T_N, W_N, C_N, B_N     : Natural;
               Ok_Op                  : Boolean := False;
            begin
               Parse_Arg_Nat (Cmd.Args (2), Max_Tenants, Ok_T, T_N);
               Parse_Arg_Nat (Cmd.Args (3), 100, Ok_W, W_N);
               Parse_Arg_Nat (Cmd.Args (4), Max_Conns_Per_Tenant, Ok_C, C_N);
               Parse_Arg_Nat (Cmd.Args (5), Max_Net_Byte_Burst, Ok_B, B_N);
               if Ok_T and then T_N >= 1
                 and then Ok_W and then W_N >= 1
                 and then Ok_C and then Ok_B
               then
                  Configure_Tenant_Resource_Limits
                    (Inst.Tenants, Tenant_ID (T_N), W_N, C_N, B_N, Ok_Op);
               end if;
               if Ok_Op then
                  Bump_Version (Mgmt, Mgmt.Last_Signed_Nonce);
                  Encode_Simple_String ("OK", Resp);
               else
                  Encode_Error ("ERR CONFIGM8 invalid limits", Resp);
               end if;
            end;

         --  METRICS <tid>: return total tenant ops (reads + writes) as integer
         elsif Arg_Equals_Upper (Verb, "METRICS") and then Cmd.Argc = 2 then
            declare
               Ok_T  : Boolean;
               T_Nat : Natural;
            begin
               Parse_Arg_Nat (Cmd.Args (2), Max_Tenants, Ok_T, T_Nat);
               if Ok_T and then T_Nat >= 1 then
                  declare
                     M : constant Tenant_Metrics :=
                       Inst.Metrics.Tenants (Tenant_ID (T_Nat));
                     Tot : constant Unsigned_64 :=
                       (M.Read_Ops and 16#3FFF_FFFF#) + (M.Write_Ops and 16#3FFF_FFFF#);
                  begin
                     Encode_Integer (Integer_64 (Tot), Resp);
                  end;
               else
                  Encode_Error ("ERR Invalid tenant id", Resp);
               end if;
            end;

         --  M13 HA: SETROLE <STANDALONE|PRIMARY|REPLICA|FENCED> <epoch> <token>
         elsif Arg_Equals_Upper (Verb, "SETROLE") and then Cmd.Argc = 4 then
            declare
               Ok_E, Ok_K : Boolean;
               Ep, Tok    : Unsigned_64;
               Role       : Node_Role := Role_Standalone_Volatile;
               Role_OK    : Boolean   := True;
               Acc        : Boolean;
            begin
               if Arg_Equals_Upper (Cmd.Args (2), "PRIMARY") then
                  Role := Role_Primary;
               elsif Arg_Equals_Upper (Cmd.Args (2), "REPLICA") then
                  Role := Role_Replica;
               elsif Arg_Equals_Upper (Cmd.Args (2), "FENCED") then
                  Role := Role_Fenced_Off;
               elsif Arg_Equals_Upper (Cmd.Args (2), "STANDALONE") then
                  Role := Role_Standalone_Volatile;
               else
                  Role_OK := False;
               end if;

               Parse_Arg_U64 (Cmd.Args (3), Ok_E, Ep);
               Parse_Arg_U64 (Cmd.Args (4), Ok_K, Tok);

               if Role_OK and then Ok_E and then Ok_K then
                  Configure_Replication_Role (Inst.Repl, Role, Ep, Tok, Acc);
                  if Acc then
                     Encode_Simple_String ("OK", Resp);
                  else
                     Encode_Error ("ERR Stale epoch or fencing token rejected", Resp);
                  end if;
               else
                  Encode_Error ("ERR Invalid SETROLE syntax", Resp);
               end if;
            end;

         --  M13 HA: FENCE <higher_token>
         elsif Arg_Equals_Upper (Verb, "FENCE") and then Cmd.Argc = 2 then
            declare
               Ok_K : Boolean;
               Tok  : Unsigned_64;
            begin
               Parse_Arg_U64 (Cmd.Args (2), Ok_K, Tok);
               if Ok_K then
                  Fence_Deposed_Node (Inst.Repl, Tok);
                  Encode_Simple_String ("OK", Resp);
               else
                  Encode_Error ("ERR Invalid FENCE token", Resp);
               end if;
            end;

         --  M13 HA: PULLREPL <seq_no> -> encodes "S|<tid>|<key>|<val>" or "$-1"
         elsif Arg_Equals_Upper (Verb, "PULLREPL") and then Cmd.Argc = 2 then
            declare
               Ok_S  : Boolean;
               Seq   : Unsigned_64;
               Found : Boolean;
               Rec   : Replication_Record;
            begin
               Parse_Arg_U64 (Cmd.Args (2), Ok_S, Seq);
               if not Ok_S then
                  Encode_Error ("ERR Invalid seq", Resp);
               else
                  Fetch_Log_By_Seq (Inst.Repl, Seq, Found, Rec);
                  if not Found then
                     Encode_Null_Bulk (Resp);
                  else
                     --  Pack compact binary record:
                     --  [OpChar(1B) | TenantID(1B) | KeyLen(1B) | KeyBytes | ValBytes]
                     declare
                        Out_V : Value_Type := Empty_Value;
                        KL    : constant Natural := Rec.Key.Len;
                        VL    : constant Natural :=
                          (if KL + 3 + Rec.Val.Len <= Max_Val_Len
                           then Rec.Val.Len
                           else Max_Val_Len - KL - 3);
                     begin
                        Out_V.Bytes (1) :=
                          (case Rec.Op is
                              when ROp_Set          => Character'Pos ('S'),
                              when ROp_Del          => Character'Pos ('D'),
                              when ROp_Flush_Tenant => Character'Pos ('F'),
                              when ROp_None         => Character'Pos ('N'));
                        Out_V.Bytes (2) := Byte (Rec.Tenant);
                        Out_V.Bytes (3) := Byte (KL);
                        for I in 1 .. KL loop
                           Out_V.Bytes (3 + I) := Rec.Key.Bytes (I);
                        end loop;
                        if VL > 0 then
                           for I in 1 .. VL loop
                              Out_V.Bytes (3 + KL + I) := Rec.Val.Bytes (I);
                           end loop;
                        end if;
                        Out_V.Len := 3 + KL + VL;
                        Encode_Bulk_Value (Out_V, Resp);
                     end;
                  end if;
               end if;
            end;

         --  M13 HA: APPLYREPL <epoch> <token> <seq> <packed_record>
         elsif Arg_Equals_Upper (Verb, "APPLYREPL") and then Cmd.Argc = 5 then
            declare
               Ok_E, Ok_K, Ok_S : Boolean;
               Ep, Tok, Seq     : Unsigned_64;
               Acc              : Boolean;
               Pkt              : constant Resp_Arg := Cmd.Args (5);
            begin
               Parse_Arg_U64 (Cmd.Args (2), Ok_E, Ep);
               Parse_Arg_U64 (Cmd.Args (3), Ok_K, Tok);
               Parse_Arg_U64 (Cmd.Args (4), Ok_S, Seq);
               if Ok_E and then Ok_K and then Ok_S and then Pkt.Len >= 4 then
                  declare
                     Op_B : constant Byte    := Pkt.Bytes (1);
                     T_B  : constant Natural := Natural (Pkt.Bytes (2));
                     KL   : constant Natural := Natural (Pkt.Bytes (3));
                  begin
                     if T_B in 1 .. Max_Tenants
                       and then KL in 1 .. Max_Key_Len
                       and then 3 + KL <= Pkt.Len
                     then
                        Validate_And_Advance_Replica (Inst.Repl, Ep, Tok, Seq, Acc);
                        if not Acc then
                           Encode_Error ("ERR Replica rejected stale/out-of-order stream", Resp);
                        else
                           declare
                              T   : constant Tenant_ID := Tenant_ID (T_B);
                              Key : constant Key_Type  := Make_Key (Pkt.Bytes (4 .. 3 + KL));
                              VL  : constant Natural   := Pkt.Len - (3 + KL);
                              Val : constant Value_Type :=
                                (if VL = 0 then Empty_Value
                                 else Make_Value (Pkt.Bytes (4 + KL .. 3 + KL + VL)));
                              Shd : constant Shard_ID :=
                                Resolve_Logical_Shard (Inst.Routing, T, Key);
                              St  : Op_Status;
                              Ev  : Boolean;
                              Rm  : Boolean;
                              Prg : Natural;
                           begin
                              if Op_B = Character'Pos ('S') then
                                 Engine_Set (Inst.Shards (Shd), Inst.Tenants, T, Key, Val,
                                             No_Expiration, St, Ev);
                              elsif Op_B = Character'Pos ('D') then
                                 Engine_Del (Inst.Shards (Shd), Inst.Tenants, T, Key, Rm);
                              elsif Op_B = Character'Pos ('F') then
                                 for S in Shard_ID loop
                                    pragma Loop_Invariant (Instance_Well_Formed (Inst));
                                    Purge_Tenant_Shard (Inst.Shards (S), Inst.Tenants, T, Prg);
                                 end loop;
                                 Purge_Tenant_Structures (Inst.Structures, Inst.Tenants, T, Prg);
                              end if;
                              Encode_Simple_String ("OK", Resp);
                           end;
                        end if;
                     else
                        Encode_Error ("ERR Corrupt packed replication record", Resp);
                     end if;
                  end;
               else
                  Encode_Error ("ERR Invalid APPLYREPL args", Resp);
               end if;
            end;

         --  M14 Distributed Sharding: SETPARTITIONS <tid> <n0> <n1> <n2> <n3>
         elsif Arg_Equals_Upper (Verb, "SETPARTITIONS") and then Cmd.Argc = 6 then
            declare
               Ok_T, Ok0, Ok1, Ok2, Ok3 : Boolean;
               TN, N0, N1, N2, N3       : Natural;
            begin
               Parse_Arg_Nat (Cmd.Args (2), Max_Tenants, Ok_T, TN);
               Parse_Arg_Nat (Cmd.Args (3), Max_Cluster_Nodes, Ok0, N0);
               Parse_Arg_Nat (Cmd.Args (4), Max_Cluster_Nodes, Ok1, N1);
               Parse_Arg_Nat (Cmd.Args (5), Max_Cluster_Nodes, Ok2, N2);
               Parse_Arg_Nat (Cmd.Args (6), Max_Cluster_Nodes, Ok3, N3);
               if Ok_T and then TN >= 1
                 and then Ok0 and then N0 >= 1
                 and then Ok1 and then N1 >= 1
                 and then Ok2 and then N2 >= 1
                 and then Ok3 and then N3 >= 1
               then
                  Configure_Distributed_Partitions
                    (Inst.Placement, Tenant_ID (TN), 4,
                     (0 => Node_ID (N0),
                      1 => Node_ID (N1),
                      2 => Node_ID (N2),
                      3 => Node_ID (N3)));
                  Encode_Simple_String ("OK", Resp);
               else
                  Encode_Error ("ERR Invalid SETPARTITIONS args", Resp);
               end if;
            end;

         --  M14 Live Tenant Migration: MIGFREEZE <tid> <target_node>
         elsif Arg_Equals_Upper (Verb, "MIGFREEZE") and then Cmd.Argc = 3 then
            declare
               Ok_T, Ok_N : Boolean;
               TN, NN     : Natural;
               Ok_Op      : Boolean := False;
            begin
               Parse_Arg_Nat (Cmd.Args (2), Max_Tenants, Ok_T, TN);
               Parse_Arg_Nat (Cmd.Args (3), Max_Cluster_Nodes, Ok_N, NN);
               if Ok_T and then TN >= 1 and then Ok_N and then NN >= 1 then
                  Freeze_Tenant_For_Migration
                    (Inst.Placement, Tenant_ID (TN), Node_ID (NN), Ok_Op);
               end if;
               if Ok_Op then
                  Encode_Simple_String ("OK", Resp);
               else
                  Encode_Error ("ERR MIGFREEZE rejected", Resp);
               end if;
            end;

         --  M14 Live Tenant Migration: EXPORTSLOT <tid> <global_idx 1..1024>
         elsif Arg_Equals_Upper (Verb, "EXPORTSLOT") and then Cmd.Argc = 3 then
            declare
               Ok_T, Ok_I : Boolean;
               TN, GIdx   : Natural;
            begin
               Parse_Arg_Nat (Cmd.Args (2), Max_Tenants, Ok_T, TN);
               Parse_Arg_Nat (Cmd.Args (3), Total_System_Slots, Ok_I, GIdx);
               if Ok_T and then TN >= 1 and then Ok_I and then GIdx >= 1 then
                  declare
                     Shd : constant Shard_ID :=
                       Shard_ID ((GIdx - 1) / Max_Slots_Per_Shard);
                     Slt : constant Slot_Index :=
                       Slot_Index (((GIdx - 1) mod Max_Slots_Per_Shard) + 1);
                     Ent : constant Slot_Entry := Inst.Shards (Shd).Slots (Slt);
                  begin
                     --  STRICT TENANT ISOLATION: export ONLY if Ent.Owner = TN!
                     if Ent.Occupied and then Ent.Owner = Tenant_ID (TN) then
                        declare
                           Out_V : Value_Type := Empty_Value;
                           KL    : constant Natural := Ent.Key.Len;
                           VL    : constant Natural :=
                             (if 1 + KL + Ent.Val.Len <= Max_Val_Len
                              then Ent.Val.Len
                              else Max_Val_Len - 1 - KL);
                        begin
                           Out_V.Bytes (1) := Byte (KL);
                           for I in 1 .. KL loop
                              Out_V.Bytes (1 + I) := Ent.Key.Bytes (I);
                           end loop;
                           if VL > 0 then
                              for I in 1 .. VL loop
                                 Out_V.Bytes (1 + KL + I) := Ent.Val.Bytes (I);
                              end loop;
                           end if;
                           Out_V.Len := 1 + KL + VL;
                           Encode_Bulk_Value (Out_V, Resp);
                        end;
                     else
                        Encode_Null_Bulk (Resp);
                     end if;
                  end;
               else
                  Encode_Error ("ERR Invalid EXPORTSLOT args", Resp);
               end if;
            end;

         --  M14 Live Tenant Migration: IMPORTKEY <tid> <packed_kv>
         elsif Arg_Equals_Upper (Verb, "IMPORTKEY") and then Cmd.Argc = 3 then
            declare
               Ok_T : Boolean;
               TN   : Natural;
               Pkt  : constant Resp_Arg := Cmd.Args (3);
            begin
               Parse_Arg_Nat (Cmd.Args (2), Max_Tenants, Ok_T, TN);
               if Ok_T and then TN >= 1 and then Pkt.Len >= 2 then
                  declare
                     KL : constant Natural := Natural (Pkt.Bytes (1));
                  begin
                     if KL in 1 .. Max_Key_Len and then 1 + KL <= Pkt.Len then
                        declare
                           T   : constant Tenant_ID := Tenant_ID (TN);
                           Key : constant Key_Type  := Make_Key (Pkt.Bytes (2 .. 1 + KL));
                           VL  : constant Natural   := Pkt.Len - (1 + KL);
                           Val : constant Value_Type :=
                             (if VL = 0 then Empty_Value
                              else Make_Value (Pkt.Bytes (2 + KL .. 1 + KL + VL)));
                           Shd : constant Shard_ID :=
                             Resolve_Logical_Shard (Inst.Routing, T, Key);
                           St  : Op_Status;
                           Ev  : Boolean;
                        begin
                           Engine_Set (Inst.Shards (Shd), Inst.Tenants, T, Key, Val,
                                       No_Expiration, St, Ev);
                           if St = Status_OK then
                              Encode_Simple_String ("OK", Resp);
                           else
                              Encode_Error ("ERR IMPORTKEY quota/state rejected", Resp);
                           end if;
                        end;
                     else
                        Encode_Error ("ERR Corrupt IMPORTKEY payload", Resp);
                     end if;
                  end;
               else
                  Encode_Error ("ERR Invalid IMPORTKEY args", Resp);
               end if;
            end;

         --  M14 Live Tenant Migration: MIGCOMPLETE <tid> <target_node>
         --    Cuts over routing to Target_Node AND zeroizes/purges source shards!
         elsif Arg_Equals_Upper (Verb, "MIGCOMPLETE") and then Cmd.Argc = 3 then
            declare
               Ok_T, Ok_N : Boolean;
               TN, NN     : Natural;
               Ok_Op      : Boolean := False;
               Purged     : Natural;
            begin
               Parse_Arg_Nat (Cmd.Args (2), Max_Tenants, Ok_T, TN);
               Parse_Arg_Nat (Cmd.Args (3), Max_Cluster_Nodes, Ok_N, NN);
               if Ok_T and then TN >= 1 and then Ok_N and then NN >= 1 then
                  Complete_Tenant_Migration_Source
                    (Inst.Placement, Tenant_ID (TN), Node_ID (NN), Ok_Op);
                  if Ok_Op then
                     for S in Shard_ID loop
                        pragma Loop_Invariant (Instance_Well_Formed (Inst));
                        Purge_Tenant_Shard
                          (Inst.Shards (S), Inst.Tenants, Tenant_ID (TN), Purged);
                     end loop;
                     Purge_Tenant_Structures
                       (Inst.Structures, Inst.Tenants, Tenant_ID (TN), Purged);
                     PubSub_Purge_Tenant (Inst.PubSub, Tenant_ID (TN));
                  end if;
               end if;
               if Ok_Op then
                  Bump_Version (Mgmt, Mgmt.Last_Signed_Nonce);
                  Encode_Simple_String ("OK", Resp);
               else
                  Encode_Error ("ERR MIGCOMPLETE rejected", Resp);
               end if;
            end;

         --  M10 / Section 17 & 21 Signed Software Update Verification:
         --    VERIFYUPDATE <104B_binary_manifest>
         elsif Arg_Equals_Upper (Verb, "VERIFYUPDATE") and then Cmd.Argc = 2 then
            if Cmd.Args (2).Len /= Update_Manifest_Len then
               Encode_Error ("ERR Update manifest must be 104 bytes", Resp);
            else
               declare
                  M_In    : constant Bytes_104_Array :=
                    Cmd.Args (2).Bytes (1 .. Update_Manifest_Len);
                  Img_H   : Bytes_32_Array;
                  Upd_OK  : Boolean;
               begin
                  Verify_Signed_Update_Manifest
                    (Provider_PK    => Inst.Auth.Provider_Ed25519_PK,
                     Installed_Seq  => Mgmt.Installed_Image_Seq,
                     Manifest_In    => M_In,
                     Image_Hash_Out => Img_H,
                     Verified_OK    => Upd_OK);
                  if Upd_OK then
                     Mgmt.Installed_Image_SHA256 := Img_H;
                     Bump_Version (Mgmt, Mgmt.Last_Signed_Nonce);
                     Encode_Integer
                       (Integer_64 (Mgmt.Installed_Image_Seq and 16#7FFF_FFFF#), Resp);
                  else
                     Encode_Error
                       ("NOAUTH Invalid Ed25519 update signature or rollback build sequence",
                        Resp);
                  end if;
               end;
            end if;

         else
            Encode_Error ("ERR Unknown signed management command", Resp);
         end if;
      end;

      Zeroize_Command (Cmd);
   end Execute_Signed_Management_Frame;

end NakedKV_Mgmt;
