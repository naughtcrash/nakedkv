------------------------------------------------------------------------------
--  NakedKV_Mgmt — Ed25519-Signed Cloud Management, HA & Migration Plane    --
--  Implements Sections 21, 22, 23, 24 & M9, M10, M13, M14 (SPARK_Mode=>On) --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;         use Interfaces;
with NakedKV_Types;      use NakedKV_Types;
with NakedKV_Crypto;     use NakedKV_Crypto;
with NakedKV_Tenancy;    use NakedKV_Tenancy;
with NakedKV_Auth;       use NakedKV_Auth;
with NakedKV_Structures; use NakedKV_Structures;
with NakedKV_PubSub;     use NakedKV_PubSub;
with NakedKV_RESP;       use NakedKV_RESP;
with NakedKV_Workers;    use NakedKV_Workers;

package NakedKV_Mgmt is
   pragma Preelaborate;

   type Mgmt_State is record
      Config_Version         : Unsigned_64    := 0;
      Last_Idempotency       : Unsigned_64    := 0;
      Last_Signed_Nonce      : Unsigned_64    := 0;
      Installed_Image_Seq    : Unsigned_64    := 1;
      Installed_Image_SHA256 : Bytes_32_Array := (others => 0);
   end record;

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
                  and then Mgmt.Last_Signed_Nonce = Mgmt'Old.Last_Signed_Nonce
                  and then (if not Is_Authorized_Provider (Provider_Sess) then
                              Status = Status_Forbidden_Role
                              and then Inst = Inst'Old)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Inst.Tenants.Tenants (Other) =
                                 Inst'Old.Tenants.Tenants (Other)));

   procedure Delete_Tenant_Atomic
     (Inst          : in out NakedKV_Instance;
      Mgmt          : in out Mgmt_State;
      Provider_Sess : Session_Context;
      T             : Tenant_ID;
      Status        : out Op_Status)
     with Pre  => Instance_Well_Formed (Inst),
          Post => Instance_Well_Formed (Inst)
                  and then Mgmt.Last_Signed_Nonce = Mgmt'Old.Last_Signed_Nonce
                  and then (if not Is_Authorized_Provider (Provider_Sess) then
                              Status = Status_Forbidden_Role
                              and then Inst = Inst'Old)
                  and then (if Status = Status_OK then
                              Inst.Tenants.Tenants (T).State = State_Deleted
                              and then Inst.Tenants.Tenants (T).Charged_Slots = 0
                              and then not Inst.Auth.Tenants (T).Installed
                              and then (for all S in Shard_ID =>
                                          (for all I in NakedKV_Types.Slot_Index =>
                                             not (Inst.Shards (S).Slots (I).Occupied
                                                  and then Inst.Shards (S).Slots (I).Owner = T)))
                              and then (for all K in Struct_Index =>
                                          not (Inst.Structures.Objs (K).Occupied
                                               and then Inst.Structures.Objs (K).Owner = T))
                              and then (for all P in PubSub_Index =>
                                          not (Inst.PubSub.Subs (P).Active
                                               and then Inst.PubSub.Subs (P).Tenant = T)))
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Inst.Tenants.Tenants (Other) =
                                 Inst'Old.Tenants.Tenants (Other)));

   --  M8 Resource Policy Configuration (Weight, Max_Connections, Network Byte Cap)
   procedure Configure_Tenant_Resource_Limits
     (Reg            : in out Tenant_Registry;
      T              : Tenant_ID;
      New_Weight     : Positive;
      New_Max_Conns  : Natural;
      New_Byte_Burst : Natural;
      Success        : out Boolean)
     with Pre  => Registry_Well_Formed (Reg),
          Post => Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)));

   --  M9 / M10 / M13 / M14 Cryptographically Signed Management Frame Processor
   --  Executed on Dedicated Management Port :6380 (never on customer port :6379!).
   --  Verifies 64-byte Ed25519 signature + 8-byte monotonic anti-replay nonce.
   procedure Execute_Signed_Management_Frame
     (Inst         : in out NakedKV_Instance;
      Mgmt         : in out Mgmt_State;
      Signed_Frame : Byte_Array;
      Resp         : out Encoded_Response)
     with Pre  => Instance_Well_Formed (Inst)
                  and then Signed_Frame'Length <= 584,
          Post => Instance_Well_Formed (Inst)
                  and then Resp.Len in 1 .. Max_Wire_Resp
                  and then Mgmt.Last_Signed_Nonce >= Mgmt'Old.Last_Signed_Nonce;

end NakedKV_Mgmt;
