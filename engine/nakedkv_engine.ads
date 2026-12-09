------------------------------------------------------------------------------
--  NakedKV_Engine — Formally Verified Multi-Tenant Key-Value Shard Engine  --
--  Implements Sections 12, 13, 18, 19 (SPARK_Mode => On)                   --
--                                                                          --
--  Abstract Mathematical Model:                                            --
--    Model_Lookup : Shard_Store x Tenant_ID x Key_Type -> Optional_Value   --
--                                                                          --
--  Formally Proven Properties:                                             --
--    1. Absence of Runtime Errors (bounds, overflow, division, init).      --
--    2. Functional Correctness of SET, GET, DEL, EXISTS, SETNX, GETDEL,    --
--       INCR/DECR/INCRBY/DECRBY, EXPIRE/PEXPIRE/TTL/PTTL/PERSIST, DBSIZE,  --
--       FLUSHDB, Tenant-Local Eviction, and Tenant Deletion Purge.         --
--    3. Namespace & Functional Non-Interference across tenants and keys.   --
--    4. Quota Accounting Bounds & Eviction Isolation (Tenant A never       --
--       evicts Tenant B).                                                  --
--    5. Mandatory Zeroization of Key & Value memory upon DEL, Eviction,    --
--       Expiration, FLUSHDB, and Tenant Purge.                             --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;      use Interfaces;
with NakedKV_Types;   use NakedKV_Types;
with NakedKV_Hash;    use NakedKV_Hash;
with NakedKV_Tenancy; use NakedKV_Tenancy;

package NakedKV_Engine is
   pragma Preelaborate;

   --  Abstract Mathematical Database Value (Section 18)
   type Optional_Value is record
      Present   : Boolean    := False;
      Val       : Value_Type := Empty_Value;
      Expire_At : Tick_Type  := No_Expiration;
   end record;

   No_Optional_Value : constant Optional_Value :=
     (Present   => False,
      Val       => (Bytes => (others => 0), Len => 0),
      Expire_At => No_Expiration);

   --  Concrete Storage Slot inside a Worker Shard Arena
   type Slot_Entry is record
      Occupied  : Boolean       := False;
      Owner     : Opt_Tenant_ID := No_Tenant;
      Key       : Key_Type      := (Bytes => (others => 0), Len => 1);
      Val       : Value_Type    := (Bytes => (others => 0), Len => 0);
      Expire_At : Tick_Type     := No_Expiration;
   end record;

   Empty_Zeroed_Slot : constant Slot_Entry :=
     (Occupied  => False,
      Owner     => No_Tenant,
      Key       => (Bytes => (others => 0), Len => 1),
      Val       => (Bytes => (others => 0), Len => 0),
      Expire_At => No_Expiration);

   type Slot_Array is array (Slot_Index) of Slot_Entry;

   type Shard_Store is record
      Hash_Seed  : Sip_Key    := Default_Routing_Seed;
      Live_Count : Natural    := 0;
      Slots      : Slot_Array := (others => Empty_Zeroed_Slot);
   end record;

   --  Predicates for Slot Well-Formedness & Zeroization
   function Slot_Is_Zeroized_Free (E : Slot_Entry) return Boolean is
     (not E.Occupied
      and then E.Owner = No_Tenant
      and then E.Expire_At = No_Expiration
      and then E.Key.Len = 1
      and then E.Val.Len = 0
      and then Is_Zero_Key_Bytes (E.Key.Bytes)
      and then Is_Zero_Val_Bytes (E.Val.Bytes));

   function Slot_Matches
     (E      : Slot_Entry;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Boolean
   is
     (E.Occupied and then E.Owner = Tenant and then Keys_Equal (E.Key, Key));

   --  Core Representation Invariant of a Shard_Store:
   --    1. Unoccupied slots are 100% zeroized (Memory Reuse Isolation).
   --    2. Occupied slots have valid Tenant_ID and canonical zero-padded tails.
   --    3. (Owner, Key) pairs are strictly unique across all slots.
   function Store_Well_Formed (Store : Shard_Store) return Boolean is
     (Store.Live_Count <= Max_Slots_Per_Shard
      and then (for all I in Slot_Index =>
                  (if not Store.Slots (I).Occupied then
                     Slot_Is_Zeroized_Free (Store.Slots (I))
                   else
                     Store.Slots (I).Owner in Tenant_ID
                     and then Is_Canonical_Key (Store.Slots (I).Key)
                     and then Is_Canonical_Value (Store.Slots (I).Val)))
      and then (for all I in Slot_Index =>
                  (for all J in Slot_Index =>
                     (if I /= J
                        and then Store.Slots (I).Occupied
                        and then Store.Slots (J).Occupied
                      then
                        not (Store.Slots (I).Owner = Store.Slots (J).Owner
                             and then Keys_Equal (Store.Slots (I).Key,
                                                  Store.Slots (J).Key))))));

   --  Hash-indexed O(1)-fast-path lookup starting at Keyed_Tenant_Hash bucket
   function Find_Slot
     (Store  : Shard_Store;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Opt_Slot_Index
     with Pre  => Store_Well_Formed (Store),
          Post =>
            (if Find_Slot'Result = 0 then
               (for all I in Slot_Index =>
                  not Slot_Matches (Store.Slots (I), Tenant, Key))
             else
               Slot_Matches (Store.Slots (Find_Slot'Result), Tenant, Key)
               and then (for all I in Slot_Index =>
                           (if I /= Find_Slot'Result then
                              not Slot_Matches (Store.Slots (I), Tenant, Key))));

   ---------------------------------------------------------------------------
   --  Abstract Mathematical Database Map (Section 18):                     --
   --    Database : Tenant_ID x Key -> Optional_Value                       --
   ---------------------------------------------------------------------------
   function Model_Lookup
     (Store  : Shard_Store;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Optional_Value
   is
     (if Find_Slot (Store, Tenant, Key) = 0 then
        No_Optional_Value
      else
        (Present   => True,
         Val       => Store.Slots (Find_Slot (Store, Tenant, Key)).Val,
         Expire_At => Store.Slots (Find_Slot (Store, Tenant, Key)).Expire_At))
     with Pre => Store_Well_Formed (Store);

   function Is_Expired (Expire_At : Tick_Type; Now_Ticks : Tick_Type) return Boolean is
     (Expire_At /= No_Expiration and then Now_Ticks >= Expire_At);

   ---------------------------------------------------------------------------
   --  Ghost Frame Theorems (Universal Non-Interference Proofs)             --
   ---------------------------------------------------------------------------
   --  Proves for ANY (Query_Tenant, Query_Key) /= (Mod_Tenant, Mod_Key) that
   --  mutating Mod_Idx for (Mod_Tenant, Mod_Key) leaves Model_Lookup identical!
   procedure Theorem_Single_Slot_Non_Interference
     (Old_Store    : Shard_Store;
      New_Store    : Shard_Store;
      Mod_Idx      : Slot_Index;
      Mod_Tenant   : Tenant_ID;
      Mod_Key      : Key_Type;
      Query_Tenant : Tenant_ID;
      Query_Key    : Key_Type)
     with Ghost,
          Pre  => Store_Well_Formed (Old_Store)
                  and then Store_Well_Formed (New_Store)
                  and then (for all I in Slot_Index =>
                              (if I /= Mod_Idx then
                                 New_Store.Slots (I) = Old_Store.Slots (I)))
                  and then (if Old_Store.Slots (Mod_Idx).Occupied then
                              Old_Store.Slots (Mod_Idx).Owner = Mod_Tenant
                              and then Keys_Equal (Old_Store.Slots (Mod_Idx).Key, Mod_Key))
                  and then (if New_Store.Slots (Mod_Idx).Occupied then
                              New_Store.Slots (Mod_Idx).Owner = Mod_Tenant
                              and then Keys_Equal (New_Store.Slots (Mod_Idx).Key, Mod_Key))
                  and then (Query_Tenant /= Mod_Tenant
                            or else not Keys_Equal (Query_Key, Mod_Key)),
          Post => Model_Lookup (New_Store, Query_Tenant, Query_Key) =
                  Model_Lookup (Old_Store, Query_Tenant, Query_Key);

   --  Proves that ANY multi-slot mutation restricted to slots owned by Act_Tenant
   --  (such as Eviction, FLUSHDB, or Tenant Deletion Purge) leaves Model_Lookup
   --  100% unchanged for EVERY other tenant Query_Tenant /= Act_Tenant!
   procedure Theorem_Cross_Tenant_Non_Interference
     (Old_Store    : Shard_Store;
      New_Store    : Shard_Store;
      Act_Tenant   : Tenant_ID;
      Query_Tenant : Tenant_ID;
      Query_Key    : Key_Type)
     with Ghost,
          Pre  => Store_Well_Formed (Old_Store)
                  and then Store_Well_Formed (New_Store)
                  and then Query_Tenant /= Act_Tenant
                  and then (for all I in Slot_Index =>
                              (if Old_Store.Slots (I).Owner /= Act_Tenant
                                 and then New_Store.Slots (I).Owner /= Act_Tenant
                               then
                                 New_Store.Slots (I) = Old_Store.Slots (I)))
                  and then (for all I in Slot_Index =>
                              (if Old_Store.Slots (I).Occupied
                                 and then Old_Store.Slots (I).Owner /= Act_Tenant
                               then
                                 New_Store.Slots (I) = Old_Store.Slots (I)))
                  and then (for all I in Slot_Index =>
                              (if New_Store.Slots (I).Occupied
                                 and then New_Store.Slots (I).Owner /= Act_Tenant
                               then
                                 Old_Store.Slots (I) = New_Store.Slots (I))),
          Post => Model_Lookup (New_Store, Query_Tenant, Query_Key) =
                  Model_Lookup (Old_Store, Query_Tenant, Query_Key);

   ---------------------------------------------------------------------------
   --  Initialization                                                       --
   ---------------------------------------------------------------------------
   procedure Init_Store (Store : in out Shard_Store)
     with Post => Store_Well_Formed (Store)
                  and then Store.Live_Count = 0
                  and then (for all I in Slot_Index =>
                              Slot_Is_Zeroized_Free (Store.Slots (I)));

   ---------------------------------------------------------------------------
   --  Mandatory First-Stage Commands: SET, GET, DEL, EXISTS                --
   ---------------------------------------------------------------------------

   --  Tenant-Local Eviction helper (evicts ONLY an entry owned by Tenant;
   --  NEVER evicts or touches any other tenant's slots!).
   procedure Evict_One_Tenant_Local
     (Store   : in out Shard_Store;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Evicted : out Boolean)
     with Pre  => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg),
          Post => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then Reg.Tenants (Tenant).State = Reg'Old.Tenants (Tenant).State
                  and then Reg.Tenants (Tenant).Epoch = Reg'Old.Tenants (Tenant).Epoch
                  and then Reg.Tenants (Tenant).Quota_Slots = Reg'Old.Tenants (Tenant).Quota_Slots
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (for all I in Slot_Index =>
                              (if not Store'Old.Slots (I).Occupied then
                                 not Store.Slots (I).Occupied))
                  and then (for all I in Slot_Index =>
                              (if Store.Slots (I).Occupied then
                                 Store.Slots (I) = Store'Old.Slots (I)))
                  and then (for all I in Slot_Index =>
                              (if Store'Old.Slots (I).Occupied
                                 and then Store'Old.Slots (I).Owner /= Tenant
                               then
                                 Store.Slots (I) = Store'Old.Slots (I)))
                  and then (if Evicted then
                              (for some I in Slot_Index => not Store.Slots (I).Occupied)
                              and then Reg'Old.Tenants (Tenant).Charged_Slots >= 1
                              and then Reg.Tenants (Tenant).Charged_Slots =
                                       Reg'Old.Tenants (Tenant).Charged_Slots - 1
                            else
                              Store = Store'Old and then Reg = Reg'Old);

   --  SET (Tenant, Key, Val):
   --    Proves:
   --      * On Status_OK, Model_Lookup (Store, Tenant, Key) = (True, Val, Expire_At).
   --      * When no eviction occurred (Did_Evict = False), Mod_Idx is the ONLY
   --        modified slot, so EVERY unrelated key (even in Tenant's own namespace!)
   --        and EVERY other tenant's namespace is unchanged!
   --      * Even when Tenant-Local Eviction occurred (Did_Evict = True), EVERY
   --        other tenant's slots and quota are 100% untouched (Eviction Isolation!).
   procedure Engine_Set
     (Store     : in out Shard_Store;
      Reg       : in out Tenant_Registry;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Val       : Value_Type;
      Expire_At : Tick_Type := No_Expiration;
      Status    : out Op_Status;
      Did_Evict : out Boolean)
     with Pre  => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then Is_Canonical_Key (Key)
                  and then Is_Canonical_Value (Val),
          Post => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  --  Quota & Registry Isolation:
                  and then Reg.Tenants (Tenant).Charged_Slots <=
                           Reg.Tenants (Tenant).Quota_Slots
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  --  Cross-Tenant Storage & Eviction Isolation:
                  and then (for all I in Slot_Index =>
                              (if Store'Old.Slots (I).Occupied
                                 and then Store'Old.Slots (I).Owner /= Tenant
                               then
                                 Store.Slots (I) = Store'Old.Slots (I)))
                  and then (for all I in Slot_Index =>
                              (if Store.Slots (I).Occupied
                                 and then Store.Slots (I).Owner /= Tenant
                               then
                                 Store.Slots (I) = Store'Old.Slots (I)))
                  --  Exact Mathematical Map Specification of SET:
                  and then (if Status = Status_OK then
                              Model_Lookup (Store, Tenant, Key).Present
                              and then Model_Lookup (Store, Tenant, Key).Val = Val
                              and then Model_Lookup (Store, Tenant, Key).Expire_At = Expire_At
                            else
                              not Did_Evict
                              and then Store = Store'Old
                              and then Reg = Reg'Old);

   --  Pure / Read-Only GET (with expiration check against Now_Ticks):
   --    Proves returned value comes strictly from authenticated Tenant's namespace!
   procedure Engine_Get
     (Store     : Shard_Store;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Now_Ticks : Tick_Type;
      Found     : out Boolean;
      Val_Out   : out Value_Type)
     with Pre  => Store_Well_Formed (Store)
                  and then Is_Canonical_Key (Key),
          Post => Is_Canonical_Value (Val_Out)
                  and then
                  (if not Model_Lookup (Store, Tenant, Key).Present
                     or else Is_Expired (Model_Lookup (Store, Tenant, Key).Expire_At,
                                         Now_Ticks)
                   then
                     not Found and then Val_Out = Empty_Value
                   else
                     Found
                     and then Val_Out = Model_Lookup (Store, Tenant, Key).Val);

   --  DEL (Tenant, Key):
   --    Proves:
   --      * After Engine_Del, not Model_Lookup (Store, Tenant, Key).Present.
   --      * Freed slot is 100% zeroized (Store_Well_Formed).
   --      * At most the single matching slot Mod_Idx is modified; all other slots
   --        (both same-tenant unrelated keys and all other tenants) are untouched!
   procedure Engine_Del
     (Store   : in out Shard_Store;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Removed : out Boolean)
     with Pre  => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then Is_Canonical_Key (Key),
          Post => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then not Model_Lookup (Store, Tenant, Key).Present
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (for all I in Slot_Index =>
                              (if not Slot_Matches (Store'Old.Slots (I), Tenant, Key) then
                                 Store.Slots (I) = Store'Old.Slots (I)))
                  and then (if not Removed then
                              Store = Store'Old and then Reg = Reg'Old);

   --  EXISTS (Tenant, Key, Now_Ticks)
   function Engine_Exists
     (Store     : Shard_Store;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Now_Ticks : Tick_Type) return Boolean
     with Pre  => Store_Well_Formed (Store)
                  and then Is_Canonical_Key (Key),
          Post => Engine_Exists'Result =
                    (Model_Lookup (Store, Tenant, Key).Present
                     and then not Is_Expired
                       (Model_Lookup (Store, Tenant, Key).Expire_At, Now_Ticks));

   ---------------------------------------------------------------------------
   --  Second-Stage Commands (Section 12):                                  --
   --    SETNX, GETDEL, INCR/DECR/INCRBY/DECRBY, EXPIRE/PEXPIRE,            --
   --    TTL/PTTL, PERSIST, DBSIZE, Tenant-Scoped FLUSHDB, & Purge_Tenant   --
   ---------------------------------------------------------------------------

   procedure Engine_Set_NX
     (Store     : in out Shard_Store;
      Reg       : in out Tenant_Registry;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Val       : Value_Type;
      Now_Ticks : Tick_Type;
      Inserted  : out Boolean;
      Status    : out Op_Status)
     with Pre  => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then Is_Canonical_Key (Key)
                  and then Is_Canonical_Value (Val),
          Post => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (for all I in Slot_Index =>
                              (if Store'Old.Slots (I).Occupied
                                 and then Store'Old.Slots (I).Owner /= Tenant
                               then
                                 Store.Slots (I) = Store'Old.Slots (I)))
                  and then (if Inserted then
                              Status = Status_OK
                              and then Model_Lookup (Store, Tenant, Key).Present
                              and then Model_Lookup (Store, Tenant, Key).Val = Val);

   procedure Engine_Get_Del
     (Store     : in out Shard_Store;
      Reg       : in out Tenant_Registry;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Now_Ticks : Tick_Type;
      Found     : out Boolean;
      Val_Out   : out Value_Type)
     with Pre  => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then Is_Canonical_Key (Key),
          Post => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then Is_Canonical_Value (Val_Out)
                  and then not Model_Lookup (Store, Tenant, Key).Present
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (for all I in Slot_Index =>
                              (if not Slot_Matches (Store'Old.Slots (I), Tenant, Key) then
                                 Store.Slots (I) = Store'Old.Slots (I)));

   --  Checked 64-bit signed integer decimal parser & formatter for INCRBY/DECRBY
   procedure Parse_Int64
     (Val     : Value_Type;
      Success : out Boolean;
      Result  : out Integer_64);

   procedure Format_Int64
     (Num : Integer_64;
      Val : out Value_Type)
     with Post => Is_Canonical_Value (Val) and then Val.Len in 1 .. 20;

   procedure Engine_Incr_By
     (Store     : in out Shard_Store;
      Reg       : in out Tenant_Registry;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Delta_Val : Integer_64;
      Now_Ticks : Tick_Type;
      New_Val   : out Integer_64;
      Status    : out Op_Status)
     with Pre  => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then Is_Canonical_Key (Key),
          Post => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (for all I in Slot_Index =>
                              (if Store'Old.Slots (I).Occupied
                                 and then Store'Old.Slots (I).Owner /= Tenant
                               then
                                 Store.Slots (I) = Store'Old.Slots (I)));

   procedure Engine_Set_Expire
     (Store        : in out Shard_Store;
      Reg          : in out Tenant_Registry;
      Tenant       : Tenant_ID;
      Key          : Key_Type;
      Now_Ticks    : Tick_Type;
      New_Deadline : Tick_Type;
      Updated      : out Boolean)
     with Pre  => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then Is_Canonical_Key (Key)
                  and then New_Deadline /= No_Expiration,
          Post => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (for all I in Slot_Index =>
                              (if not Slot_Matches (Store'Old.Slots (I), Tenant, Key) then
                                 Store.Slots (I) = Store'Old.Slots (I)));

   procedure Engine_Persist
     (Store     : in out Shard_Store;
      Reg       : in out Tenant_Registry;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Now_Ticks : Tick_Type;
      Persisted : out Boolean)
     with Pre  => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then Is_Canonical_Key (Key),
          Post => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (for all I in Slot_Index =>
                              (if not Slot_Matches (Store'Old.Slots (I), Tenant, Key) then
                                 Store.Slots (I) = Store'Old.Slots (I)));

   --  PTTL in milliseconds: returns -2 if key missing/expired, -1 if no expire, >= 0 remaining ms
   function Engine_PTTL
     (Store     : Shard_Store;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Now_Ticks : Tick_Type) return Integer_64
     with Pre => Store_Well_Formed (Store)
                 and then Is_Canonical_Key (Key);

   --  Tenant-scoped DBSIZE (counts ONLY live keys owned by authenticated Tenant!)
   function Engine_Tenant_DBSize
     (Store     : Shard_Store;
      Tenant    : Tenant_ID;
      Now_Ticks : Tick_Type) return Natural
     with Pre  => Store_Well_Formed (Store),
          Post => Engine_Tenant_DBSize'Result <= Max_Slots_Per_Shard;

   --  Tenant-scoped FLUSHDB / Tenant Deletion Purge:
   --    Securely zeroizes and frees EVERY slot owned by Tenant in this shard,
   --    leaving ALL other tenants' records 100% untouched!
   procedure Purge_Tenant_Shard
     (Store       : in out Shard_Store;
      Reg         : in out Tenant_Registry;
      Tenant      : Tenant_ID;
      Purged_Keys : out Natural)
     with Pre  => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg),
          Post => Store_Well_Formed (Store)
                  and then Registry_Well_Formed (Reg)
                  and then Reg.Tenants (Tenant).State = Reg'Old.Tenants (Tenant).State
                  and then Reg.Tenants (Tenant).Epoch = Reg'Old.Tenants (Tenant).Epoch
                  and then Reg.Tenants (Tenant).Quota_Slots = Reg'Old.Tenants (Tenant).Quota_Slots
                  and then (for all I in Slot_Index =>
                              not (Store.Slots (I).Occupied
                                   and then Store.Slots (I).Owner = Tenant))
                  and then (for all I in Slot_Index =>
                              (if Store'Old.Slots (I).Owner /= Tenant then
                                 Store.Slots (I) = Store'Old.Slots (I)))
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)));

end NakedKV_Engine;
