------------------------------------------------------------------------------
--  NakedKV_Hash — Collision-Resistant Keyed SipHash-2-4 (SPARK_Mode => On) --
--  Used for (Tenant_ID, Key) shard routing, hash-table indexing, and auth. --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;    use Interfaces;
with NakedKV_Types; use NakedKV_Types;

package NakedKV_Hash is
   pragma Pure;

   type Sip_Key is record
      K0 : Unsigned_64 := 16#0706_0504_0302_0100#;
      K1 : Unsigned_64 := 16#0F0E_0D0C_0B0A_0908#;
   end record;

   Default_Routing_Seed : constant Sip_Key :=
     (K0 => 16#4E61_6B65_644B_5630#,
      K1 => 16#5368_6172_644B_6579#);

   Default_Auth_Seed : constant Sip_Key :=
     (K0 => 16#4175_7468_5365_6564#,
      K1 => 16#5665_7269_6669_6564#);

   --  Keyed SipHash-2-4 over raw bytes
   function SipHash_Bytes
     (Seed : Sip_Key;
      Data : Byte_Array) return Unsigned_64
     with Pre => Data'Length <= 4096;

   --  Domain-separated Keyed SipHash-2-4 over (Tenant_ID, Key_Type)
   function Keyed_Tenant_Hash
     (Seed   : Sip_Key;
      Tenant : Tenant_ID;
      Key    : Key_Type) return Unsigned_64;

   --  Constant-time 64-bit equality (no secret-dependent branch on bit pattern)
   function Constant_Time_Eq_U64 (A, B : Unsigned_64) return Boolean
     with Post => Constant_Time_Eq_U64'Result = (A = B);

end NakedKV_Hash;
