pragma SPARK_Mode (On);

package body NakedKV_Scheduler is

   function Next_Tenant (T : Tenant_ID) return Tenant_ID is
     (if T = Tenant_ID'Last then Tenant_ID'First else T + 1);

   procedure Init_DRR (S : out DRR_Scheduler) is
   begin
      S := (Cursor      => Tenant_ID'First,
            Active_Turn => False,
            Deficits    => (others => 0),
            Pending     => (others => 0));
   end Init_DRR;

   procedure Notify_Request_Arrived
     (S        : in out DRR_Scheduler;
      T        : Tenant_ID;
      Admitted : out Boolean)
   is
   begin
      if S.Pending (T) >= Max_Pending_Reqs then
         Admitted := False;
         return;
      end if;
      S.Pending (T) := S.Pending (T) + 1;
      Admitted      := True;
   end Notify_Request_Arrived;

   procedure Schedule_Next_DRR
     (S          : in out DRR_Scheduler;
      Reg        : Tenant_Registry;
      Req_Cost   : Work_Unit_Cost;
      Found      : out Boolean;
      Selected_T : out Opt_Tenant_ID)
   is
      Old_Pending : constant Tenant_Pending_Array := S.Pending with Ghost;
      Cur         : Tenant_ID := S.Cursor;
      Quantum     : Positive;
   begin
      Found      := False;
      Selected_T := No_Tenant;

      --  Up to 12 passes guarantees that even a weight=1 tenant (quantum=100)
      --  accumulates >= 10,000 deficit (Work_Unit_Cost'Last) when active.
      for Step in 1 .. Max_Tenants * 12 loop
         pragma Loop_Invariant
           (DRR_Well_Formed (S)
            and then S.Pending = Old_Pending);

         if S.Pending (Cur) > 0 then
            if not S.Active_Turn then
               Quantum := Reg.Tenants (Cur).Weight * Base_DRR_Quantum;
               if Max_DRR_Deficit - S.Deficits (Cur) <= Quantum then
                  S.Deficits (Cur) := Max_DRR_Deficit;
               else
                  S.Deficits (Cur) := S.Deficits (Cur) + Quantum;
               end if;
            end if;

            if S.Deficits (Cur) >= Req_Cost then
               S.Deficits (Cur) := S.Deficits (Cur) - Req_Cost;
               S.Pending (Cur)  := S.Pending (Cur) - 1;
               if S.Pending (Cur) = 0 then
                  --  Idle reset preserves Shreedhar-Varghese DRR fairness!
                  S.Deficits (Cur) := 0;
                  S.Active_Turn    := False;
                  S.Cursor         := Next_Tenant (Cur);
               elsif S.Deficits (Cur) >= Req_Cost then
                  S.Active_Turn := True;
                  S.Cursor      := Cur;
               else
                  S.Active_Turn := False;
                  S.Cursor      := Next_Tenant (Cur);
               end if;
               Selected_T := Cur;
               Found      := True;
               return;
            end if;
            S.Active_Turn := False;
         else
            S.Deficits (Cur) := 0;
            S.Active_Turn    := False;
         end if;

         Cur := Next_Tenant (Cur);
      end loop;

      S.Cursor := Cur;
   end Schedule_Next_DRR;

   function Estimate_Work_Cost
     (Base_Units  : Positive;
      Payload_Len : Natural) return Work_Unit_Cost
   is
      Byte_Units : constant Natural := Payload_Len / 32;
      Raw_Total  : constant Positive := Base_Units + Byte_Units;
   begin
      if Raw_Total > Work_Unit_Cost'Last then
         return Work_Unit_Cost'Last;
      else
         return Raw_Total;
      end if;
   end Estimate_Work_Cost;

   procedure Try_Admit_Work_And_Network
     (Reg        : in out Tenant_Registry;
      T          : Tenant_ID;
      Cost       : Work_Unit_Cost;
      Wire_Bytes : Natural;
      Allowed    : out Boolean)
   is
      Old_Arr    : constant Tenant_Array := Reg.Tenants with Ghost;
      Avail_Work : Unsigned_64;
   begin
      if Reg.Tenants (T).State /= State_Active then
         Allowed := False;
         return;
      end if;

      if Reg.Tenants (T).Rate_Limit_Tokens < 1
        or else Reg.Tenants (T).Net_Byte_Tokens < Wire_Bytes
      then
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
      Reg.Tenants (T).Net_Byte_Tokens   := Reg.Tenants (T).Net_Byte_Tokens - Wire_Bytes;
      Reg.Tenants (T).CPU_Work_Consumed :=
        Reg.Tenants (T).CPU_Work_Consumed + Unsigned_64 (Cost);
      Lemma_Quotas_Unchanged (Old_Arr, Reg.Tenants);
      Allowed := True;
   end Try_Admit_Work_And_Network;

   procedure Try_Admit_Work
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Cost    : Work_Unit_Cost;
      Allowed : out Boolean)
   is
   begin
      Try_Admit_Work_And_Network (Reg, T, Cost, 0, Allowed);
   end Try_Admit_Work;

   procedure Refill_Tenant_Budgets
     (Reg          : in out Tenant_Registry;
      Token_Refill : Natural;
      Byte_Refill  : Natural;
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

            if Reg.Tenants (T).Net_Byte_Burst_Cap - Reg.Tenants (T).Net_Byte_Tokens <= Byte_Refill then
               Reg.Tenants (T).Net_Byte_Tokens := Reg.Tenants (T).Net_Byte_Burst_Cap;
            else
               Reg.Tenants (T).Net_Byte_Tokens :=
                 Reg.Tenants (T).Net_Byte_Tokens + Byte_Refill;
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
