pragma SPARK_Mode (On);

package body NakedKV_Placement is

   procedure Init_Cluster_Placement
     (P          : out Cluster_Placement;
      Local_Node : Node_ID)
   is
   begin
      P.Local_Node := Local_Node;
      P.Seed       := Default_Routing_Seed;
      P.Tenants    :=
        (others =>
           (Num_Partitions => 1,
            Partition_Node => (others => Local_Node),
            Mig_State      => TMig_Local_Active,
            Mig_Target     => Local_Node,
            Place_Epoch    => 1));
   end Init_Cluster_Placement;

   procedure Configure_Distributed_Partitions
     (P              : in out Cluster_Placement;
      T              : Tenant_ID;
      Num_Partitions : Partition_Count;
      Map            : Node_Partition_Map)
   is
   begin
      P.Tenants (T).Num_Partitions := Num_Partitions;
      P.Tenants (T).Partition_Node := Map;
      P.Tenants (T).Mig_State      := TMig_Local_Active;
      if P.Tenants (T).Place_Epoch < Epoch_Type'Last then
         P.Tenants (T).Place_Epoch := P.Tenants (T).Place_Epoch + 1;
      end if;
   end Configure_Distributed_Partitions;

   function Resolve_Authoritative_Node
     (P      : Cluster_Placement;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Node_ID
   is
      H    : constant Unsigned_64 :=
        Keyed_Tenant_Hash
          ((K0 => P.Seed.K0 xor 16#4E4F_4445_5041_5254#,
            K1 => P.Seed.K1),
           Tenant, Key);
      Part : constant Partition_Index :=
        Partition_Index (Natural (H mod Unsigned_64 (P.Tenants (Tenant).Num_Partitions)));
   begin
      if P.Tenants (Tenant).Mig_State = TMig_Redirected_Remote then
         return P.Tenants (Tenant).Mig_Target;
      else
         return P.Tenants (Tenant).Partition_Node (Part);
      end if;
   end Resolve_Authoritative_Node;

   procedure Check_Node_Ownership
     (P           : Cluster_Placement;
      Tenant      : Tenant_ID;
      Key         : Key_Type;
      Decision    : out Placement_Decision;
      Target_Node : out Node_ID)
   is
      Owner : constant Node_ID := Resolve_Authoritative_Node (P, Tenant, Key);
   begin
      if P.Tenants (Tenant).Mig_State = TMig_Frozen_Exporting then
         Decision    := Route_Frozen_Migrating;
         Target_Node := P.Tenants (Tenant).Mig_Target;
      elsif Owner /= P.Local_Node then
         Decision    := Route_Moved_Remote;
         Target_Node := Owner;
      else
         Decision    := Route_Execute_Local;
         Target_Node := P.Local_Node;
      end if;
   end Check_Node_Ownership;

   procedure Freeze_Tenant_For_Migration
     (P           : in out Cluster_Placement;
      T           : Tenant_ID;
      Target_Node : Node_ID;
      Success     : out Boolean)
   is
   begin
      if Target_Node = P.Local_Node
        or else P.Tenants (T).Mig_State /= TMig_Local_Active
      then
         Success := False;
         return;
      end if;
      P.Tenants (T).Mig_State  := TMig_Frozen_Exporting;
      P.Tenants (T).Mig_Target := Target_Node;
      Success := True;
   end Freeze_Tenant_For_Migration;

   procedure Complete_Tenant_Migration_Source
     (P           : in out Cluster_Placement;
      T           : Tenant_ID;
      Target_Node : Node_ID;
      Success     : out Boolean)
   is
   begin
      if P.Tenants (T).Mig_State /= TMig_Frozen_Exporting then
         Success := False;
         return;
      end if;
      P.Tenants (T).Mig_State      := TMig_Redirected_Remote;
      P.Tenants (T).Mig_Target     := Target_Node;
      P.Tenants (T).Partition_Node := (others => Target_Node);
      if P.Tenants (T).Place_Epoch < Epoch_Type'Last then
         P.Tenants (T).Place_Epoch := P.Tenants (T).Place_Epoch + 1;
      end if;
      Success := True;
   end Complete_Tenant_Migration_Source;

end NakedKV_Placement;
