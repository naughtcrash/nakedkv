pragma SPARK_Mode (On);

package body NakedKV_Tenancy is

   procedure Lemma_Quotas_Unchanged
     (Old_Arr : Tenant_Array;
      New_Arr : Tenant_Array)
   is
   begin
      for I in Tenant_ID loop
         pragma Loop_Invariant
           (Sum_Quotas_Up_To (New_Arr, I) = Sum_Quotas_Up_To (Old_Arr, I));
      end loop;
   end Lemma_Quotas_Unchanged;

   --  Lemma proving single-element update effect on Sum_Quotas_Up_To
   procedure Lemma_Single_Quota_Change
     (Old_Arr : Tenant_Array;
      New_Arr : Tenant_Array;
      Target  : Tenant_ID)
     with Ghost,
          Pre  => (for all I in Tenant_ID =>
                     (if I /= Target then New_Arr (I).Quota_Slots = Old_Arr (I).Quota_Slots)),
          Post => Sum_Quotas_Up_To (New_Arr, Tenant_ID'Last) + Old_Arr (Target).Quota_Slots =
                  Sum_Quotas_Up_To (Old_Arr, Tenant_ID'Last) + New_Arr (Target).Quota_Slots
   is
   begin
      for I in Tenant_ID loop
         pragma Loop_Invariant
           (if I < Target then
              Sum_Quotas_Up_To (New_Arr, I) = Sum_Quotas_Up_To (Old_Arr, I)
            else
              Sum_Quotas_Up_To (New_Arr, I) + Old_Arr (Target).Quota_Slots =
              Sum_Quotas_Up_To (Old_Arr, I) + New_Arr (Target).Quota_Slots);
      end loop;
   end Lemma_Single_Quota_Change;

   procedure Init_Registry (Reg : in out Tenant_Registry) is
   begin
      for I in Tenant_ID loop
         pragma Loop_Invariant
           (for all J in Tenant_ID'First .. I =>
              (if J < I then
                 Descriptor_Well_Formed (Reg.Tenants (J))
                 and then Reg.Tenants (J).State = State_Unallocated
                 and then Reg.Tenants (J).Quota_Slots = 0
                 and then Reg.Tenants (J).Charged_Slots = 0));
         Reg.Tenants (I) := (others => <>);
      end loop;
      Reg.Reserved_Total := 0;

      for I in Tenant_ID loop
         pragma Loop_Invariant
           (Sum_Quotas_Up_To (Reg.Tenants, I) = 0);
      end loop;
   end Init_Registry;

   procedure Begin_Provision
     (Reg         : in out Tenant_Registry;
      T           : Tenant_ID;
      Quota_Slots : Slot_Count_Type;
      Mode        : Isolation_Mode;
      Eviction    : Eviction_Policy;
      Success     : out Boolean)
   is
      Old_Tenants : constant Tenant_Array := Reg.Tenants with Ghost;
   begin
      if Reg.Tenants (T).State not in State_Unallocated | State_Deleted | State_Failed then
         Success := False;
         return;
      end if;

      if Quota_Slots < 1
        or else Reg.Tenants (T).Epoch = Epoch_Type'Last
        or else Reg.Reserved_Total + Quota_Slots + System_Reserve_Slots > Total_System_Slots
      then
         Success := False;
         return;
      end if;

      Reg.Tenants (T).State              := State_Provisioning;
      Reg.Tenants (T).Epoch              := Reg.Tenants (T).Epoch + 1;
      Reg.Tenants (T).Mode               := Mode;
      Reg.Tenants (T).Eviction           := Eviction;
      Reg.Tenants (T).Quota_Slots        := Quota_Slots;
      Reg.Tenants (T).Charged_Slots      := 0;
      Reg.Tenants (T).Active_Connections := 0;
      Reg.Tenants (T).Rate_Burst_Cap     := 10_000;
      Reg.Tenants (T).Rate_Limit_Tokens  := 10_000;
      Reg.Tenants (T).Net_Byte_Burst_Cap := 1_048_576;
      Reg.Tenants (T).Net_Byte_Tokens    := 1_048_576;
      Reg.Tenants (T).CPU_Work_Budget    := 10_000_000;
      Reg.Tenants (T).CPU_Work_Consumed  := 0;
      Reg.Tenants (T).Weight             := 10;

      Lemma_Single_Quota_Change (Old_Tenants, Reg.Tenants, T);
      Reg.Reserved_Total := Reg.Reserved_Total + Quota_Slots;
      Success := True;
   end Begin_Provision;

   procedure Activate_Tenant
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
   is
      Old_Tenants : constant Tenant_Array := Reg.Tenants with Ghost;
   begin
      if Reg.Tenants (T).State /= State_Provisioning
        or else Reg.Tenants (T).Quota_Slots < 1
      then
         Success := False;
         return;
      end if;

      Reg.Tenants (T).State := State_Active;
      Lemma_Single_Quota_Change (Old_Tenants, Reg.Tenants, T);
      Success := True;
   end Activate_Tenant;

   procedure Rollback_Provision
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
   is
      Old_Tenants : constant Tenant_Array := Reg.Tenants with Ghost;
      Old_Q       : constant Slot_Count_Type := Reg.Tenants (T).Quota_Slots;
   begin
      if Reg.Tenants (T).State /= State_Provisioning
        or else Reg.Tenants (T).Charged_Slots /= 0
      then
         Success := False;
         return;
      end if;

      Lemma_Single_Quota_Change
        (Old_Tenants,
         Old_Tenants'Update (T => Old_Tenants (T)'Update (Quota_Slots => 0)),
         T);

      Reg.Tenants (T).State              := State_Failed;
      Reg.Tenants (T).Quota_Slots        := 0;
      Reg.Tenants (T).Charged_Slots      := 0;
      Reg.Tenants (T).Active_Connections := 0;
      Lemma_Single_Quota_Change (Old_Tenants, Reg.Tenants, T);
      Reg.Reserved_Total := Reg.Reserved_Total - Old_Q;
      Success := True;
   end Rollback_Provision;

   procedure Suspend_Tenant
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
   is
      Old_Tenants : constant Tenant_Array := Reg.Tenants with Ghost;
   begin
      if Reg.Tenants (T).State /= State_Active then
         Success := False;
         return;
      end if;

      Reg.Tenants (T).State := State_Suspended;
      Lemma_Single_Quota_Change (Old_Tenants, Reg.Tenants, T);
      Success := True;
   end Suspend_Tenant;

   procedure Resume_Tenant
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
   is
      Old_Tenants : constant Tenant_Array := Reg.Tenants with Ghost;
   begin
      if Reg.Tenants (T).State /= State_Suspended then
         Success := False;
         return;
      end if;

      Reg.Tenants (T).State := State_Active;
      Lemma_Single_Quota_Change (Old_Tenants, Reg.Tenants, T);
      Success := True;
   end Resume_Tenant;

   procedure Resize_Tenant_Quota
     (Reg       : in out Tenant_Registry;
      T         : Tenant_ID;
      New_Quota : Slot_Count_Type;
      Success   : out Boolean)
   is
      Old_Tenants : constant Tenant_Array := Reg.Tenants with Ghost;
      Old_Q       : constant Slot_Count_Type := Reg.Tenants (T).Quota_Slots;
   begin
      if Reg.Tenants (T).State not in State_Active | State_Suspended
        or else New_Quota < 1
        or else New_Quota < Reg.Tenants (T).Charged_Slots
      then
         Success := False;
         return;
      end if;

      if New_Quota > Old_Q
        and then Reg.Reserved_Total + (New_Quota - Old_Q) + System_Reserve_Slots > Total_System_Slots
      then
         Success := False;
         return;
      end if;

      Reg.Tenants (T).Quota_Slots := New_Quota;
      Lemma_Single_Quota_Change (Old_Tenants, Reg.Tenants, T);
      Reg.Reserved_Total := (Reg.Reserved_Total - Old_Q) + New_Quota;
      Success := True;
   end Resize_Tenant_Quota;

   procedure Begin_Delete_Tenant
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
   is
      Old_Tenants : constant Tenant_Array := Reg.Tenants with Ghost;
   begin
      if Reg.Tenants (T).State not in State_Active | State_Suspended then
         Success := False;
         return;
      end if;

      Reg.Tenants (T).State := State_Deleting;
      Lemma_Single_Quota_Change (Old_Tenants, Reg.Tenants, T);
      Success := True;
   end Begin_Delete_Tenant;

   procedure Finalize_Delete_Tenant
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
   is
      Old_Tenants : constant Tenant_Array := Reg.Tenants with Ghost;
      Old_Q       : constant Slot_Count_Type := Reg.Tenants (T).Quota_Slots;
   begin
      if Reg.Tenants (T).State /= State_Deleting
        or else Reg.Tenants (T).Charged_Slots /= 0
      then
         Success := False;
         return;
      end if;

      Reg.Tenants (T).State              := State_Deleted;
      Reg.Tenants (T).Quota_Slots        := 0;
      Reg.Tenants (T).Charged_Slots      := 0;
      Reg.Tenants (T).Active_Connections := 0;
      Lemma_Single_Quota_Change (Old_Tenants, Reg.Tenants, T);
      Reg.Reserved_Total := Reg.Reserved_Total - Old_Q;
      Success := True;
   end Finalize_Delete_Tenant;

   procedure Try_Charge_Slot
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Success : out Boolean)
   is
      Old_Tenants : constant Tenant_Array := Reg.Tenants with Ghost;
   begin
      if Reg.Tenants (T).State /= State_Active
        or else Reg.Tenants (T).Charged_Slots >= Reg.Tenants (T).Quota_Slots
      then
         Success := False;
         return;
      end if;

      Reg.Tenants (T).Charged_Slots := Reg.Tenants (T).Charged_Slots + 1;
      Lemma_Single_Quota_Change (Old_Tenants, Reg.Tenants, T);
      Success := True;
   end Try_Charge_Slot;

   procedure Release_Charged_Slot
     (Reg : in out Tenant_Registry;
      T   : Tenant_ID)
   is
      Old_Tenants : constant Tenant_Array := Reg.Tenants with Ghost;
   begin
      Reg.Tenants (T).Charged_Slots := Reg.Tenants (T).Charged_Slots - 1;
      Lemma_Single_Quota_Change (Old_Tenants, Reg.Tenants, T);
   end Release_Charged_Slot;

   procedure Try_Open_Connection
     (Reg     : in out Tenant_Registry;
      T       : Tenant_ID;
      Allowed : out Boolean)
   is
      Old_Tenants : constant Tenant_Array := Reg.Tenants with Ghost;
   begin
      if Reg.Tenants (T).State /= State_Active
        or else Reg.Tenants (T).Active_Connections >= Reg.Tenants (T).Max_Connections
      then
         Allowed := False;
         return;
      end if;

      Reg.Tenants (T).Active_Connections := Reg.Tenants (T).Active_Connections + 1;
      Lemma_Quotas_Unchanged (Old_Tenants, Reg.Tenants);
      Allowed := True;
   end Try_Open_Connection;

   procedure Close_Connection
     (Reg : in out Tenant_Registry;
      T   : Tenant_ID)
   is
      Old_Tenants : constant Tenant_Array := Reg.Tenants with Ghost;
   begin
      if Reg.Tenants (T).Active_Connections > 0 then
         Reg.Tenants (T).Active_Connections := Reg.Tenants (T).Active_Connections - 1;
      end if;
      Lemma_Quotas_Unchanged (Old_Tenants, Reg.Tenants);
   end Close_Connection;

end NakedKV_Tenancy;
