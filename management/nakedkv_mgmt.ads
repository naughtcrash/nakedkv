------------------------------------------------------------------------------
--  NakedKV_Mgmt — Authenticated Cloud Provider Appliance Management Plane  --
--  Implements Sections 21, 22, 23 (SPARK_Mode => On)                       --
--  Separate authorization domain from customer data plane; atomic rollback --
--  on provisioning failure; idempotent versioned administrative actions.   --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;       use Interfaces;
with NakedKV_Types;    use NakedKV_Types;
with NakedKV_Tenancy;  use NakedKV_Tenancy;
with NakedKV_Auth;     use NakedKV_Auth;
with NakedKV_Workers;  use NakedKV_Workers;

package NakedKV_Mgmt is
   pragma Preelaborate;

   type Mgmt_State is record
      Config_Version     : Unsigned_64 := 0;
      Last_Idempotency   : Unsigned_64 := 0;
   end record;

   --  Atomic Tenant Provisioning Workflow (Section 22):
   --    1. Verify Provider Admin session (Tenant Admins strictly rejected!).
   --    2. Reserve memory quota & advance monotonic lifecycle epoch.
   --    3. Install tenant RBAC credentials (RO, RW, Tenant_Admin).
   --    4. Activate tenant ONLY if all steps succeed; rollback safely otherwise!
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
     with Pre  => Instance_Well_Formed (Inst)
                  and then Idempotency_Key /= 0
                  and then RO_Secret'Length in 1 .. 256
                  and then RW_Secret'Length in 1 .. 256
                  and then Adm_Secret'Length in 1 .. 256,
          Post => Instance_Well_Formed (Inst)
                  and then (if not Is_Authorized_Provider (Provider_Sess) then
                              Status = Status_Forbidden_Role
                              and then Inst = Inst'Old)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Inst.Tenants.Tenants (Other) =
                                 Inst'Old.Tenants.Tenants (Other)));

   --  Atomic Tenant Deletion Workflow (Sections 18, 19, 21, 23):
   --    1. Verify Provider Admin authorization.
   --    2. Transition tenant to Deleting & immediately revoke credentials.
   --    3. Zeroize and purge every record owned by T across all logical shards.
   --    4. Finalize state to Deleted, releasing reserved capacity while keeping
   --       Epoch monotonic so old sessions/requests can never access a future tenant!
   procedure Delete_Tenant_Atomic
     (Inst          : in out NakedKV_Instance;
      Mgmt          : in out Mgmt_State;
      Provider_Sess : Session_Context;
      T             : Tenant_ID;
      Status        : out Op_Status)
     with Pre  => Instance_Well_Formed (Inst),
          Post => Instance_Well_Formed (Inst)
                  and then (if not Is_Authorized_Provider (Provider_Sess) then
                              Status = Status_Forbidden_Role
                              and then Inst = Inst'Old)
                  and then (if Status = Status_OK then
                              Inst.Tenants.Tenants (T).State = State_Deleted
                              and then Inst.Tenants.Tenants (T).Charged_Slots = 0
                              and then not Inst.Auth.Tenants (T).Installed
                              and then (for all S in Shard_ID =>
                                          (for all I in Slot_Index =>
                                             not (Inst.Shards (S).Slots (I).Occupied
                                                  and then Inst.Shards (S).Slots (I).Owner = T))))
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Inst.Tenants.Tenants (Other) =
                                 Inst'Old.Tenants.Tenants (Other)));

end NakedKV_Mgmt;
