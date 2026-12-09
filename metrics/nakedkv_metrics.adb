pragma SPARK_Mode (On);

package body NakedKV_Metrics is

   procedure Sat_Add (Counter : in out Unsigned_64; Delta_Val : Unsigned_64) is
   begin
      if Unsigned_64'Last - Counter < Delta_Val then
         Counter := Unsigned_64'Last;
      else
         Counter := Counter + Delta_Val;
      end if;
   end Sat_Add;

   procedure Record_Read
     (Ledger    : in out Metrics_Ledger;
      T         : Tenant_ID;
      Core      : Core_ID;
      Hit       : Boolean;
      Rx_Bytes  : Natural;
      Tx_Bytes  : Natural;
      Work_Cost : Natural)
   is
   begin
      Sat_Add (Ledger.Tenants (T).Read_Ops, 1);
      Sat_Add (Ledger.Tenants (T).Bytes_Received, Unsigned_64 (Rx_Bytes));
      Sat_Add (Ledger.Tenants (T).Bytes_Transmitted, Unsigned_64 (Tx_Bytes));
      Sat_Add (Ledger.Tenants (T).CPU_Work_Units, Unsigned_64 (Work_Cost));
      if Hit then
         Sat_Add (Ledger.Tenants (T).Cache_Hits, 1);
      else
         Sat_Add (Ledger.Tenants (T).Cache_Misses, 1);
      end if;
      Sat_Add (Ledger.Core_Ops (Core), 1);
      Sat_Add (Ledger.Total_Node_Ops, 1);
   end Record_Read;

   procedure Record_Write
     (Ledger        : in out Metrics_Ledger;
      T             : Tenant_ID;
      Core          : Core_ID;
      Charged_Slots : Slot_Count_Type;
      Evicted       : Boolean;
      Rx_Bytes      : Natural;
      Tx_Bytes      : Natural;
      Work_Cost     : Natural)
   is
   begin
      Sat_Add (Ledger.Tenants (T).Write_Ops, 1);
      Sat_Add (Ledger.Tenants (T).Bytes_Received, Unsigned_64 (Rx_Bytes));
      Sat_Add (Ledger.Tenants (T).Bytes_Transmitted, Unsigned_64 (Tx_Bytes));
      Sat_Add (Ledger.Tenants (T).CPU_Work_Units, Unsigned_64 (Work_Cost));
      if Evicted then
         Sat_Add (Ledger.Tenants (T).Evicted_Keys, 1);
      end if;
      if Charged_Slots > Ledger.Tenants (T).Peak_Charged_Slots then
         Ledger.Tenants (T).Peak_Charged_Slots := Charged_Slots;
      end if;
      Sat_Add (Ledger.Core_Ops (Core), 1);
      Sat_Add (Ledger.Total_Node_Ops, 1);
   end Record_Write;

   procedure Record_Rejection
     (Ledger       : in out Metrics_Ledger;
      T            : Tenant_ID;
      Rate_Limited : Boolean)
   is
   begin
      Sat_Add (Ledger.Tenants (T).Rejected_Requests, 1);
      if Rate_Limited then
         Sat_Add (Ledger.Tenants (T).Rate_Limit_Events, 1);
      end if;
   end Record_Rejection;

   procedure Reset_Tenant_Metrics
     (Ledger : in out Metrics_Ledger;
      T      : Tenant_ID)
   is
   begin
      Ledger.Tenants (T) := (others => <>);
   end Reset_Tenant_Metrics;

end NakedKV_Metrics;
