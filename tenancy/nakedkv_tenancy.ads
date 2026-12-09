------------------------------------------------------------------------------
--  NakedKV_Tenancy — Multi-Tenant Lifecycle, Epochs, & Resource Accounting --
--  Implements Sections 8, 9, 10, 19, 23 (SPARK_Mode => On)                 --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;    use Interfaces;
with NakedKV_Types; use NakedKV_Types;

package NakedKV_Tenancy is
   pragma Preelaborate;

   --  Explicit Tenant Lifecycle State Machine (Section 23)
   type Lifecycle_State is
     (State_Unallocated,
      State_Provisioning,
      State_Active,
      State_Suspended,
      State_Resizing,
      State_Migrating,
      State_Draining,
      State_Deleting,
      State_Deleted,
      State_Failed);

   --  Tenant Isolation Deployment Models (Section 9)
   type Isolation_Mode is
     (Mode_A_Shared,
      Mode_B_Dedicated_Resources,
      Mode_C_Dedicated_Server);

   --  Tenant-Local Eviction Policies (Section 8 & 10)
   type Eviction_Policy is
     (Policy_No_Eviction,
      Policy_Tenant_Local_Evict);

   Max_Conns_Per_Tenant : constant := 64;
   Max_Rate_Burst       : constant := 1_000_000;
   Max_Net_Byte_Burst   : constant := 16_777_216; --  16 MiB burst cap

   type Tenant_Descriptor is record
      State              : Lifecycle_State := State_Unallocated;
      Epoch              : Epoch_Type      := 0;
      Mode               : Isolation_Mode  := Mode_A_Shared;
      Eviction           : Eviction_Policy := Policy_No_Eviction;
      Quota_Slots        : Slot_Count_Type := 0;
      Charged_Slots      : Slot_Count_Type := 0;
      Max_Connections    : Natural         := 16;
      Active_Connections : Natural         := 0;
      Rate_Limit_Tokens  : Natural         := 10_000;
      Rate_Burst_Cap     : Natural         := 10_000;
      Net_Byte_Tokens    : Natural         := 1_048_576;
      Net_Byte_Burst_Cap : Natural         := 1_048_576;
      CPU_Work_Budget    : Unsigned_64     := 10_000_000;
      CPU_Work_Consumed  : Unsigned_64     := 0;
      Weight             : Positive        := 10;
      Dedicated_Core     : Core_ID         := 0;
   end record;

   type Tenant_Array is array (Tenant_ID) of Tenant_Descriptor;

   type Tenant_Registry is record
      Tenants        : Tenant_Array;
      Reserved_Total : Slot_Count_Type := 0;
   end record;

   function State_Holds_Reservation (S : Lifecycle_State) return Boolean is
     (S in State_Provisioning | State_Active | State_Suspended
         | State_Resizing | State_Migrating | State_Draining | State_Deleting);

   --  Exact recursive expression function for sum of reserved tenant quotas
   function Sum_Quotas_Up_To
     (Arr  : Tenant_Array;
      Last : Tenant_ID) return Natural
   is
     (if Last = Tenant_ID'First then
        Arr (Tenant_ID'First).Quota_Slots
      else
        Sum_Quotas_Up_To (Arr, Last - 1) + Arr (Last).Quota_Slots)
     with Subprogram_Variant => (Decreases => Last),
          Post => Sum_Quotas_Up_To'Result <= Natural (Last) * Total_System_Slots;

   procedure Lemma_Quotas_Unchanged
     (Old_Arr : Tenant_Array;
      New_Arr : Tenant_Array)
     with Ghost,
          Pre  => (for all T in Tenant_ID =>
                     New_Arr (T).Quota_Slots = Old_Arr (T).Quota_Slots),
          Post => Sum_Quotas_Up_To (New_Arr, Tenant_ID'Last) =
                  Sum_Quotas_Up_To (Old_Arr, Tenant_ID'Last);

   function Descriptor_Well_Formed (D : Tenant_Descriptor) return Boolean is
     (D.Charged_Slots <= D.Quota_Slots
      and then D.Max_Connections <= Max_Conns_Per_Tenant
      and then D.Active_Connections <= D.Max_Connections
      and then D.Rate_Burst_Cap <= Max_Rate_Burst
      and then D.Rate_Limit_Tokens <= D.Rate_Burst_Cap
      and then D.Net_Byte_Burst_Cap <= Max_Net_Byte_Burst
      and then D.Net_Byte_Tokens <= D.Net_Byte_Burst_Cap
      and then D.Weight in 1 .. 100
      and then (if State_Holds_Reservation (D.State) then
                   D.Quota_Slots >= 1
                else
                   D.Quota_Slots = 0 and then D.Charged_Slots = 0));

   --  Global Resource & Lifecycle Isolation Invariant (Section 10, 18, 19)
   function Registry_Well_Formed (Reg : Tenant_Registry) return Boolean is
     ((for all T in Tenant_ID => Descriptor_Well_Formed (Reg.Tenants (T)))
      and then Reg.Reserved_Total = Sum_Quotas_Up_To (Reg.Tenants, Tenant_ID'Last)
      and then Reg.Reserved_Total + System_Reserve_Slots <= Total_System_Slots);

   procedure Init_Registry (Reg : in out Tenant_Registry)
     with Post => Registry_Well_Formed (Reg)
                  and then Reg.Reserved_Total = 0
                  and then (for all T in Tenant_ID =>
                              Reg.Tenants (T).State = State_Unallocated
                              and then Reg.Tenants (T).Charged_Slots = 0);

   --  Step 1 of Provisioning: Reserve capacity & advance monotonic epoch
   procedure Begin_Provision
     (Reg         : in out Tenant_Registry;
      T           : Tenant_ID;
      Quota_Slots : Slot_Count_Type;
      Mode        : Isolation_Mode;
      Eviction    : Eviction_Policy;
      Success     : out Boolean)
     with Pre  => Registry_Well_Formed (Reg),
          Post => Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (if Success then
                              Reg.Tenants (T).State = State_Provisioning
                              and then Reg.Tenants (T).Quota_Slots = Quota_Slots
                              and then Reg.Tenants (T).Charged_Slots = 0
                              and then Reg.Tenants (T).Epoch = Reg'Old.Tenants (T).Epoch + 1
                            else
                              Reg = Reg'Old);

   --  Step 2 of Provisioning: Activate tenant after credentials are installed
   procedure Activate_Tenant
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
     with Pre  => Registry_Well_Formed (Reg),
          Post => Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (if Success then
                              Reg.Tenants (T).State = State_Active
                              and then Reg.Tenants (T).Epoch = Reg'Old.Tenants (T).Epoch
                            else
                              Reg = Reg'Old);

   --  Safe Rollback if Provisioning fails midway (Section 22)
   procedure Rollback_Provision
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
     with Pre  => Registry_Well_Formed (Reg),
          Post => Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (if Success then
                              Reg.Tenants (T).State = State_Failed
                              and then Reg.Tenants (T).Quota_Slots = 0
                              and then Reg.Tenants (T).Charged_Slots = 0);

   procedure Suspend_Tenant
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
     with Pre  => Registry_Well_Formed (Reg),
          Post => Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (if Success then Reg.Tenants (T).State = State_Suspended);

   procedure Resume_Tenant
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
     with Pre  => Registry_Well_Formed (Reg),
          Post => Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (if Success then Reg.Tenants (T).State = State_Active);

   procedure Resize_Tenant_Quota
     (Reg       : in out Tenant_Registry;
      T         : Tenant_ID;
      New_Quota : Slot_Count_Type;
      Success   : out Boolean)
     with Pre  => Registry_Well_Formed (Reg),
          Post => Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (if Success then
                              Reg.Tenants (T).Quota_Slots = New_Quota
                              and then Reg.Tenants (T).Charged_Slots <= Reg.Tenants (T).Quota_Slots);

   procedure Begin_Delete_Tenant
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
     with Pre  => Registry_Well_Formed (Reg),
          Post => Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (if Success then Reg.Tenants (T).State = State_Deleting);

   --  Finalize deletion once storage shards have purged & zeroized all slots of T
   procedure Finalize_Delete_Tenant
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
     with Pre  => Registry_Well_Formed (Reg),
          Post => Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (if Reg'Old.Tenants (T).State = State_Deleting
                               and then Reg'Old.Tenants (T).Charged_Slots = 0
                            then Success)
                  and then (if Success then
                              Reg.Tenants (T).State = State_Deleted
                              and then Reg.Tenants (T).Quota_Slots = 0
                              and then Reg.Tenants (T).Charged_Slots = 0
                              and then Reg.Tenants (T).Epoch = Reg'Old.Tenants (T).Epoch);

   --  Verified Memory Quota Charge (proves Charged_Slots <= Quota_Slots & Non-Interference)
   procedure Try_Charge_Slot
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
     with Pre  => Registry_Well_Formed (Reg),
          Post => Registry_Well_Formed (Reg)
                  and then Reg.Reserved_Total = Reg'Old.Reserved_Total
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then Success =
                             (Reg'Old.Tenants (T).State = State_Active
                              and then Reg'Old.Tenants (T).Charged_Slots <
                                       Reg'Old.Tenants (T).Quota_Slots)
                  and then (if Success then
                              Reg.Tenants (T) =
                                (Reg'Old.Tenants (T) with delta
                                   Charged_Slots => Reg'Old.Tenants (T).Charged_Slots + 1)
                            else
                              Reg = Reg'Old);

   --  Verified Memory Quota Release
   procedure Release_Charged_Slot
     (Reg : in out Tenant_Registry;
      T   : Tenant_ID)
     with Pre  => Registry_Well_Formed (Reg)
                  and then Reg.Tenants (T).Charged_Slots >= 1,
          Post => Registry_Well_Formed (Reg)
                  and then Reg.Reserved_Total = Reg'Old.Reserved_Total
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then Reg.Tenants (T) =
                             (Reg'Old.Tenants (T) with delta
                                Charged_Slots => Reg'Old.Tenants (T).Charged_Slots - 1);

   --  Verified Connection Limit Admission & Release (Section 10 & 11)
   procedure Try_Open_Connection
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Allowed : out Boolean)
     with Pre  => Registry_Well_Formed (Reg),
          Post => Registry_Well_Formed (Reg)
                  and then Reg.Reserved_Total = Reg'Old.Reserved_Total
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (if Allowed then
                              Reg'Old.Tenants (T).State = State_Active
                              and then Reg'Old.Tenants (T).Active_Connections <
                                       Reg'Old.Tenants (T).Max_Connections
                              and then Reg.Tenants (T) =
                                (Reg'Old.Tenants (T) with delta
                                   Active_Connections =>
                                     Reg'Old.Tenants (T).Active_Connections + 1)
                            else
                              Reg = Reg'Old);

   procedure Close_Connection
     (Reg : in out Tenant_Registry;
      T   : Tenant_ID)
     with Pre  => Registry_Well_Formed (Reg),
          Post => Registry_Well_Formed (Reg)
                  and then Reg.Reserved_Total = Reg'Old.Reserved_Total
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)));

end NakedKV_Tenancy;
