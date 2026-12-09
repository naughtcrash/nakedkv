------------------------------------------------------------------------------
--  NakedKV_Sharding — Logical Shard Routing & Controlled Migration         --
--  Implements Section 7 & 18; corresponds to ShardOwnership.tla            --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;    use Interfaces;
with NakedKV_Types; use NakedKV_Types;
with NakedKV_Hash;  use NakedKV_Hash;

package NakedKV_Sharding is
   pragma Pure;

   subtype Active_Shard_Count is Positive range 1 .. Max_Shards;
   subtype Active_Core_Count  is Positive range 1 .. Max_Cores;

   type Migration_State is (Shard_Stable, Shard_Draining);

   type Shard_Route_Entry is record
      Owner_Core  : Core_ID         := 0;
      State       : Migration_State := Shard_Stable;
      Target_Core : Core_ID         := 0;
      Mig_Epoch   : Epoch_Type      := 0;
   end record;

   type Shard_Route_Array is array (Shard_ID) of Shard_Route_Entry;

   type Routing_Config is record
      Seed        : Sip_Key            := Default_Routing_Seed;
      Num_Shards  : Active_Shard_Count := Max_Shards;
      Num_Cores   : Active_Core_Count  := 1;
      Routes      : Shard_Route_Array  := (others => (others => <>));
   end record;

   function Config_Well_Formed (Cfg : Routing_Config) return Boolean is
     (for all S in Shard_ID =>
        Natural (Cfg.Routes (S).Owner_Core) < Cfg.Num_Cores
        and then Natural (Cfg.Routes (S).Target_Core) < Cfg.Num_Cores);

   procedure Init_Static_Routing
     (Cfg        : out Routing_Config;
      Num_Shards : Active_Shard_Count;
      Num_Cores  : Active_Core_Count)
     with Post => Config_Well_Formed (Cfg)
                  and then Cfg.Num_Shards = Num_Shards
                  and then Cfg.Num_Cores = Num_Cores
                  and then (for all S in Shard_ID =>
                              Cfg.Routes (S).State = Shard_Stable);

   --  Deterministic logical shard selection: Keyed_Hash(Tenant_ID, Key) mod Shard_Count
   function Resolve_Logical_Shard
     (Cfg    : Routing_Config;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Shard_ID
     with Post => Natural (Resolve_Logical_Shard'Result) < Cfg.Num_Shards;

   --  Authoritative physical worker core lookup
   function Resolve_Owner_Core
     (Cfg   : Routing_Config;
      Shard : Shard_ID) return Core_ID
     with Pre  => Config_Well_Formed (Cfg),
          Post => Resolve_Owner_Core'Result = Cfg.Routes (Shard).Owner_Core
                  and then Natural (Resolve_Owner_Core'Result) < Cfg.Num_Cores;

   --  Phase 1 of Controlled Shard Migration: put logical shard into Draining
   procedure Begin_Migration
     (Cfg      : in out Routing_Config;
      Shard    : Shard_ID;
      New_Core : Core_ID;
      Success  : out Boolean)
     with Pre  => Config_Well_Formed (Cfg)
                  and then Natural (New_Core) < Cfg.Num_Cores,
          Post => Config_Well_Formed (Cfg)
                  and then (for all Other in Shard_ID =>
                              (if Other /= Shard then
                                 Cfg.Routes (Other) = Cfg'Old.Routes (Other)))
                  and then (if Success then
                              Cfg.Routes (Shard).State = Shard_Draining
                              and then Cfg.Routes (Shard).Owner_Core =
                                       Cfg'Old.Routes (Shard).Owner_Core
                              and then Cfg.Routes (Shard).Target_Core = New_Core);

   --  Phase 2 of Controlled Shard Migration: transfer ownership after queue quiescence
   procedure Complete_Migration
     (Cfg               : in out Routing_Config;
      Shard             : Shard_ID;
      Old_Owner_Drained : Boolean;
      Success           : out Boolean)
     with Pre  => Config_Well_Formed (Cfg),
          Post => Config_Well_Formed (Cfg)
                  and then (for all Other in Shard_ID =>
                              (if Other /= Shard then
                                 Cfg.Routes (Other) = Cfg'Old.Routes (Other)))
                  and then (if Success then
                              Old_Owner_Drained
                              and then Cfg.Routes (Shard).State = Shard_Stable
                              and then Cfg.Routes (Shard).Owner_Core =
                                       Cfg'Old.Routes (Shard).Target_Core
                              and then Cfg.Routes (Shard).Mig_Epoch =
                                       Cfg'Old.Routes (Shard).Mig_Epoch + 1);

end NakedKV_Sharding;
