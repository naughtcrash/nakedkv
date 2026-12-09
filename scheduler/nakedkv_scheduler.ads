------------------------------------------------------------------------------
--  NakedKV_Scheduler — Work-Unit, Network Byte-Budget & Weighted DRR       --
--  Implements Sections 10, 11, and Milestone M8 (SPARK_Mode => On)         --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;      use Interfaces;
with NakedKV_Types;   use NakedKV_Types;
with NakedKV_Tenancy; use NakedKV_Tenancy;

package NakedKV_Scheduler is
   pragma Preelaborate;

   subtype Work_Unit_Cost is Positive range 1 .. 10_000;

   --  Weighted Deficit Round-Robin (Shreedhar & Varghese 1996) Scheduler State
   Base_DRR_Quantum : constant := 100;
   Max_DRR_Deficit  : constant := 1_000_000;
   Max_Pending_Reqs : constant := 10_000;

   subtype Deficit_Type is Natural range 0 .. Max_DRR_Deficit;
   subtype Pending_Type is Natural range 0 .. Max_Pending_Reqs;

   type Tenant_Deficit_Array is array (Tenant_ID) of Deficit_Type;
   type Tenant_Pending_Array is array (Tenant_ID) of Pending_Type;

   type DRR_Scheduler is record
      Cursor      : Tenant_ID            := Tenant_ID'First;
      Active_Turn : Boolean              := False;
      Deficits    : Tenant_Deficit_Array := (others => 0);
      Pending     : Tenant_Pending_Array := (others => 0);
   end record;

   --  Shreedhar-Varghese DRR Invariant: idle tenants (Pending = 0) hold 0 deficit
   --  so idle tenants cannot accumulate unbounded burst credits to starve active peers!
   function DRR_Well_Formed (S : DRR_Scheduler) return Boolean is
     (for all T in Tenant_ID =>
        (if S.Pending (T) = 0 then S.Deficits (T) = 0));

   procedure Init_DRR (S : out DRR_Scheduler)
     with Post => DRR_Well_Formed (S)
                  and then (for all T in Tenant_ID => S.Pending (T) = 0);

   procedure Notify_Request_Arrived
     (S       : in out DRR_Scheduler;
      T       : Tenant_ID;
      Admitted : out Boolean)
     with Pre  => DRR_Well_Formed (S),
          Post => DRR_Well_Formed (S)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 S.Pending (Other) = S'Old.Pending (Other)
                                 and then S.Deficits (Other) = S'Old.Deficits (Other)))
                  and then (if Admitted then
                              S.Pending (T) = S'Old.Pending (T) + 1
                            else
                              S = S'Old);

   --  Select next active tenant using Weighted Deficit Round-Robin:
   --    Quantum(T) = Reg.Tenants(T).Weight * Base_DRR_Quantum.
   --    Proves work-conserving selection (Selected_T had Pending > 0) and
   --    strict preservation of DRR_Well_Formed (zero idle burst accumulation!).
   procedure Schedule_Next_DRR
     (S          : in out DRR_Scheduler;
      Reg        : Tenant_Registry;
      Req_Cost   : Work_Unit_Cost;
      Found      : out Boolean;
      Selected_T : out Opt_Tenant_ID)
     with Pre  => DRR_Well_Formed (S)
                  and then Registry_Well_Formed (Reg),
          Post => DRR_Well_Formed (S)
                  and then (if Found then
                              Selected_T in Tenant_ID
                              and then S'Old.Pending (Selected_T) >= 1
                              and then S.Pending (Selected_T) =
                                       S'Old.Pending (Selected_T) - 1
                            else
                              Selected_T = No_Tenant);

   --  Estimate command CPU & network work cost using both command complexity
   --  and payload bytes (Section 10: 32B vs large payload differentiation).
   function Estimate_Work_Cost
     (Base_Units  : Positive;
      Payload_Len : Natural) return Work_Unit_Cost
     with Pre => Base_Units <= 500 and then Payload_Len <= 65_536;

   --  Admit a request against the tenant's token-bucket rate limit,
   --  network byte-bandwidth budget, and CPU work-unit budget, proving
   --  strict cross-tenant non-interference.
   procedure Try_Admit_Work_And_Network
     (Reg        : in out Tenant_Registry;
      T          : Tenant_ID;
      Cost       : Work_Unit_Cost;
      Wire_Bytes : Natural;
      Allowed    : out Boolean)
     with Pre  => Registry_Well_Formed (Reg)
                  and then Wire_Bytes <= 65_536,
          Post => Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then Reg.Tenants (T).Quota_Slots = Reg'Old.Tenants (T).Quota_Slots
                  and then Reg.Tenants (T).Charged_Slots = Reg'Old.Tenants (T).Charged_Slots
                  and then Reg.Tenants (T).State = Reg'Old.Tenants (T).State
                  and then Reg.Tenants (T).Epoch = Reg'Old.Tenants (T).Epoch;

   --  Backwards-compatible wrapper
   procedure Try_Admit_Work
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Cost    : Work_Unit_Cost;
      Allowed : out Boolean)
     with Pre  => Registry_Well_Formed (Reg),
          Post => Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then Reg.Tenants (T).Quota_Slots = Reg'Old.Tenants (T).Quota_Slots
                  and then Reg.Tenants (T).Charged_Slots = Reg'Old.Tenants (T).Charged_Slots
                  and then Reg.Tenants (T).State = Reg'Old.Tenants (T).State
                  and then Reg.Tenants (T).Epoch = Reg'Old.Tenants (T).Epoch;

   --  Periodic token-bucket, network byte-budget & CPU work budget refill
   procedure Refill_Tenant_Budgets
     (Reg          : in out Tenant_Registry;
      Token_Refill : Natural;
      Byte_Refill  : Natural;
      Work_Quantum : Unsigned_64)
     with Pre  => Registry_Well_Formed (Reg)
                  and then Token_Refill <= Max_Rate_Burst
                  and then Byte_Refill <= Max_Net_Byte_Burst,
          Post => Registry_Well_Formed (Reg);

end NakedKV_Scheduler;
