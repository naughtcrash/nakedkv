pragma SPARK_Mode (On);

package body NakedKV_Types is

   function Keys_Equal (A, B : Key_Type) return Boolean is
   begin
      if A.Len /= B.Len then
         return False;
      end if;

      for I in 1 .. A.Len loop
         pragma Loop_Invariant
           (for all J in 1 .. I - 1 => A.Bytes (J) = B.Bytes (J));
         if A.Bytes (I) /= B.Bytes (I) then
            return False;
         end if;
      end loop;
      return True;
   end Keys_Equal;

   function Values_Equal (A, B : Value_Type) return Boolean is
   begin
      if A.Len /= B.Len then
         return False;
      end if;

      for I in 1 .. A.Len loop
         pragma Loop_Invariant
           (for all J in 1 .. I - 1 => A.Bytes (J) = B.Bytes (J));
         if A.Bytes (I) /= B.Bytes (I) then
            return False;
         end if;
      end loop;
      return True;
   end Values_Equal;

   function Make_Key (Raw : Byte_Array) return Key_Type is
      Res : Key_Type := (Bytes => (others => 0), Len => Raw'Length);
   begin
      for Offset in 0 .. Raw'Length - 1 loop
         pragma Loop_Invariant
           (for all I in Res.Len + 1 .. Max_Key_Len => Res.Bytes (I) = 0);
         Res.Bytes (Offset + 1) := Raw (Raw'First + Offset);
      end loop;
      return Res;
   end Make_Key;

   function Make_Key_From_String (S : String) return Key_Type is
      Res : Key_Type := (Bytes => (others => 0), Len => S'Length);
   begin
      for Offset in 0 .. S'Length - 1 loop
         pragma Loop_Invariant
           (for all I in Res.Len + 1 .. Max_Key_Len => Res.Bytes (I) = 0);
         Res.Bytes (Offset + 1) := Byte (Character'Pos (S (S'First + Offset)));
      end loop;
      return Res;
   end Make_Key_From_String;

   function Make_Value (Raw : Byte_Array) return Value_Type is
      Res : Value_Type := (Bytes => (others => 0), Len => Raw'Length);
   begin
      if Raw'Length > 0 then
         for Offset in 0 .. Raw'Length - 1 loop
            pragma Loop_Invariant
              (for all I in Res.Len + 1 .. Max_Val_Len => Res.Bytes (I) = 0);
            Res.Bytes (Offset + 1) := Raw (Raw'First + Offset);
         end loop;
      end if;
      return Res;
   end Make_Value;

   function Make_Value_From_String (S : String) return Value_Type is
      Res : Value_Type := (Bytes => (others => 0), Len => S'Length);
   begin
      if S'Length > 0 then
         for Offset in 0 .. S'Length - 1 loop
            pragma Loop_Invariant
              (for all I in Res.Len + 1 .. Max_Val_Len => Res.Bytes (I) = 0);
            Res.Bytes (Offset + 1) := Byte (Character'Pos (S (S'First + Offset)));
         end loop;
      end if;
      return Res;
   end Make_Value_From_String;

   procedure Secure_Zero_Key (K : out Key_Type) is
   begin
      K := (Bytes => (others => 0), Len => 1);
   end Secure_Zero_Key;

   procedure Secure_Zero_Value (V : out Value_Type) is
   begin
      V := (Bytes => (others => 0), Len => 0);
   end Secure_Zero_Value;

end NakedKV_Types;
