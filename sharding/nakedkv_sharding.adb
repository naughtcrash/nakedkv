pragma SPARK_Mode (On);

package body NakedKV_Sharding is

   procedure Init_Static_Routing
     (Cfg        : out Routing_Config;
      Num_Shards : Active_Shard_Count;
      Num_Cores  : Active_Core_Count)
   is
   begin
      Cfg.Seed       := Default_Routing_Seed;
      Cfg.Num_Shards := Num_Shards;
      Cfg.Num_Cores  := Num_Cores;
      Cfg.Routes     := (others => (others => <>));

      for S in Shard_ID loop
         pragma Loop_Invariant
           (for all J in Shard_ID'First .. S =>
              (if J < S then
                 Natural (Cfg.Routes (J).Owner_Core) < Num_Cores
                 and then Natural (Cfg.Routes (J).Target_Core) < Num_Cores
                 and then Cfg.Routes (J).State = Shard_Stable));
         Cfg.Routes (S) :=
           (Owner_Core  => Core_ID (Natural (S) mod Num_Cores),
            State       => Shard_Stable,
            Target_Core => Core_ID (Natural (S) mod Num_Cores),
            Mig_Epoch   => 0);
      end loop;
   end Init_Static_Routing;

   function Resolve_Logical_Shard
     (Cfg    : Routing_Config;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Shard_ID
   is
      H : constant Unsigned_64 := Keyed_Tenant_Hash (Cfg.Seed, Tenant, Key);
      M : constant Unsigned_64 := H mod Unsigned_64 (Cfg.Num_Shards);
   begin
      return Shard_ID (M);
   end Resolve_Logical_Shard;

   function Resolve_Owner_Core
     (Cfg   : Routing_Config;
      Shard : Shard_ID) return Core_ID
   is
   begin
      return Cfg.Routes (Shard).Owner_Core;
   end Resolve_Owner_Core;

   procedure Begin_Migration
     (Cfg      : in out Routing_Config;
      Shard    : Shard_ID;
      New_Core : Core_ID;
      Success  : out Boolean)
   is
   begin
      if Cfg.Routes (Shard).State /= Shard_Stable
        or else Cfg.Routes (Shard).Owner_Core = New_Core
        or else Cfg.Routes (Shard).Mig_Epoch = Epoch_Type'Last
      then
         Success := False;
         return;
      end if;

      Cfg.Routes (Shard).State       := Shard_Draining;
      Cfg.Routes (Shard).Target_Core := New_Core;
      Success := True;
   end Begin_Migration;

   procedure Complete_Migration
     (Cfg               : in out Routing_Config;
      Shard             : Shard_ID;
      Old_Owner_Drained : Boolean;
      Success           : out Boolean)
   is
   begin
      if Cfg.Routes (Shard).State /= Shard_Draining
        or else not Old_Owner_Drained
        or else Cfg.Routes (Shard).Mig_Epoch = Epoch_Type'Last
      then
         Success := False;
         return;
      end if;

      Cfg.Routes (Shard).Owner_Core := Cfg.Routes (Shard).Target_Core;
      Cfg.Routes (Shard).State      := Shard_Stable;
      Cfg.Routes (Shard).Mig_Epoch  := Cfg.Routes (Shard).Mig_Epoch + 1;
      Success := True;
   end Complete_Migration;

end NakedKV_Sharding;
