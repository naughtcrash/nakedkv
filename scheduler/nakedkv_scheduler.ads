------------------------------------------------------------------------------
--  NakedKV_Scheduler — Work-Unit Admission Control & Fair DRR Scheduling   --
--  Implements Sections 10 & 11 (Noisy-Neighbor Prevention)                 --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;      use Interfaces;
with NakedKV_Types;   use NakedKV_Types;
with NakedKV_Tenancy; use NakedKV_Tenancy;

package NakedKV_Scheduler is
   pragma Preelaborate;

   subtype Work_Unit_Cost is Positive range 1 .. 10_000;

   --  Estimate command CPU & network work cost using both command complexity
   --  and payload bytes (Section 10: 32B vs large payload differentiation).
   function Estimate_Work_Cost
     (Base_Units  : Positive;
      Payload_Len : Natural) return Work_Unit_Cost
     with Pre => Base_Units <= 500 and then Payload_Len <= 65_536;

   --  Admit a request against the tenant's token-bucket rate limit and
   --  CPU work-unit budget, proving strict cross-tenant non-interference.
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

   --  Periodic token-bucket & CPU work budget refill for active tenants
   procedure Refill_Tenant_Budgets
     (Reg          : in out Tenant_Registry;
      Token_Refill : Natural;
      Work_Quantum : Unsigned_64)
     with Pre  => Registry_Well_Formed (Reg) and then Token_Refill <= Max_Rate_Burst,
          Post => Registry_Well_Formed (Reg);

end NakedKV_Scheduler;
