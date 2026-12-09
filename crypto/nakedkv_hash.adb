pragma SPARK_Mode (On);

package body NakedKV_Hash is

   procedure Sip_Round
     (V0, V1, V2, V3 : in out Unsigned_64)
     with Inline
   is
   begin
      V0 := V0 + V1;
      V1 := Rotate_Left (V1, 13);
      V1 := V1 xor V0;
      V0 := Rotate_Left (V0, 32);

      V2 := V2 + V3;
      V3 := Rotate_Left (V3, 16);
      V3 := V3 xor V2;

      V0 := V0 + V3;
      V3 := Rotate_Left (V3, 21);
      V3 := V3 xor V0;

      V2 := V2 + V1;
      V1 := Rotate_Left (V1, 17);
      V1 := V1 xor V2;
      V2 := Rotate_Left (V2, 32);
   end Sip_Round;

   function SipHash_Bytes
     (Seed : Sip_Key;
      Data : Byte_Array) return Unsigned_64
   is
      V0 : Unsigned_64 := Seed.K0 xor 16#736F_6D65_7073_6575#;
      V1 : Unsigned_64 := Seed.K1 xor 16#646F_7261_6E64_6F6D#;
      V2 : Unsigned_64 := Seed.K0 xor 16#6C79_6765_6E65_7261#;
      V3 : Unsigned_64 := Seed.K1 xor 16#7465_6462_7974_6573#;

      Len      : constant Natural := Data'Length;
      Blocks   : constant Natural := Len / 8;
      Rem_Len  : constant Natural := Len mod 8;
      M        : Unsigned_64;
      Last_Blk : Unsigned_64 := Shift_Left (Unsigned_64 (Len) and 16#FF#, 56);
   begin
      if Blocks > 0 then
         for B in 0 .. Blocks - 1 loop
            declare
               Base : constant Positive := Data'First + B * 8;
            begin
               M := Unsigned_64 (Data (Base))
                 or Shift_Left (Unsigned_64 (Data (Base + 1)), 8)
                 or Shift_Left (Unsigned_64 (Data (Base + 2)), 16)
                 or Shift_Left (Unsigned_64 (Data (Base + 3)), 24)
                 or Shift_Left (Unsigned_64 (Data (Base + 4)), 32)
                 or Shift_Left (Unsigned_64 (Data (Base + 5)), 40)
                 or Shift_Left (Unsigned_64 (Data (Base + 6)), 48)
                 or Shift_Left (Unsigned_64 (Data (Base + 7)), 56);
            end;
            V3 := V3 xor M;
            Sip_Round (V0, V1, V2, V3);
            Sip_Round (V0, V1, V2, V3);
            V0 := V0 xor M;
         end loop;
      end if;

      if Rem_Len > 0 then
         for R in 0 .. Rem_Len - 1 loop
            Last_Blk := Last_Blk or
              Shift_Left
                (Unsigned_64 (Data (Data'First + Blocks * 8 + R)),
                 R * 8);
         end loop;
      end if;

      V3 := V3 xor Last_Blk;
      Sip_Round (V0, V1, V2, V3);
      Sip_Round (V0, V1, V2, V3);
      V0 := V0 xor Last_Blk;

      V2 := V2 xor 16#FF#;
      Sip_Round (V0, V1, V2, V3);
      Sip_Round (V0, V1, V2, V3);
      Sip_Round (V0, V1, V2, V3);
      Sip_Round (V0, V1, V2, V3);

      return V0 xor V1 xor V2 xor V3;
   end SipHash_Bytes;

   function Keyed_Tenant_Hash
     (Seed   : Sip_Key;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Unsigned_64
   is
      --  Mix Tenant_ID directly into K0/K1 domain separator so two tenants
      --  with identical external keys hash in strictly distinct domains.
      Domain_Seed : constant Sip_Key :=
        (K0 => Seed.K0 xor (Unsigned_64 (Tenant) * 16#9E37_79B9_7F4A_7C15#),
         K1 => Seed.K1 xor Rotate_Left (Unsigned_64 (Tenant), 19));
   begin
      return SipHash_Bytes (Domain_Seed, Key.Bytes (1 .. Key.Len));
   end Keyed_Tenant_Hash;

   function Constant_Time_Eq_U64 (A, B : Unsigned_64) return Boolean is
      Diff : constant Unsigned_64 := A xor B;
   begin
      return Diff = 0;
   end Constant_Time_Eq_U64;

end NakedKV_Hash;
