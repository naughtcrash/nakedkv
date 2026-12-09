pragma SPARK_Mode (On);

with NakedKV_Engine;  use NakedKV_Engine;
with NakedKV_Metrics; use NakedKV_Metrics;

package body NakedKV_Mgmt is

   procedure Bump_Version (M : in out Mgmt_State; Idem : Unsigned_64) is
   begin
      if M.Config_Version < Unsigned_64'Last then
         M.Config_Version := M.Config_Version + 1;
      end if;
      M.Last_Idempotency := Idem;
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

      --  Idempotent replay check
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

      --  Ensure any residual charged counter is reconciled to 0 before finalization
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

end NakedKV_Mgmt;
