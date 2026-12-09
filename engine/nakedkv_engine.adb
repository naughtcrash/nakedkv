pragma SPARK_Mode (On);

package body NakedKV_Engine is

   function Hash_Start_Slot
     (Seed   : Sip_Key;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Slot_Index
   is
      H : constant Unsigned_64 := Keyed_Tenant_Hash (Seed, Tenant, Key);
      M : constant Unsigned_64 := H mod Unsigned_64 (Max_Slots_Per_Shard);
   begin
      return Slot_Index (Natural (M) + 1);
   end Hash_Start_Slot;

   --  Ghost helper: proves transitivity of Keys_Equal implies uniqueness of match
   procedure Lemma_Unique_Match
     (Store  : Shard_Store;
      Hit    : Slot_Index;
      Tenant : Tenant_ID;
      Key    : Key_Type)
     with Ghost,
          Pre  => Store_Well_Formed (Store)
                  and then Slot_Matches (Store.Slots (Hit), Tenant, Key),
          Post => (for all I in Slot_Index =>
                     (if I /= Hit then
                        not Slot_Matches (Store.Slots (I), Tenant, Key)))
   is
   begin
      for I in Slot_Index loop
         pragma Loop_Invariant
           (for all J in 1 .. I - 1 =>
              (if J /= Hit then
                 not Slot_Matches (Store.Slots (J), Tenant, Key)));
         if I /= Hit
           and then Store.Slots (I).Occupied
           and then Store.Slots (I).Owner = Tenant
         then
            pragma Assert
              (not Keys_Equal (Store.Slots (I).Key, Store.Slots (Hit).Key));
            pragma Assert
              (not Keys_Equal (Store.Slots (I).Key, Key));
         end if;
      end loop;
   end Lemma_Unique_Match;

   function Find_Slot
     (Store  : Shard_Store;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Opt_Slot_Index
   is
      Start : constant Slot_Index :=
        Hash_Start_Slot (Store.Hash_Seed, Tenant, Key);
   begin
      for Idx in Start .. Max_Slots_Per_Shard loop
         pragma Loop_Invariant
           (for all J in Start .. Idx - 1 =>
              not Slot_Matches (Store.Slots (J), Tenant, Key));
         if Slot_Matches (Store.Slots (Idx), Tenant, Key) then
            Lemma_Unique_Match (Store, Idx, Tenant, Key);
            return Idx;
         end if;
      end loop;

      if Start > 1 then
         for Idx in 1 .. Start - 1 loop
            pragma Loop_Invariant
              ((for all J in Start .. Max_Slots_Per_Shard =>
                  not Slot_Matches (Store.Slots (J), Tenant, Key))
               and then
               (for all J in 1 .. Idx - 1 =>
                  not Slot_Matches (Store.Slots (J), Tenant, Key)));
            if Slot_Matches (Store.Slots (Idx), Tenant, Key) then
               Lemma_Unique_Match (Store, Idx, Tenant, Key);
               return Idx;
            end if;
         end loop;
      end if;

      return 0;
   end Find_Slot;

   function Find_Free_Slot
     (Store  : Shard_Store;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Opt_Slot_Index
     with Pre  => Store_Well_Formed (Store),
          Post => (if Find_Free_Slot'Result = 0 then
                     (for all I in Slot_Index => Store.Slots (I).Occupied)
                   else
                     not Store.Slots (Find_Free_Slot'Result).Occupied)
   is
      Start : constant Slot_Index :=
        Hash_Start_Slot (Store.Hash_Seed, Tenant, Key);
   begin
      for Idx in Start .. Max_Slots_Per_Shard loop
         pragma Loop_Invariant
           (for all J in Start .. Idx - 1 => Store.Slots (J).Occupied);
         if not Store.Slots (Idx).Occupied then
            return Idx;
         end if;
      end loop;

      if Start > 1 then
         for Idx in 1 .. Start - 1 loop
            pragma Loop_Invariant
              ((for all J in Start .. Max_Slots_Per_Shard => Store.Slots (J).Occupied)
               and then (for all J in 1 .. Idx - 1 => Store.Slots (J).Occupied));
            if not Store.Slots (Idx).Occupied then
               return Idx;
            end if;
         end loop;
      end if;

      return 0;
   end Find_Free_Slot;

   procedure Theorem_Single_Slot_Non_Interference
     (Old_Store    : Shard_Store;
      New_Store    : Shard_Store;
      Mod_Idx      : Slot_Index;
      Mod_Tenant   : Tenant_ID;
      Mod_Key      : Key_Type;
      Query_Tenant : Tenant_ID;
      Query_Key    : Key_Type)
   is
      pragma Unreferenced (Mod_Tenant, Mod_Key);
      Old_Hit : constant Opt_Slot_Index :=
        Find_Slot (Old_Store, Query_Tenant, Query_Key);
      New_Hit : constant Opt_Slot_Index :=
        Find_Slot (New_Store, Query_Tenant, Query_Key);
   begin
      pragma Assert
        (not Slot_Matches (Old_Store.Slots (Mod_Idx), Query_Tenant, Query_Key));
      pragma Assert
        (not Slot_Matches (New_Store.Slots (Mod_Idx), Query_Tenant, Query_Key));

      if Old_Hit = 0 then
         pragma Assert (New_Hit = 0);
      else
         pragma Assert (Old_Hit /= Mod_Idx);
         pragma Assert
           (Slot_Matches (New_Store.Slots (Old_Hit), Query_Tenant, Query_Key));
         pragma Assert (New_Hit = Old_Hit);
      end if;
   end Theorem_Single_Slot_Non_Interference;

   procedure Theorem_Cross_Tenant_Non_Interference
     (Old_Store    : Shard_Store;
      New_Store    : Shard_Store;
      Act_Tenant   : Tenant_ID;
      Query_Tenant : Tenant_ID;
      Query_Key    : Key_Type)
   is
      pragma Unreferenced (Act_Tenant);
      Old_Hit : constant Opt_Slot_Index :=
        Find_Slot (Old_Store, Query_Tenant, Query_Key);
      New_Hit : constant Opt_Slot_Index :=
        Find_Slot (New_Store, Query_Tenant, Query_Key);
   begin
      if Old_Hit = 0 then
         if New_Hit /= 0 then
            pragma Assert (New_Store.Slots (New_Hit).Owner = Query_Tenant);
            pragma Assert (Old_Store.Slots (New_Hit) = New_Store.Slots (New_Hit));
            pragma Assert (False);
         end if;
      else
         pragma Assert (Old_Store.Slots (Old_Hit).Owner = Query_Tenant);
         pragma Assert (New_Store.Slots (Old_Hit) = Old_Store.Slots (Old_Hit));
         pragma Assert
           (Slot_Matches (New_Store.Slots (Old_Hit), Query_Tenant, Query_Key));
         pragma Assert (New_Hit = Old_Hit);
      end if;
   end Theorem_Cross_Tenant_Non_Interference;

   procedure Zeroize_Slot (E : out Slot_Entry)
     with Inline,
          Post => Slot_Is_Zeroized_Free (E)
   is
   begin
      E.Occupied  := False;
      E.Owner     := No_Tenant;
      E.Expire_At := No_Expiration;
      Secure_Zero_Key (E.Key);
      Secure_Zero_Value (E.Val);
   end Zeroize_Slot;

   procedure Init_Store (Store : in out Shard_Store) is
   begin
      Store.Hash_Seed  := Default_Routing_Seed;
      Store.Live_Count := 0;
      for I in Slot_Index loop
         pragma Loop_Invariant
           (for all J in 1 .. I - 1 =>
              Slot_Is_Zeroized_Free (Store.Slots (J)));
         Zeroize_Slot (Store.Slots (I));
      end loop;
   end Init_Store;

   procedure Evict_One_Tenant_Local
     (Store   : in out Shard_Store;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Evicted : out Boolean)
   is
   begin
      Evicted := False;
      if Reg.Tenants (Tenant).Charged_Slots = 0 then
         return;
      end if;

      for Idx in Slot_Index loop
         if Store.Slots (Idx).Occupied
           and then Store.Slots (Idx).Owner = Tenant
         then
            Zeroize_Slot (Store.Slots (Idx));
            if Store.Live_Count > 0 then
               Store.Live_Count := Store.Live_Count - 1;
            end if;
            Release_Charged_Slot (Reg, Tenant);
            Evicted := True;
            return;
         end if;
      end loop;
   end Evict_One_Tenant_Local;

   procedure Engine_Set
     (Store     : in out Shard_Store;
      Reg       : in out Tenant_Registry;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Val       : Value_Type;
      Expire_At : Tick_Type := No_Expiration;
      Status    : out Op_Status;
      Did_Evict : out Boolean)
   is
      Existing_Idx : Opt_Slot_Index;
      Target_Idx   : Opt_Slot_Index;
      Charged_OK   : Boolean;
      Evict_OK     : Boolean;
   begin
      Did_Evict := False;

      if Reg.Tenants (Tenant).State /= State_Active then
         Status := Status_Tenant_Inactive;
         return;
      end if;

      Existing_Idx := Find_Slot (Store, Tenant, Key);

      if Existing_Idx /= 0 then
         --  In-place update of existing key owned by Tenant (0 net quota delta)
         Store.Slots (Existing_Idx).Val       := Val;
         Store.Slots (Existing_Idx).Expire_At := Expire_At;
         pragma Assert (Keys_Equal (Key, Key));
         pragma Assert (Find_Slot (Store, Tenant, Key) = Existing_Idx);
         Status := Status_OK;
         return;
      end if;

      --  New key insertion: check quota first
      Try_Charge_Slot (Reg, Tenant, Charged_OK);

      if not Charged_OK then
         if Reg.Tenants (Tenant).Eviction = Policy_Tenant_Local_Evict then
            Evict_One_Tenant_Local (Store, Reg, Tenant, Evict_OK);
            if not Evict_OK then
               Status := Status_Quota_Exceeded;
               return;
            end if;
            Did_Evict := True;
            Try_Charge_Slot (Reg, Tenant, Charged_OK);
            pragma Assert (Charged_OK);
         else
            Status := Status_Quota_Exceeded;
            return;
         end if;
      end if;

      --  Notice: after possible eviction, Find_Slot (Store, Tenant, Key) is still 0
      pragma Assert (Find_Slot (Store, Tenant, Key) = 0);

      Target_Idx := Find_Free_Slot (Store, Tenant, Key);
      if Target_Idx = 0 then
         --  Shard arena full: roll back slot charge if we didn't evict, or
         --  if we didn't evict we restore exact Reg'Old!
         --  Note: if Did_Evict was True, Target_Idx CANNOT be 0 because
         --  Evict_One_Tenant_Local just freed a slot in Store!
         pragma Assert (not Did_Evict);
         Release_Charged_Slot (Reg, Tenant);
         Status := Status_Arena_Full;
         return;
      end if;

      --  Verify memory reuse precondition: Target_Idx is 100% zeroized!
      pragma Assert (Slot_Is_Zeroized_Free (Store.Slots (Target_Idx)));

      Store.Slots (Target_Idx) :=
        (Occupied  => True,
         Owner     => Tenant,
         Key       => Key,
         Val       => Val,
         Expire_At => Expire_At);

      if Store.Live_Count < Max_Slots_Per_Shard then
         Store.Live_Count := Store.Live_Count + 1;
      end if;

      pragma Assert (Keys_Equal (Key, Key));
      pragma Assert (Slot_Matches (Store.Slots (Target_Idx), Tenant, Key));
      pragma Assert (Store_Well_Formed (Store));
      pragma Assert (Find_Slot (Store, Tenant, Key) = Target_Idx);

      Status := Status_OK;
   end Engine_Set;

   procedure Engine_Get
     (Store     : Shard_Store;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Now_Ticks : Tick_Type;
      Found     : out Boolean;
      Val_Out   : out Value_Type)
   is
      Idx : constant Opt_Slot_Index := Find_Slot (Store, Tenant, Key);
   begin
      if Idx = 0 or else Is_Expired (Store.Slots (Idx).Expire_At, Now_Ticks) then
         Found   := False;
         Val_Out := Empty_Value;
      else
         Found   := True;
         Val_Out := Store.Slots (Idx).Val;
      end if;
      pragma Assert (Model_Lookup (Store, Tenant, Key).Present = (Idx /= 0));
   end Engine_Get;

   procedure Engine_Del
     (Store   : in out Shard_Store;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Removed : out Boolean)
   is
      Idx : constant Opt_Slot_Index := Find_Slot (Store, Tenant, Key);
   begin
      if Idx = 0 then
         Removed := False;
         return;
      end if;

      Zeroize_Slot (Store.Slots (Idx));
      if Store.Live_Count > 0 then
         Store.Live_Count := Store.Live_Count - 1;
      end if;

      if Reg.Tenants (Tenant).Charged_Slots >= 1 then
         Release_Charged_Slot (Reg, Tenant);
      end if;

      pragma Assert (Store_Well_Formed (Store));
      pragma Assert (Find_Slot (Store, Tenant, Key) = 0);
      Removed := True;
   end Engine_Del;

   function Engine_Exists
     (Store     : Shard_Store;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Now_Ticks : Tick_Type) return Boolean
   is
      Idx : constant Opt_Slot_Index := Find_Slot (Store, Tenant, Key);
   begin
      if Idx = 0 then
         return False;
      else
         return not Is_Expired (Store.Slots (Idx).Expire_At, Now_Ticks);
      end if;
   end Engine_Exists;

   procedure Engine_Set_NX
     (Store     : in out Shard_Store;
      Reg       : in out Tenant_Registry;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Val       : Value_Type;
      Now_Ticks : Tick_Type;
      Inserted  : out Boolean;
      Status    : out Op_Status)
   is
      Idx       : constant Opt_Slot_Index := Find_Slot (Store, Tenant, Key);
      Was_Rm    : Boolean;
      Did_Evict : Boolean;
   begin
      if Idx /= 0 then
         if not Is_Expired (Store.Slots (Idx).Expire_At, Now_Ticks) then
            Inserted := False;
            Status   := Status_OK;
            return;
         end if;
         --  Reclaim lazily expired entry owned by Tenant before inserting
         Engine_Del (Store, Reg, Tenant, Key, Was_Rm);
      end if;

      Engine_Set
        (Store     => Store,
         Reg       => Reg,
         Tenant    => Tenant,
         Key       => Key,
         Val       => Val,
         Expire_At => No_Expiration,
         Status    => Status,
         Did_Evict => Did_Evict);
      Inserted := (Status = Status_OK);
   end Engine_Set_NX;

   procedure Engine_Get_Del
     (Store     : in out Shard_Store;
      Reg       : in out Tenant_Registry;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Now_Ticks : Tick_Type;
      Found     : out Boolean;
      Val_Out   : out Value_Type)
   is
      Idx    : constant Opt_Slot_Index := Find_Slot (Store, Tenant, Key);
      Was_Rm : Boolean;
   begin
      if Idx = 0 then
         Found   := False;
         Val_Out := Empty_Value;
         return;
      end if;

      if Is_Expired (Store.Slots (Idx).Expire_At, Now_Ticks) then
         Found   := False;
         Val_Out := Empty_Value;
      else
         Found   := True;
         Val_Out := Store.Slots (Idx).Val;
      end if;

      Engine_Del (Store, Reg, Tenant, Key, Was_Rm);
   end Engine_Get_Del;

   procedure Parse_Int64
     (Val     : Value_Type;
      Success : out Boolean;
      Result  : out Integer_64)
   is
      Neg     : Boolean := False;
      Start   : Positive := 1;
      Acc     : Unsigned_64 := 0;
      Max_Mag : Unsigned_64;
      B       : Byte;
      Digit   : Unsigned_64;
   begin
      Result  := 0;
      Success := False;

      if Val.Len = 0 or else Val.Len > 20 then
         return;
      end if;

      if Val.Bytes (1) = Character'Pos ('-') then
         if Val.Len = 1 then
            return;
         end if;
         Neg   := True;
         Start := 2;
      end if;

      --  Redis rejects leading zeros like "01" or "-0"
      if Val.Bytes (Start) = Character'Pos ('0') and then Val.Len > Start then
         return;
      end if;
      if Neg and then Val.Bytes (Start) = Character'Pos ('0') then
         return;
      end if;

      Max_Mag :=
        (if Neg then 9_223_372_036_854_775_808
         else 9_223_372_036_854_775_807);

      for I in Start .. Val.Len loop
         pragma Loop_Invariant (Acc <= Max_Mag);
         B := Val.Bytes (I);
         if B < Character'Pos ('0') or else B > Character'Pos ('9') then
            return;
         end if;
         Digit := Unsigned_64 (B - Character'Pos ('0'));
         if Acc > (Max_Mag - Digit) / 10 then
            return;
         end if;
         Acc := Acc * 10 + Digit;
      end loop;

      if Neg then
         if Acc = 9_223_372_036_854_775_808 then
            Result := Integer_64'First;
         else
            Result := -Integer_64 (Acc);
         end if;
      else
         Result := Integer_64 (Acc);
      end if;
      Success := True;
   end Parse_Int64;

   procedure Format_Int64
     (Num : Integer_64;
      Val : out Value_Type)
   is
      Neg   : constant Boolean := (Num < 0);
      Mag   : Unsigned_64;
      Temp  : Byte_Array (1 .. 20) := (others => 0);
      Count : Natural := 0;
      Pos   : Natural := 0;
   begin
      Val := Empty_Value;

      if Num = 0 then
         Val.Bytes (1) := Character'Pos ('0');
         Val.Len       := 1;
         return;
      end if;

      if Num = Integer_64'First then
         Mag := 9_223_372_036_854_775_808;
      elsif Neg then
         Mag := Unsigned_64 (-Num);
      else
         Mag := Unsigned_64 (Num);
      end if;

      for Step in 1 .. 19 loop
         pragma Loop_Invariant (Count < Step and then Count <= 18);
         exit when Mag = 0;
         Count        := Count + 1;
         Temp (Count) := Byte (Character'Pos ('0') + Natural (Mag mod 10));
         Mag          := Mag / 10;
      end loop;

      if Mag > 0 and then Count < 19 then
         Count        := Count + 1;
         Temp (Count) := Byte (Character'Pos ('0') + Natural (Mag mod 10));
      end if;

      if Count = 0 then
         Count    := 1;
         Temp (1) := Character'Pos ('0');
      end if;

      if Neg then
         Pos             := 1;
         Val.Bytes (Pos) := Character'Pos ('-');
      end if;

      for K in 1 .. Count loop
         pragma Loop_Invariant
           (Pos = (if Neg then K else K - 1)
            and then Count in 1 .. 19
            and then (for all J in Pos + 1 .. Max_Val_Len => Val.Bytes (J) = 0));
         Pos             := Pos + 1;
         Val.Bytes (Pos) := Temp (Count - K + 1);
      end loop;

      Val.Len := Pos;
   end Format_Int64;

   procedure Engine_Incr_By
     (Store     : in out Shard_Store;
      Reg       : in out Tenant_Registry;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Delta_Val : Integer_64;
      Now_Ticks : Tick_Type;
      New_Val   : out Integer_64;
      Status    : out Op_Status)
   is
      Idx       : constant Opt_Slot_Index := Find_Slot (Store, Tenant, Key);
      Cur_Int   : Integer_64 := 0;
      Saved_Exp : Tick_Type  := No_Expiration;
      Parse_OK  : Boolean;
      Fmt_Val   : Value_Type;
      Did_Evict : Boolean;
      Was_Rm    : Boolean;
   begin
      New_Val := 0;

      if Reg.Tenants (Tenant).State /= State_Active then
         Status := Status_Tenant_Inactive;
         return;
      end if;

      if Idx /= 0 then
         if Is_Expired (Store.Slots (Idx).Expire_At, Now_Ticks) then
            Engine_Del (Store, Reg, Tenant, Key, Was_Rm);
            Cur_Int   := 0;
            Saved_Exp := No_Expiration;
         else
            Parse_Int64 (Store.Slots (Idx).Val, Parse_OK, Cur_Int);
            if not Parse_OK then
               Status := Status_Not_Integer;
               return;
            end if;
            Saved_Exp := Store.Slots (Idx).Expire_At;
         end if;
      end if;

      if Delta_Val > 0 and then Cur_Int > Integer_64'Last - Delta_Val then
         Status := Status_Numeric_Overflow;
         return;
      elsif Delta_Val < 0 and then Cur_Int < Integer_64'First - Delta_Val then
         Status := Status_Numeric_Overflow;
         return;
      end if;

      New_Val := Cur_Int + Delta_Val;
      Format_Int64 (New_Val, Fmt_Val);

      Engine_Set
        (Store     => Store,
         Reg       => Reg,
         Tenant    => Tenant,
         Key       => Key,
         Val       => Fmt_Val,
         Expire_At => Saved_Exp,
         Status    => Status,
         Did_Evict => Did_Evict);
   end Engine_Incr_By;

   procedure Engine_Set_Expire
     (Store        : in out Shard_Store;
      Reg          : in out Tenant_Registry;
      Tenant       : Tenant_ID;
      Key          : Key_Type;
      Now_Ticks    : Tick_Type;
      New_Deadline : Tick_Type;
      Updated      : out Boolean)
   is
      Idx    : constant Opt_Slot_Index := Find_Slot (Store, Tenant, Key);
      Was_Rm : Boolean;
   begin
      if Idx = 0 then
         Updated := False;
         return;
      end if;

      if Is_Expired (Store.Slots (Idx).Expire_At, Now_Ticks) then
         Engine_Del (Store, Reg, Tenant, Key, Was_Rm);
         Updated := False;
         return;
      end if;

      if New_Deadline <= Now_Ticks then
         Engine_Del (Store, Reg, Tenant, Key, Was_Rm);
         Updated := True;
      else
         Store.Slots (Idx).Expire_At := New_Deadline;
         Updated := True;
      end if;
   end Engine_Set_Expire;

   procedure Engine_Persist
     (Store     : in out Shard_Store;
      Reg       : in out Tenant_Registry;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Now_Ticks : Tick_Type;
      Persisted : out Boolean)
   is
      Idx    : constant Opt_Slot_Index := Find_Slot (Store, Tenant, Key);
      Was_Rm : Boolean;
   begin
      if Idx = 0 then
         Persisted := False;
         return;
      end if;

      if Is_Expired (Store.Slots (Idx).Expire_At, Now_Ticks) then
         Engine_Del (Store, Reg, Tenant, Key, Was_Rm);
         Persisted := False;
         return;
      end if;

      if Store.Slots (Idx).Expire_At = No_Expiration then
         Persisted := False;
      else
         Store.Slots (Idx).Expire_At := No_Expiration;
         Persisted := True;
      end if;
   end Engine_Persist;

   function Engine_PTTL
     (Store     : Shard_Store;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Now_Ticks : Tick_Type) return Integer_64
   is
      Idx : constant Opt_Slot_Index := Find_Slot (Store, Tenant, Key);
      Rem_Ticks : Tick_Type;
   begin
      if Idx = 0 or else Is_Expired (Store.Slots (Idx).Expire_At, Now_Ticks) then
         return -2;
      elsif Store.Slots (Idx).Expire_At = No_Expiration then
         return -1;
      else
         Rem_Ticks := Store.Slots (Idx).Expire_At - Now_Ticks;
         if Rem_Ticks > Tick_Type (Integer_64'Last) then
            return Integer_64'Last;
         else
            return Integer_64 (Rem_Ticks);
         end if;
      end if;
   end Engine_PTTL;

   function Engine_Tenant_DBSize
     (Store     : Shard_Store;
      Tenant    : Tenant_ID;
      Now_Ticks : Tick_Type) return Natural
   is
      Count : Natural := 0;
   begin
      for I in Slot_Index loop
         pragma Loop_Invariant (Count <= I - 1);
         if Store.Slots (I).Occupied
           and then Store.Slots (I).Owner = Tenant
           and then not Is_Expired (Store.Slots (I).Expire_At, Now_Ticks)
         then
            Count := Count + 1;
         end if;
      end loop;
      return Count;
   end Engine_Tenant_DBSize;

   procedure Purge_Tenant_Shard
     (Store       : in out Shard_Store;
      Reg         : in out Tenant_Registry;
      Tenant      : Tenant_ID;
      Purged_Keys : out Natural)
   is
      Old_Store   : constant Shard_Store  := Store with Ghost;
      Old_Tenants : constant Tenant_Array := Reg.Tenants with Ghost;
   begin
      Purged_Keys := 0;
      for I in Slot_Index loop
         pragma Loop_Invariant
           (Purged_Keys <= I - 1
            and then Store_Well_Formed (Store)
            and then Registry_Well_Formed (Reg)
            and then Reg.Tenants (Tenant).State = Old_Tenants (Tenant).State
            and then Reg.Tenants (Tenant).Epoch = Old_Tenants (Tenant).Epoch
            and then Reg.Tenants (Tenant).Quota_Slots = Old_Tenants (Tenant).Quota_Slots
            and then (for all J in 1 .. I - 1 =>
                        not (Store.Slots (J).Occupied
                             and then Store.Slots (J).Owner = Tenant))
            and then (for all J in I .. Max_Slots_Per_Shard =>
                        Store.Slots (J) = Old_Store.Slots (J))
            and then (for all J in 1 .. I - 1 =>
                        (if Old_Store.Slots (J).Owner /= Tenant then
                           Store.Slots (J) = Old_Store.Slots (J)))
            and then (for all Other in Tenant_ID =>
                        (if Other /= Tenant then
                           Reg.Tenants (Other) = Old_Tenants (Other))));

         if Store.Slots (I).Occupied
           and then Store.Slots (I).Owner = Tenant
         then
            Zeroize_Slot (Store.Slots (I));
            if Store.Live_Count > 0 then
               Store.Live_Count := Store.Live_Count - 1;
            end if;
            if Reg.Tenants (Tenant).Charged_Slots >= 1 then
               Release_Charged_Slot (Reg, Tenant);
            end if;
            Purged_Keys := Purged_Keys + 1;
         end if;
      end loop;
   end Purge_Tenant_Shard;

end NakedKV_Engine;
