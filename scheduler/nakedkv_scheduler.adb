pragma SPARK_Mode (On);

package body NakedKV_Scheduler is

   function Estimate_Work_Cost
     (Base_Units  : Positive;
      Payload_Len : Natural) return Work_Unit_Cost
   is
      --  Charge 1 additional work unit per 32 bytes of key+value payload
      Byte_Units : constant Natural := Payload_Len / 32;
      Raw_Total  : constant Positive := Base_Units + Byte_Units;
   begin
      if Raw_Total > Work_Unit_Cost'Last then
         return Work_Unit_Cost'Last;
      else
         return Raw_Total;
      end if;
   end Estimate_Work_Cost;

   procedure Try_Admit_Work
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Cost    : Work_Unit_Cost;
      Allowed : out Boolean)
   is
      Old_Arr    : constant Tenant_Array := Reg.Tenants with Ghost;
      Avail_Work : Unsigned_64;
   begin
      if Reg.Tenants (T).State /= State_Active then
         Allowed := False;
         return;
      end if;

      if Reg.Tenants (T).Rate_Limit_Tokens < 1 then
         Allowed := False;
         return;
      end if;

      if Reg.Tenants (T).CPU_Work_Consumed >= Reg.Tenants (T).CPU_Work_Budget then
         Allowed := False;
         return;
      end if;

      Avail_Work := Reg.Tenants (T).CPU_Work_Budget - Reg.Tenants (T).CPU_Work_Consumed;
      if Avail_Work < Unsigned_64 (Cost) then
         Allowed := False;
         return;
      end if;

      Reg.Tenants (T).Rate_Limit_Tokens := Reg.Tenants (T).Rate_Limit_Tokens - 1;
      Reg.Tenants (T).CPU_Work_Consumed :=
        Reg.Tenants (T).CPU_Work_Consumed + Unsigned_64 (Cost);
      Lemma_Quotas_Unchanged (Old_Arr, Reg.Tenants);
      Allowed := True;
   end Try_Admit_Work;

   procedure Refill_Tenant_Budgets
     (Reg          : in out Tenant_Registry;
      Token_Refill : Natural;
      Work_Quantum : Unsigned_64)
   is
      Old_Arr : constant Tenant_Array := Reg.Tenants with Ghost;
   begin
      for T in Tenant_ID loop
         pragma Loop_Invariant
           (for all I in Tenant_ID =>
              Descriptor_Well_Formed (Reg.Tenants (I))
              and then Reg.Tenants (I).Quota_Slots = Old_Arr (I).Quota_Slots);

         if Reg.Tenants (T).State = State_Active then
            if Reg.Tenants (T).Rate_Burst_Cap - Reg.Tenants (T).Rate_Limit_Tokens <= Token_Refill then
               Reg.Tenants (T).Rate_Limit_Tokens := Reg.Tenants (T).Rate_Burst_Cap;
            else
               Reg.Tenants (T).Rate_Limit_Tokens :=
                 Reg.Tenants (T).Rate_Limit_Tokens + Token_Refill;
            end if;

            if Reg.Tenants (T).CPU_Work_Consumed <= Work_Quantum then
               Reg.Tenants (T).CPU_Work_Consumed := 0;
            else
               Reg.Tenants (T).CPU_Work_Consumed :=
                 Reg.Tenants (T).CPU_Work_Consumed - Work_Quantum;
            end if;
         end if;
      end loop;
      Lemma_Quotas_Unchanged (Old_Arr, Reg.Tenants);
   end Refill_Tenant_Budgets;

end NakedKV_Scheduler;
