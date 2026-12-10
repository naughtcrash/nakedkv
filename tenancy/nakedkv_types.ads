------------------------------------------------------------------------------
--  NakedKV.Types — Core Hardware-Independent Verified Types                --
--  Layer: Tenancy / Engine Foundation (SPARK_Mode => On)                   --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces; use Interfaces;

package NakedKV_Types is
   pragma Pure;

   NakedKV_Version_String : constant String := "0.3.0-M0..M15";

   --  Wire Protocol Version (Section 3: RESP2 followed by RESP3)
   type Resp_Proto_Ver is (Proto_RESP2, Proto_RESP3);

   --  Binary-safe byte primitives
   subtype Byte is Unsigned_8;
   type Byte_Array is array (Positive range <>) of Byte;

   --  Multi-Tenant Identity (Section 8: distinct internal type, never a key prefix)
   Max_Tenants : constant := 16;
   type Opt_Tenant_ID is range 0 .. Max_Tenants;
   subtype Tenant_ID is Opt_Tenant_ID range 1 .. Max_Tenants;
   No_Tenant : constant Opt_Tenant_ID := 0;

   --  Lifecycle Epochs and Credential Generations (Section 16 & 23)
   subtype Epoch_Type is Unsigned_32;
   subtype Cred_Gen_Type is Unsigned_32;

   --  Multicore Workers and Logical Shards (Section 6 & 7)
   Max_Cores  : constant := 16;
   Max_Shards : constant := 16;

   type Core_ID is range 0 .. Max_Cores - 1;
   type Shard_ID is range 0 .. Max_Shards - 1;

   --  Bounded Binary-Safe Keys and Values (Section 8, 12, 13)
   Max_Key_Len : constant := 64;
   Max_Val_Len : constant := 256;

   subtype Key_Len_Type is Natural range 0 .. Max_Key_Len;
   subtype Valid_Key_Len is Positive range 1 .. Max_Key_Len;
   subtype Key_Buffer is Byte_Array (1 .. Max_Key_Len);

   subtype Val_Len_Type is Natural range 0 .. Max_Val_Len;
   subtype Val_Buffer is Byte_Array (1 .. Max_Val_Len);

   --  Canonical zero-padded Key_Type: unused bytes (Len + 1 .. Max_Key_Len) are 0
   --  to prevent stale padding memory disclosure across tenants.
   type Key_Type is record
      Bytes : Key_Buffer    := (others => 0);
      Len   : Valid_Key_Len := 1;
   end record;

   type Value_Type is record
      Bytes : Val_Buffer   := (others => 0);
      Len   : Val_Len_Type := 0;
   end record;

   Zero_Key_Record : constant Key_Type :=
     (Bytes => (others => 0),
      Len   => 1);

   Empty_Value : constant Value_Type :=
     (Bytes => (others => 0),
      Len   => 0);

   --  Arena / Storage Slot Accounting Types
   Max_Slots_Per_Shard : constant := 64;
   Total_System_Slots  : constant := Max_Shards * Max_Slots_Per_Shard;
   System_Reserve_Slots : constant := 16;

   subtype Opt_Slot_Index is Natural range 0 .. Max_Slots_Per_Shard;
   subtype Slot_Index is Positive range 1 .. Max_Slots_Per_Shard;
   subtype Slot_Count_Type is Natural range 0 .. Total_System_Slots;

   --  Monotonic Time Ticks (milliseconds) for TTL / PTTL / Expiration
   subtype Tick_Type is Unsigned_64;
   No_Expiration : constant Tick_Type := 0;

   --  Operation Result Status Codes
   type Op_Status is
     (Status_OK,
      Status_Not_Found,
      Status_Unauthenticated,
      Status_Forbidden_Role,
      Status_Tenant_Inactive,
      Status_Stale_Epoch,
      Status_Quota_Exceeded,
      Status_Arena_Full,
      Status_Rate_Limited,
      Status_Not_Integer,
      Status_Numeric_Overflow,
      Status_Invalid_Argument,
      Status_Queue_Full,
      Status_Wrong_Type,
      Status_Unsupported_Command);

   --  Zeroization Verification Predicates
   function Is_Zero_Key_Bytes (B : Key_Buffer) return Boolean is
     (for all I in Key_Buffer'Range => B (I) = 0);

   function Is_Zero_Val_Bytes (B : Val_Buffer) return Boolean is
     (for all I in Val_Buffer'Range => B (I) = 0);

   function Is_Canonical_Key (K : Key_Type) return Boolean is
     (for all I in K.Len + 1 .. Max_Key_Len => K.Bytes (I) = 0);

   function Is_Canonical_Value (V : Value_Type) return Boolean is
     (for all I in V.Len + 1 .. Max_Val_Len => V.Bytes (I) = 0);

   --  Exact Binary-Safe Slice Equality
   function Keys_Equal (A, B : Key_Type) return Boolean
     with Post =>
       Keys_Equal'Result =
         (A.Len = B.Len
          and then (for all I in 1 .. A.Len => A.Bytes (I) = B.Bytes (I)));

   function Values_Equal (A, B : Value_Type) return Boolean
     with Post =>
       Values_Equal'Result =
         (A.Len = B.Len
          and then (for all I in 1 .. A.Len => A.Bytes (I) = B.Bytes (I)));

   --  Safe Constructors with Guaranteed Tail Zeroization
   function Make_Key (Raw : Byte_Array) return Key_Type
     with Pre  => Raw'Length in 1 .. Max_Key_Len,
          Post => Make_Key'Result.Len = Raw'Length
                  and then Is_Canonical_Key (Make_Key'Result);

   function Make_Key_From_String (S : String) return Key_Type
     with Pre  => S'Length in 1 .. Max_Key_Len,
          Post => Make_Key_From_String'Result.Len = S'Length
                  and then Is_Canonical_Key (Make_Key_From_String'Result);

   function Make_Value (Raw : Byte_Array) return Value_Type
     with Pre  => Raw'Length <= Max_Val_Len,
          Post => Make_Value'Result.Len = Raw'Length
                  and then Is_Canonical_Value (Make_Value'Result);

   function Make_Value_From_String (S : String) return Value_Type
     with Pre  => S'Length <= Max_Val_Len,
          Post => Make_Value_From_String'Result.Len = S'Length
                  and then Is_Canonical_Value (Make_Value_From_String'Result);

   --  Explicit Secure Zeroization Procedures (Section 13 & 19)
   procedure Secure_Zero_Key (K : out Key_Type)
     with Post => Is_Zero_Key_Bytes (K.Bytes)
                  and then K.Len = 1
                  and then Is_Canonical_Key (K);

   procedure Secure_Zero_Value (V : out Value_Type)
     with Post => Is_Zero_Val_Bytes (V.Bytes)
                  and then V.Len = 0
                  and then Is_Canonical_Value (V);

end NakedKV_Types;
