------------------------------------------------------------------------------
--  NakedKV_Metrics — Per-Tenant & Node-Wide Observability & Billing Ledger --
--  Implements Section 25 (Saturating Arithmetic, Zero Overflow, Isolation) --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;    use Interfaces;
with NakedKV_Types; use NakedKV_Types;

package NakedKV_Metrics is
   pragma Pure;

   type Tenant_Metrics is record
      Read_Ops           : Unsigned_64     := 0;
      Write_Ops          : Unsigned_64     := 0;
      Bytes_Received     : Unsigned_64     := 0;
      Bytes_Transmitted  : Unsigned_64     := 0;
      CPU_Work_Units     : Unsigned_64     := 0;
      Cache_Hits         : Unsigned_64     := 0;
      Cache_Misses       : Unsigned_64     := 0;
      Expired_Keys       : Unsigned_64     := 0;
      Evicted_Keys       : Unsigned_64     := 0;
      Rejected_Requests  : Unsigned_64     := 0;
      Rate_Limit_Events  : Unsigned_64     := 0;
      Peak_Charged_Slots : Slot_Count_Type := 0;
   end record;

   type Tenant_Metrics_Array is array (Tenant_ID) of Tenant_Metrics;
   type Core_Ops_Array is array (Core_ID) of Unsigned_64;

   type Metrics_Ledger is record
      Tenants        : Tenant_Metrics_Array := (others => (others => <>));
      Core_Ops       : Core_Ops_Array       := (others => 0);
      Total_Node_Ops : Unsigned_64          := 0;
      Protocol_Errs  : Unsigned_64          := 0;
   end record;

   procedure Sat_Add (Counter : in out Unsigned_64; Delta_Val : Unsigned_64)
     with Inline;

   procedure Record_Read
     (Ledger    : in out Metrics_Ledger;
      T         : Tenant_ID;
      Core      : Core_ID;
      Hit       : Boolean;
      Rx_Bytes  : Natural;
      Tx_Bytes  : Natural;
      Work_Cost : Natural)
     with Post => (for all Other in Tenant_ID =>
                     (if Other /= T then
                        Ledger.Tenants (Other) = Ledger'Old.Tenants (Other)));

   procedure Record_Write
     (Ledger        : in out Metrics_Ledger;
      T             : Tenant_ID;
      Core          : Core_ID;
      Charged_Slots : Slot_Count_Type;
      Evicted       : Boolean;
      Rx_Bytes      : Natural;
      Tx_Bytes      : Natural;
      Work_Cost     : Natural)
     with Post => (for all Other in Tenant_ID =>
                     (if Other /= T then
                        Ledger.Tenants (Other) = Ledger'Old.Tenants (Other)));

   procedure Record_Rejection
     (Ledger       : in out Metrics_Ledger;
      T            : Tenant_ID;
      Rate_Limited : Boolean)
     with Post => (for all Other in Tenant_ID =>
                     (if Other /= T then
                        Ledger.Tenants (Other) = Ledger'Old.Tenants (Other)));

   procedure Reset_Tenant_Metrics
     (Ledger : in out Metrics_Ledger;
      T      : Tenant_ID)
     with Post => Ledger.Tenants (T) = (others => <>)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Ledger.Tenants (Other) = Ledger'Old.Tenants (Other)));

end NakedKV_Metrics;
