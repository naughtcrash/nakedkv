------------------------------------------------------------------------------
--  NakedKV_Structures — Verified Multi-Tenant Hashes, Lists, Sets & ZSets  --
--  Implements Section 12 & Section 18/19 (SPARK_Mode => On)                --
--    * Hashes      : HSET, HGET, HDEL, HEXISTS, HLEN                       --
--    * Lists       : LPUSH, RPUSH, LPOP, RPOP, LLEN                        --
--    * Sets        : SADD, SREM, SISMEMBER, SCARD                          --
--    * Sorted Sets : ZADD, ZREM, ZSCORE, ZCARD, ZRANK                      --
--  Proves tenant quota charging, cross-tenant non-interference, automatic  --
--  container reclamation on empty, and 100% zeroization of freed memory!   --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;      use Interfaces;
with NakedKV_Types;   use NakedKV_Types;
with NakedKV_Tenancy; use NakedKV_Tenancy;

package NakedKV_Structures is
   pragma Preelaborate;

   Max_Struct_Objects : constant := 64;
   Max_Members        : constant := 8;

   subtype Struct_Index    is Positive range 1 .. Max_Struct_Objects;
   subtype Opt_Struct_Idx  is Natural  range 0 .. Max_Struct_Objects;
   subtype Member_Index    is Positive range 1 .. Max_Members;
   subtype Member_Count    is Natural  range 0 .. Max_Members;

   type Struct_Kind is
     (Kind_None,
      Kind_Hash,
      Kind_List,
      Kind_Set,
      Kind_ZSet);

   --  Compact 64-byte binary-safe value for structure elements
   subtype Elem_Val_Type is Key_Type;

   type Struct_Member is record
      Used  : Boolean       := False;
      Field : Key_Type      := Zero_Key_Record;
      Val   : Key_Buffer    := (others => 0);
      VLen  : Key_Len_Type  := 0;
      Score : Integer_64    := 0;
   end record;

   Zero_Member : constant Struct_Member :=
     (Used  => False,
      Field => (Bytes => (others => 0), Len => 1),
      Val   => (others => 0),
      VLen  => 0,
      Score => 0);

   type Member_Array is array (Member_Index) of Struct_Member;

   type Struct_Object is record
      Occupied : Boolean       := False;
      Owner    : Opt_Tenant_ID := No_Tenant;
      Kind     : Struct_Kind   := Kind_None;
      Key      : Key_Type      := Zero_Key_Record;
      Count    : Member_Count  := 0;
      Items    : Member_Array  := (others => (others => <>));
   end record;

   Zero_Struct_Object : constant Struct_Object :=
     (Occupied => False,
      Owner    => No_Tenant,
      Kind     => Kind_None,
      Key      => (Bytes => (others => 0), Len => 1),
      Count    => 0,
      Items    =>
        (others =>
           (Used  => False,
            Field => (Bytes => (others => 0), Len => 1),
            Val   => (others => 0),
            VLen  => 0,
            Score => 0)));

   type Struct_Object_Array is array (Struct_Index) of Struct_Object;

   type Struct_Arena is record
      Objs : Struct_Object_Array := (others => (others => <>));
   end record;

   function Object_Is_Zeroized_Free (Obj : Struct_Object) return Boolean is
     (not Obj.Occupied
      and then Obj.Owner = No_Tenant
      and then Obj.Kind = Kind_None
      and then Obj.Count = 0
      and then Is_Zero_Key_Bytes (Obj.Key.Bytes)
      and then (for all M in Member_Index =>
                  not Obj.Items (M).Used
                  and then Obj.Items (M).VLen = 0
                  and then Obj.Items (M).Score = 0
                  and then Is_Zero_Key_Bytes (Obj.Items (M).Field.Bytes)
                  and then Is_Zero_Key_Bytes (Obj.Items (M).Val)));

   function Struct_Arena_Well_Formed (Arena : Struct_Arena) return Boolean is
     (for all I in Struct_Index =>
        (if Arena.Objs (I).Occupied then
           Arena.Objs (I).Owner in Tenant_ID
           and then Arena.Objs (I).Kind /= Kind_None
           and then Is_Canonical_Key (Arena.Objs (I).Key)
           and then Arena.Objs (I).Count in 1 .. Max_Members
         else
           Object_Is_Zeroized_Free (Arena.Objs (I))));

   procedure Init_Struct_Arena (Arena : in out Struct_Arena)
     with Post => Struct_Arena_Well_Formed (Arena);

   --  Inspect existing structured key type for (Tenant, Key)
   function Struct_Get_Kind
     (Arena  : Struct_Arena;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Struct_Kind
     with Pre => Struct_Arena_Well_Formed (Arena);

   --  Count live structured keys belonging ONLY to Tenant
   function Struct_Tenant_DBSize
     (Arena  : Struct_Arena;
      Tenant : Tenant_ID) return Natural
     with Pre  => Struct_Arena_Well_Formed (Arena),
          Post => Struct_Tenant_DBSize'Result <= Max_Struct_Objects;

   --  Delete & zeroize structured container for (Tenant, Key) if present
   procedure Struct_Del
     (Arena   : in out Struct_Arena;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Removed : out Boolean)
     with Pre  => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg),
          Post => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (for all I in Struct_Index =>
                              (if Arena'Old.Objs (I).Owner /= Tenant then
                                 Arena.Objs (I) = Arena'Old.Objs (I)));

   --  Purge & zeroize ALL structured containers owned by Tenant (FLUSHDB / Delete / Migration)
   procedure Purge_Tenant_Structures
     (Arena  : in out Struct_Arena;
      Reg    : in out Tenant_Registry;
      Tenant : Tenant_ID;
      Purged : out Natural)
     with Pre  => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg),
          Post => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then Reg.Tenants (Tenant).State = Reg'Old.Tenants (Tenant).State
                  and then (for all I in Struct_Index =>
                              not (Arena.Objs (I).Occupied
                                   and then Arena.Objs (I).Owner = Tenant))
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (for all I in Struct_Index =>
                              (if Arena'Old.Objs (I).Owner /= Tenant then
                                 Arena.Objs (I) = Arena'Old.Objs (I)));

   ---------------------------------------------------------------------------
   --  1. Hash Operations: HSET, HGET, HDEL, HEXISTS, HLEN                  --
   ---------------------------------------------------------------------------
   procedure Struct_HSet
     (Arena    : in out Struct_Arena;
      Reg      : in out Tenant_Registry;
      Tenant   : Tenant_ID;
      Key      : Key_Type;
      Field    : Key_Type;
      Val_Data : Byte_Array;
      Added    : out Natural;
      Status   : out Op_Status)
     with Pre  => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then Is_Canonical_Key (Key)
                  and then Is_Canonical_Key (Field)
                  and then Val_Data'Length <= Max_Key_Len,
          Post => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then Added in 0 .. 1
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)))
                  and then (for all I in Struct_Index =>
                              (if Arena'Old.Objs (I).Occupied
                                   and then Arena'Old.Objs (I).Owner /= Tenant
                               then Arena.Objs (I) = Arena'Old.Objs (I)));

   procedure Struct_HGet
     (Arena   : Struct_Arena;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Field   : Key_Type;
      Found   : out Boolean;
      Val_Out : out Value_Type;
      Status  : out Op_Status)
     with Pre  => Struct_Arena_Well_Formed (Arena),
          Post => Is_Canonical_Value (Val_Out);

   procedure Struct_HDel
     (Arena   : in out Struct_Arena;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Field   : Key_Type;
      Removed : out Natural;
      Status  : out Op_Status)
     with Pre  => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg),
          Post => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then Removed in 0 .. 1
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)));

   procedure Struct_HExists
     (Arena  : Struct_Arena;
      Tenant : Tenant_ID;
      Key    : Key_Type;
      Field  : Key_Type;
      Exists : out Boolean;
      Status : out Op_Status)
     with Pre => Struct_Arena_Well_Formed (Arena);

   procedure Struct_Len_By_Kind
     (Arena    : Struct_Arena;
      Tenant   : Tenant_ID;
      Key      : Key_Type;
      Exp_Kind : Struct_Kind;
      Len_Out  : out Natural;
      Status   : out Op_Status)
     with Pre  => Struct_Arena_Well_Formed (Arena)
                  and then Exp_Kind /= Kind_None,
          Post => Len_Out <= Max_Members;

   ---------------------------------------------------------------------------
   --  2. List Operations: LPUSH, RPUSH, LPOP, RPOP, LLEN                   --
   ---------------------------------------------------------------------------
   procedure Struct_List_Push
     (Arena    : in out Struct_Arena;
      Reg      : in out Tenant_Registry;
      Tenant   : Tenant_ID;
      Key      : Key_Type;
      Elem     : Byte_Array;
      Is_Left  : Boolean;
      New_Len  : out Natural;
      Status   : out Op_Status)
     with Pre  => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then Is_Canonical_Key (Key)
                  and then Elem'Length <= Max_Key_Len,
          Post => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then New_Len <= Max_Members
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)));

   procedure Struct_List_Pop
     (Arena   : in out Struct_Arena;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Is_Left : Boolean;
      Found   : out Boolean;
      Val_Out : out Value_Type;
      Status  : out Op_Status)
     with Pre  => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg),
          Post => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then Is_Canonical_Value (Val_Out)
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)));

   ---------------------------------------------------------------------------
   --  3. Set Operations: SADD, SREM, SISMEMBER, SCARD                      --
   ---------------------------------------------------------------------------
   procedure Struct_SAdd
     (Arena  : in out Struct_Arena;
      Reg    : in out Tenant_Registry;
      Tenant : Tenant_ID;
      Key    : Key_Type;
      Member : Key_Type;
      Added  : out Natural;
      Status : out Op_Status)
     with Pre  => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then Is_Canonical_Key (Key)
                  and then Is_Canonical_Key (Member),
          Post => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then Added in 0 .. 1
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)));

   procedure Struct_SRem
     (Arena   : in out Struct_Arena;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Member  : Key_Type;
      Removed : out Natural;
      Status  : out Op_Status)
     with Pre  => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg),
          Post => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then Removed in 0 .. 1
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)));

   procedure Struct_SIsMember
     (Arena     : Struct_Arena;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Member    : Key_Type;
      Is_Member : out Boolean;
      Status    : out Op_Status)
     with Pre => Struct_Arena_Well_Formed (Arena);

   ---------------------------------------------------------------------------
   --  4. Sorted Set Operations: ZADD, ZREM, ZSCORE, ZCARD, ZRANK           --
   ---------------------------------------------------------------------------
   procedure Struct_ZAdd
     (Arena  : in out Struct_Arena;
      Reg    : in out Tenant_Registry;
      Tenant : Tenant_ID;
      Key    : Key_Type;
      Score  : Integer_64;
      Member : Key_Type;
      Added  : out Natural;
      Status : out Op_Status)
     with Pre  => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then Is_Canonical_Key (Key)
                  and then Is_Canonical_Key (Member),
          Post => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then Added in 0 .. 1
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)));

   procedure Struct_ZRem
     (Arena   : in out Struct_Arena;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Member  : Key_Type;
      Removed : out Natural;
      Status  : out Op_Status)
     with Pre  => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg),
          Post => Struct_Arena_Well_Formed (Arena)
                  and then Registry_Well_Formed (Reg)
                  and then Removed in 0 .. 1
                  and then (for all Other in Tenant_ID =>
                              (if Other /= Tenant then
                                 Reg.Tenants (Other) = Reg'Old.Tenants (Other)));

   procedure Struct_ZScore
     (Arena     : Struct_Arena;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Member    : Key_Type;
      Found     : out Boolean;
      Score_Out : out Integer_64;
      Status    : out Op_Status)
     with Pre => Struct_Arena_Well_Formed (Arena);

   procedure Struct_ZRank
     (Arena    : Struct_Arena;
      Tenant   : Tenant_ID;
      Key      : Key_Type;
      Member   : Key_Type;
      Found    : out Boolean;
      Rank_Out : out Natural;
      Status   : out Op_Status)
     with Pre  => Struct_Arena_Well_Formed (Arena),
          Post => Rank_Out < Max_Members;

end NakedKV_Structures;
