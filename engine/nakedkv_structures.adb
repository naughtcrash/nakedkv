pragma SPARK_Mode (On);

package body NakedKV_Structures is

   procedure Init_Struct_Arena (Arena : in out Struct_Arena) is
   begin
      for I in Struct_Index loop
         pragma Loop_Invariant
           (for all J in Struct_Index'First .. I =>
              (if J < I then Object_Is_Zeroized_Free (Arena.Objs (J))));
         Arena.Objs (I) := Zero_Struct_Object;
      end loop;
   end Init_Struct_Arena;

   procedure Find_Object
     (Arena  : Struct_Arena;
      Tenant : Tenant_ID;
      Key    : Key_Type;
      Idx    : out Opt_Struct_Idx)
     with Pre  => Struct_Arena_Well_Formed (Arena),
          Post => (if Idx /= 0 then
                     Arena.Objs (Idx).Occupied
                     and then Arena.Objs (Idx).Owner = Tenant
                     and then Arena.Objs (Idx).Kind /= Kind_None
                     and then Arena.Objs (Idx).Count in 1 .. Max_Members)
   is
   begin
      Idx := 0;
      for I in Struct_Index loop
         if Arena.Objs (I).Occupied
           and then Arena.Objs (I).Owner = Tenant
           and then Keys_Equal (Arena.Objs (I).Key, Key)
         then
            Idx := I;
            return;
         end if;
      end loop;
   end Find_Object;

   procedure Find_Free_Object
     (Arena : Struct_Arena;
      Idx   : out Opt_Struct_Idx)
     with Pre  => Struct_Arena_Well_Formed (Arena),
          Post => (if Idx /= 0 then not Arena.Objs (Idx).Occupied)
   is
   begin
      Idx := 0;
      for I in Struct_Index loop
         if not Arena.Objs (I).Occupied then
            Idx := I;
            return;
         end if;
      end loop;
   end Find_Free_Object;

   function Struct_Get_Kind
     (Arena  : Struct_Arena;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Struct_Kind
   is
      Idx : Opt_Struct_Idx;
   begin
      Find_Object (Arena, Tenant, Key, Idx);
      if Idx = 0 then
         return Kind_None;
      else
         return Arena.Objs (Idx).Kind;
      end if;
   end Struct_Get_Kind;

   function Struct_Tenant_DBSize
     (Arena  : Struct_Arena;
      Tenant : Tenant_ID) return Natural
   is
      Cnt : Natural := 0;
   begin
      for I in Struct_Index loop
         pragma Loop_Invariant (Cnt <= I - 1);
         if Arena.Objs (I).Occupied and then Arena.Objs (I).Owner = Tenant then
            Cnt := Cnt + 1;
         end if;
      end loop;
      return Cnt;
   end Struct_Tenant_DBSize;

   procedure Struct_Del
     (Arena   : in out Struct_Arena;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Removed : out Boolean)
   is
      Old_Objs : constant Struct_Object_Array := Arena.Objs with Ghost;
   begin
      Removed := False;
      for I in Struct_Index loop
         pragma Loop_Invariant
           (Struct_Arena_Well_Formed (Arena)
            and then Registry_Well_Formed (Reg)
            and then Arena.Objs = Old_Objs);
         if Arena.Objs (I).Occupied
           and then Arena.Objs (I).Owner = Tenant
           and then Keys_Equal (Arena.Objs (I).Key, Key)
         then
            Arena.Objs (I) := Zero_Struct_Object;
            if Reg.Tenants (Tenant).Charged_Slots >= 1 then
               Release_Charged_Slot (Reg, Tenant);
            end if;
            Removed := True;
            return;
         end if;
      end loop;
   end Struct_Del;

   procedure Purge_Tenant_Structures
     (Arena  : in out Struct_Arena;
      Reg    : in out Tenant_Registry;
      Tenant : Tenant_ID;
      Purged : out Natural)
   is
      Old_Objs    : constant Struct_Object_Array := Arena.Objs with Ghost;
      Old_Tenants : constant Tenant_Array        := Reg.Tenants with Ghost;
   begin
      Purged := 0;
      for I in Struct_Index loop
         pragma Loop_Invariant
           (Struct_Arena_Well_Formed (Arena)
            and then Registry_Well_Formed (Reg)
            and then Reg.Tenants (Tenant).State = Old_Tenants (Tenant).State
            and then Purged <= I - 1
            and then (for all J in Struct_Index'First .. I =>
                        (if J < I then
                           not (Arena.Objs (J).Occupied
                                and then Arena.Objs (J).Owner = Tenant)))
            and then (for all J in Struct_Index =>
                        (if Old_Objs (J).Owner /= Tenant then
                           Arena.Objs (J) = Old_Objs (J)))
            and then (for all Other in Tenant_ID =>
                        (if Other /= Tenant then
                           Reg.Tenants (Other) = Old_Tenants (Other))));
         if Arena.Objs (I).Occupied and then Arena.Objs (I).Owner = Tenant then
            Arena.Objs (I) := Zero_Struct_Object;
            if Reg.Tenants (Tenant).Charged_Slots >= 1 then
               Release_Charged_Slot (Reg, Tenant);
            end if;
            Purged := Purged + 1;
         end if;
      end loop;
   end Purge_Tenant_Structures;

   procedure Make_Val_Buf
     (Src  : Byte_Array;
      Buf  : out Key_Buffer;
      VLen : out Key_Len_Type)
     with Pre => Src'Length <= Max_Key_Len
   is
   begin
      Buf  := (others => 0);
      VLen := Src'Length;
      if VLen > 0 then
         for I in 0 .. VLen - 1 loop
            Buf (1 + I) := Src (Src'First + I);
         end loop;
      end if;
   end Make_Val_Buf;

   function Member_Val_To_Value (M : Struct_Member) return Value_Type
     with Post => Is_Canonical_Value (Member_Val_To_Value'Result)
   is
   begin
      if M.VLen = 0 then
         return Empty_Value;
      else
         return Make_Value (M.Val (1 .. M.VLen));
      end if;
   end Member_Val_To_Value;

   function Lex_Less_Key (A, B : Key_Type) return Boolean is
      Min_L : constant Positive := (if A.Len < B.Len then A.Len else B.Len);
   begin
      for I in 1 .. Min_L loop
         if A.Bytes (I) < B.Bytes (I) then
            return True;
         elsif A.Bytes (I) > B.Bytes (I) then
            return False;
         end if;
      end loop;
      return A.Len < B.Len;
   end Lex_Less_Key;

   ---------------------------------------------------------------------------
   --  1. Hash Operations                                                   --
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
   is
      Idx  : Opt_Struct_Idx;
      FIdx : Opt_Struct_Idx;
      VBuf : Key_Buffer;
      VL   : Key_Len_Type;
      Ok_C : Boolean;
   begin
      Added  := 0;
      Status := Status_OK;
      Make_Val_Buf (Val_Data, VBuf, VL);
      Find_Object (Arena, Tenant, Key, Idx);

      if Idx /= 0 then
         if Arena.Objs (Idx).Kind /= Kind_Hash then
            Status := Status_Wrong_Type;
            return;
         end if;
         --  Check if Field already exists in Hash
         for M in Member_Index loop
            if Arena.Objs (Idx).Items (M).Used
              and then Keys_Equal (Arena.Objs (Idx).Items (M).Field, Field)
            then
               Arena.Objs (Idx).Items (M).Val  := VBuf;
               Arena.Objs (Idx).Items (M).VLen := VL;
               Added  := 0;
               Status := Status_OK;
               return;
            end if;
         end loop;
         if Arena.Objs (Idx).Count = Max_Members then
            Status := Status_Arena_Full;
            return;
         end if;
         for M in Member_Index loop
            if not Arena.Objs (Idx).Items (M).Used then
               Arena.Objs (Idx).Items (M) :=
                 (Used => True, Field => Field, Val => VBuf, VLen => VL, Score => 0);
               Arena.Objs (Idx).Count := Arena.Objs (Idx).Count + 1;
               Added  := 1;
               Status := Status_OK;
               return;
            end if;
         end loop;
         Status := Status_Arena_Full;
         return;
      end if;

      --  Allocate new Hash container object and charge 1 tenant quota slot
      Find_Free_Object (Arena, FIdx);
      if FIdx = 0 then
         Status := Status_Arena_Full;
         return;
      end if;
      Try_Charge_Slot (Reg, Tenant, Ok_C);
      if not Ok_C then
         Status := Status_Quota_Exceeded;
         return;
      end if;

      Arena.Objs (FIdx) :=
        (Occupied => True,
         Owner    => Tenant,
         Kind     => Kind_Hash,
         Key      => Key,
         Count    => 1,
         Items    => (1      => (Used => True, Field => Field, Val => VBuf, VLen => VL, Score => 0),
                      others => Zero_Member));
      Added  := 1;
      Status := Status_OK;
   end Struct_HSet;

   procedure Struct_HGet
     (Arena   : Struct_Arena;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Field   : Key_Type;
      Found   : out Boolean;
      Val_Out : out Value_Type;
      Status  : out Op_Status)
   is
      Idx : Opt_Struct_Idx;
   begin
      Found   := False;
      Val_Out := Empty_Value;
      Status  := Status_OK;
      Find_Object (Arena, Tenant, Key, Idx);
      if Idx = 0 then
         return;
      elsif Arena.Objs (Idx).Kind /= Kind_Hash then
         Status := Status_Wrong_Type;
         return;
      end if;

      for M in Member_Index loop
         if Arena.Objs (Idx).Items (M).Used
           and then Keys_Equal (Arena.Objs (Idx).Items (M).Field, Field)
         then
            Found   := True;
            Val_Out := Member_Val_To_Value (Arena.Objs (Idx).Items (M));
            return;
         end if;
      end loop;
   end Struct_HGet;

   procedure Struct_HDel
     (Arena   : in out Struct_Arena;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Field   : Key_Type;
      Removed : out Natural;
      Status  : out Op_Status)
   is
      Idx : Opt_Struct_Idx;
   begin
      Removed := 0;
      Status  := Status_OK;
      Find_Object (Arena, Tenant, Key, Idx);
      if Idx = 0 then
         return;
      elsif Arena.Objs (Idx).Kind /= Kind_Hash then
         Status := Status_Wrong_Type;
         return;
      end if;

      for M in Member_Index loop
         if Arena.Objs (Idx).Items (M).Used
           and then Keys_Equal (Arena.Objs (Idx).Items (M).Field, Field)
         then
            if Arena.Objs (Idx).Count = 1 then
               Arena.Objs (Idx) := Zero_Struct_Object;
               if Reg.Tenants (Tenant).Charged_Slots >= 1 then
                  Release_Charged_Slot (Reg, Tenant);
               end if;
            else
               Arena.Objs (Idx).Items (M) := Zero_Member;
               Arena.Objs (Idx).Count     := Arena.Objs (Idx).Count - 1;
            end if;
            Removed := 1;
            return;
         end if;
      end loop;
   end Struct_HDel;

   procedure Struct_HExists
     (Arena  : Struct_Arena;
      Tenant : Tenant_ID;
      Key    : Key_Type;
      Field  : Key_Type;
      Exists : out Boolean;
      Status : out Op_Status)
   is
      V : Value_Type;
   begin
      Struct_HGet (Arena, Tenant, Key, Field, Exists, V, Status);
   end Struct_HExists;

   procedure Struct_Len_By_Kind
     (Arena    : Struct_Arena;
      Tenant   : Tenant_ID;
      Key      : Key_Type;
      Exp_Kind : Struct_Kind;
      Len_Out  : out Natural;
      Status   : out Op_Status)
   is
      Idx : Opt_Struct_Idx;
   begin
      Len_Out := 0;
      Status  := Status_OK;
      Find_Object (Arena, Tenant, Key, Idx);
      if Idx = 0 then
         return;
      elsif Arena.Objs (Idx).Kind /= Exp_Kind then
         Status := Status_Wrong_Type;
         return;
      end if;
      Len_Out := Arena.Objs (Idx).Count;
   end Struct_Len_By_Kind;

   ---------------------------------------------------------------------------
   --  2. List Operations (Dense 1..Count Ordered Array in Items)           --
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
   is
      Idx  : Opt_Struct_Idx;
      FIdx : Opt_Struct_Idx;
      VBuf : Key_Buffer;
      VL   : Key_Len_Type;
      Ok_C : Boolean;
      N_M  : Struct_Member;
   begin
      New_Len := 0;
      Status  := Status_OK;
      Make_Val_Buf (Elem, VBuf, VL);
      N_M := (Used => True, Field => Zero_Key_Record, Val => VBuf, VLen => VL, Score => 0);
      Find_Object (Arena, Tenant, Key, Idx);

      if Idx /= 0 then
         if Arena.Objs (Idx).Kind /= Kind_List then
            Status := Status_Wrong_Type;
            return;
         elsif Arena.Objs (Idx).Count = Max_Members then
            Status := Status_Arena_Full;
            return;
         end if;

         declare
            C : constant Positive := Arena.Objs (Idx).Count;
         begin
            if Is_Left then
               for K in reverse 1 .. C loop
                  Arena.Objs (Idx).Items (K + 1) := Arena.Objs (Idx).Items (K);
               end loop;
               Arena.Objs (Idx).Items (1) := N_M;
            else
               Arena.Objs (Idx).Items (C + 1) := N_M;
            end if;
            Arena.Objs (Idx).Count := C + 1;
            New_Len := C + 1;
            return;
         end;
      end if;

      Find_Free_Object (Arena, FIdx);
      if FIdx = 0 then
         Status := Status_Arena_Full;
         return;
      end if;
      Try_Charge_Slot (Reg, Tenant, Ok_C);
      if not Ok_C then
         Status := Status_Quota_Exceeded;
         return;
      end if;

      Arena.Objs (FIdx) :=
        (Occupied => True,
         Owner    => Tenant,
         Kind     => Kind_List,
         Key      => Key,
         Count    => 1,
         Items    => (1 => N_M, others => Zero_Member));
      New_Len := 1;
   end Struct_List_Push;

   procedure Struct_List_Pop
     (Arena   : in out Struct_Arena;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Is_Left : Boolean;
      Found   : out Boolean;
      Val_Out : out Value_Type;
      Status  : out Op_Status)
   is
      Idx : Opt_Struct_Idx;
   begin
      Found   := False;
      Val_Out := Empty_Value;
      Status  := Status_OK;
      Find_Object (Arena, Tenant, Key, Idx);
      if Idx = 0 then
         return;
      elsif Arena.Objs (Idx).Kind /= Kind_List then
         Status := Status_Wrong_Type;
         return;
      end if;

      declare
         C : constant Positive := Arena.Objs (Idx).Count;
      begin
         if Is_Left then
            Val_Out := Member_Val_To_Value (Arena.Objs (Idx).Items (1));
         else
            Val_Out := Member_Val_To_Value (Arena.Objs (Idx).Items (C));
         end if;
         Found := True;

         if C = 1 then
            Arena.Objs (Idx) := Zero_Struct_Object;
            if Reg.Tenants (Tenant).Charged_Slots >= 1 then
               Release_Charged_Slot (Reg, Tenant);
            end if;
         else
            if Is_Left then
               for K in 1 .. C - 1 loop
                  Arena.Objs (Idx).Items (K) := Arena.Objs (Idx).Items (K + 1);
               end loop;
            end if;
            Arena.Objs (Idx).Items (C) := Zero_Member;
            Arena.Objs (Idx).Count     := C - 1;
         end if;
      end;
   end Struct_List_Pop;

   ---------------------------------------------------------------------------
   --  3. Set Operations                                                    --
   ---------------------------------------------------------------------------
   procedure Struct_SAdd
     (Arena  : in out Struct_Arena;
      Reg    : in out Tenant_Registry;
      Tenant : Tenant_ID;
      Key    : Key_Type;
      Member : Key_Type;
      Added  : out Natural;
      Status : out Op_Status)
   is
      Idx  : Opt_Struct_Idx;
      FIdx : Opt_Struct_Idx;
      Ok_C : Boolean;
   begin
      Added  := 0;
      Status := Status_OK;
      Find_Object (Arena, Tenant, Key, Idx);

      if Idx /= 0 then
         if Arena.Objs (Idx).Kind /= Kind_Set then
            Status := Status_Wrong_Type;
            return;
         end if;
         for M in Member_Index loop
            if Arena.Objs (Idx).Items (M).Used
              and then Keys_Equal (Arena.Objs (Idx).Items (M).Field, Member)
            then
               Added := 0;
               return;
            end if;
         end loop;
         if Arena.Objs (Idx).Count = Max_Members then
            Status := Status_Arena_Full;
            return;
         end if;
         for M in Member_Index loop
            if not Arena.Objs (Idx).Items (M).Used then
               Arena.Objs (Idx).Items (M) :=
                 (Used => True, Field => Member, Val => (others => 0), VLen => 0, Score => 0);
               Arena.Objs (Idx).Count := Arena.Objs (Idx).Count + 1;
               Added := 1;
               return;
            end if;
         end loop;
         Status := Status_Arena_Full;
         return;
      end if;

      Find_Free_Object (Arena, FIdx);
      if FIdx = 0 then
         Status := Status_Arena_Full;
         return;
      end if;
      Try_Charge_Slot (Reg, Tenant, Ok_C);
      if not Ok_C then
         Status := Status_Quota_Exceeded;
         return;
      end if;

      Arena.Objs (FIdx) :=
        (Occupied => True,
         Owner    => Tenant,
         Kind     => Kind_Set,
         Key      => Key,
         Count    => 1,
         Items    => (1      => (Used => True, Field => Member, Val => (others => 0), VLen => 0, Score => 0),
                      others => Zero_Member));
      Added := 1;
   end Struct_SAdd;

   procedure Struct_SRem
     (Arena   : in out Struct_Arena;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Member  : Key_Type;
      Removed : out Natural;
      Status  : out Op_Status)
   is
      Idx : Opt_Struct_Idx;
   begin
      Removed := 0;
      Status  := Status_OK;
      Find_Object (Arena, Tenant, Key, Idx);
      if Idx = 0 then
         return;
      elsif Arena.Objs (Idx).Kind /= Kind_Set then
         Status := Status_Wrong_Type;
         return;
      end if;

      for M in Member_Index loop
         if Arena.Objs (Idx).Items (M).Used
           and then Keys_Equal (Arena.Objs (Idx).Items (M).Field, Member)
         then
            if Arena.Objs (Idx).Count = 1 then
               Arena.Objs (Idx) := Zero_Struct_Object;
               if Reg.Tenants (Tenant).Charged_Slots >= 1 then
                  Release_Charged_Slot (Reg, Tenant);
               end if;
            else
               Arena.Objs (Idx).Items (M) := Zero_Member;
               Arena.Objs (Idx).Count     := Arena.Objs (Idx).Count - 1;
            end if;
            Removed := 1;
            return;
         end if;
      end loop;
   end Struct_SRem;

   procedure Struct_SIsMember
     (Arena     : Struct_Arena;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Member    : Key_Type;
      Is_Member : out Boolean;
      Status    : out Op_Status)
   is
      Idx : Opt_Struct_Idx;
   begin
      Is_Member := False;
      Status    := Status_OK;
      Find_Object (Arena, Tenant, Key, Idx);
      if Idx = 0 then
         return;
      elsif Arena.Objs (Idx).Kind /= Kind_Set then
         Status := Status_Wrong_Type;
         return;
      end if;

      for M in Member_Index loop
         if Arena.Objs (Idx).Items (M).Used
           and then Keys_Equal (Arena.Objs (Idx).Items (M).Field, Member)
         then
            Is_Member := True;
            return;
         end if;
      end loop;
   end Struct_SIsMember;

   ---------------------------------------------------------------------------
   --  4. Sorted Set Operations                                             --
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
   is
      Idx  : Opt_Struct_Idx;
      FIdx : Opt_Struct_Idx;
      Ok_C : Boolean;
   begin
      Added  := 0;
      Status := Status_OK;
      Find_Object (Arena, Tenant, Key, Idx);

      if Idx /= 0 then
         if Arena.Objs (Idx).Kind /= Kind_ZSet then
            Status := Status_Wrong_Type;
            return;
         end if;
         for M in Member_Index loop
            if Arena.Objs (Idx).Items (M).Used
              and then Keys_Equal (Arena.Objs (Idx).Items (M).Field, Member)
            then
               Arena.Objs (Idx).Items (M).Score := Score;
               Added := 0;
               return;
            end if;
         end loop;
         if Arena.Objs (Idx).Count = Max_Members then
            Status := Status_Arena_Full;
            return;
         end if;
         for M in Member_Index loop
            if not Arena.Objs (Idx).Items (M).Used then
               Arena.Objs (Idx).Items (M) :=
                 (Used => True, Field => Member, Val => (others => 0), VLen => 0, Score => Score);
               Arena.Objs (Idx).Count := Arena.Objs (Idx).Count + 1;
               Added := 1;
               return;
            end if;
         end loop;
         Status := Status_Arena_Full;
         return;
      end if;

      Find_Free_Object (Arena, FIdx);
      if FIdx = 0 then
         Status := Status_Arena_Full;
         return;
      end if;
      Try_Charge_Slot (Reg, Tenant, Ok_C);
      if not Ok_C then
         Status := Status_Quota_Exceeded;
         return;
      end if;

      Arena.Objs (FIdx) :=
        (Occupied => True,
         Owner    => Tenant,
         Kind     => Kind_ZSet,
         Key      => Key,
         Count    => 1,
         Items    => (1      => (Used => True, Field => Member, Val => (others => 0), VLen => 0, Score => Score),
                      others => Zero_Member));
      Added := 1;
   end Struct_ZAdd;

   procedure Struct_ZRem
     (Arena   : in out Struct_Arena;
      Reg     : in out Tenant_Registry;
      Tenant  : Tenant_ID;
      Key     : Key_Type;
      Member  : Key_Type;
      Removed : out Natural;
      Status  : out Op_Status)
   is
      Idx : Opt_Struct_Idx;
   begin
      Removed := 0;
      Status  := Status_OK;
      Find_Object (Arena, Tenant, Key, Idx);
      if Idx = 0 then
         return;
      elsif Arena.Objs (Idx).Kind /= Kind_ZSet then
         Status := Status_Wrong_Type;
         return;
      end if;

      for M in Member_Index loop
         if Arena.Objs (Idx).Items (M).Used
           and then Keys_Equal (Arena.Objs (Idx).Items (M).Field, Member)
         then
            if Arena.Objs (Idx).Count = 1 then
               Arena.Objs (Idx) := Zero_Struct_Object;
               if Reg.Tenants (Tenant).Charged_Slots >= 1 then
                  Release_Charged_Slot (Reg, Tenant);
               end if;
            else
               Arena.Objs (Idx).Items (M) := Zero_Member;
               Arena.Objs (Idx).Count     := Arena.Objs (Idx).Count - 1;
            end if;
            Removed := 1;
            return;
         end if;
      end loop;
   end Struct_ZRem;

   procedure Struct_ZScore
     (Arena     : Struct_Arena;
      Tenant    : Tenant_ID;
      Key       : Key_Type;
      Member    : Key_Type;
      Found     : out Boolean;
      Score_Out : out Integer_64;
      Status    : out Op_Status)
   is
      Idx : Opt_Struct_Idx;
   begin
      Found     := False;
      Score_Out := 0;
      Status    := Status_OK;
      Find_Object (Arena, Tenant, Key, Idx);
      if Idx = 0 then
         return;
      elsif Arena.Objs (Idx).Kind /= Kind_ZSet then
         Status := Status_Wrong_Type;
         return;
      end if;

      for M in Member_Index loop
         if Arena.Objs (Idx).Items (M).Used
           and then Keys_Equal (Arena.Objs (Idx).Items (M).Field, Member)
         then
            Found     := True;
            Score_Out := Arena.Objs (Idx).Items (M).Score;
            return;
         end if;
      end loop;
   end Struct_ZScore;

   procedure Struct_ZRank
     (Arena    : Struct_Arena;
      Tenant   : Tenant_ID;
      Key      : Key_Type;
      Member   : Key_Type;
      Found    : out Boolean;
      Rank_Out : out Natural;
      Status   : out Op_Status)
   is
      Idx      : Opt_Struct_Idx;
      Target_M : Natural := 0;
      T_Score  : Integer_64 := 0;
      Less_Cnt : Natural := 0;
   begin
      Found    := False;
      Rank_Out := 0;
      Status   := Status_OK;
      Find_Object (Arena, Tenant, Key, Idx);
      if Idx = 0 then
         return;
      elsif Arena.Objs (Idx).Kind /= Kind_ZSet then
         Status := Status_Wrong_Type;
         return;
      end if;

      for M in Member_Index loop
         if Arena.Objs (Idx).Items (M).Used
           and then Keys_Equal (Arena.Objs (Idx).Items (M).Field, Member)
         then
            Target_M := M;
            T_Score  := Arena.Objs (Idx).Items (M).Score;
            exit;
         end if;
      end loop;

      if Target_M = 0 then
         return;
      end if;

      for M in Member_Index loop
         pragma Loop_Invariant
           (Less_Cnt <= M - 1
            and then (if M > Target_M then Less_Cnt <= M - 2));
         if M /= Target_M and then Arena.Objs (Idx).Items (M).Used then
            if Arena.Objs (Idx).Items (M).Score < T_Score
              or else (Arena.Objs (Idx).Items (M).Score = T_Score
                       and then Lex_Less_Key (Arena.Objs (Idx).Items (M).Field, Member))
            then
               Less_Cnt := Less_Cnt + 1;
            end if;
         end if;
      end loop;

      Found    := True;
      Rank_Out := Less_Cnt;
   end Struct_ZRank;

end NakedKV_Structures;
