------------------------------------------------------------------------------
--  NakedKV_Placement — Cross-Node Sharding, Tenant Placement & Migration   --
--  Implements Section 26 & Milestone M14 (SPARK_Mode => On)                --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;    use Interfaces;
with NakedKV_Types; use NakedKV_Types;
with NakedKV_Hash;  use NakedKV_Hash;

package NakedKV_Placement is
   pragma Pure;

   Max_Cluster_Nodes : constant := 8;
   type Node_ID is range 1 .. Max_Cluster_Nodes;

   --  Each tenant can be placed on 1 node or striped across up to 4 partitions
   Max_Node_Partitions : constant := 4;
   type Partition_Index is range 0 .. Max_Node_Partitions - 1;
   subtype Partition_Count is Positive range 1 .. Max_Node_Partitions;

   type Tenant_Migration_State is
     (TMig_Local_Active,
      TMig_Frozen_Exporting,
      TMig_Redirected_Remote);

   type Node_Partition_Map is array (Partition_Index) of Node_ID;

   type Tenant_Placement_Entry is record
      Num_Partitions : Partition_Count        := 1;
      Partition_Node : Node_Partition_Map     := (others => 1);
      Mig_State      : Tenant_Migration_State := TMig_Local_Active;
      Mig_Target     : Node_ID                := 1;
      Place_Epoch    : Epoch_Type             := 1;
   end record;

   type Tenant_Placement_Array is array (Tenant_ID) of Tenant_Placement_Entry;

   type Cluster_Placement is record
      Local_Node : Node_ID                := 1;
      Seed       : Sip_Key                := Default_Routing_Seed;
      Tenants    : Tenant_Placement_Array := (others => (others => <>));
   end record;

   procedure Init_Cluster_Placement
     (P          : out Cluster_Placement;
      Local_Node : Node_ID)
     with Post => P.Local_Node = Local_Node
                  and then (for all T in Tenant_ID =>
                              P.Tenants (T).Mig_State = TMig_Local_Active
                              and then (for all K in Partition_Index =>
                                          P.Tenants (T).Partition_Node (K) = Local_Node));

   --  Configure distributed cross-node sharding for a large tenant (Section 26 & M14)
   procedure Configure_Distributed_Partitions
     (P              : in out Cluster_Placement;
      T              : Tenant_ID;
      Num_Partitions : Partition_Count;
      Map            : Node_Partition_Map)
     with Post => P.Tenants (T).Num_Partitions = Num_Partitions
                  and then P.Tenants (T).Partition_Node = Map
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then P.Tenants (Other) = P'Old.Tenants (Other)));

   --  Resolve authoritative physical NakedKV node for (Tenant_ID, Key)
   function Resolve_Authoritative_Node
     (P      : Cluster_Placement;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Node_ID;

   type Placement_Decision is
     (Route_Execute_Local,
      Route_Frozen_Migrating,
      Route_Moved_Remote);

   procedure Check_Node_Ownership
     (P           : Cluster_Placement;
      Tenant      : Tenant_ID;
      Key         : Key_Type;
      Decision    : out Placement_Decision;
      Target_Node : out Node_ID)
     with Post => (if Decision = Route_Execute_Local then
                     Target_Node = P.Local_Node);

   --  Live Tenant Migration Phase 1: Freeze mutations on source node for consistent export
   procedure Freeze_Tenant_For_Migration
     (P           : in out Cluster_Placement;
      T           : Tenant_ID;
      Target_Node : Node_ID;
      Success     : out Boolean)
     with Post => (for all Other in Tenant_ID =>
                     (if Other /= T then P.Tenants (Other) = P'Old.Tenants (Other)))
                  and then (if Success then
                              P.Tenants (T).Mig_State = TMig_Frozen_Exporting
                              and then P.Tenants (T).Mig_Target = Target_Node);

   --  Live Tenant Migration Phase 2: Cut over ownership to Target_Node & advance epoch
   procedure Complete_Tenant_Migration_Source
     (P           : in out Cluster_Placement;
      T           : Tenant_ID;
      Target_Node : Node_ID;
      Success     : out Boolean)
     with Post => (for all Other in Tenant_ID =>
                     (if Other /= T then P.Tenants (Other) = P'Old.Tenants (Other)))
                  and then (if Success then
                              P.Tenants (T).Mig_State = TMig_Redirected_Remote
                              and then P.Tenants (T).Mig_Target = Target_Node);

end NakedKV_Placement;
