------------------------------------------------------------------------------
--  NakedKV_Crypto — Verified Cryptographic Transport, Signing & Auth       --
--  Implements Sections 14, 16, 17, and Milestone M10 (SPARK_Mode => On)    --
--  Powered by Vetted SPARKNaCl 4.0.1:                                      --
--    * Salted SHA-256 Credential Digests + Constant-Time Verification      --
--    * Ed25519 Signed Cloud Management Commands + Monotonic Anti-Replay    --
--    * X25519 ECDH + Ed25519 Server Auth + HKDF-SHA256 + RFC 8439          --
--      ChaCha20-Poly1305 AEAD Encrypted Data-Plane Record Layer            --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;    use Interfaces;
with NakedKV_Types; use NakedKV_Types;

package NakedKV_Crypto is
   pragma Pure;

   subtype Bytes_16_Array is Byte_Array (1 .. 16);
   subtype Bytes_32_Array is Byte_Array (1 .. 32);
   subtype Bytes_64_Array is Byte_Array (1 .. 64);
   subtype Bytes_96_Array is Byte_Array (1 .. 96);

   Zero_Key_32 : constant Bytes_32_Array := (others => 0);
   Zero_Sig_64 : constant Bytes_64_Array := (others => 0);

   --  Max sizes for signed management frames & encrypted AEAD wire frames
   Ed25519_Sig_Len       : constant := 64;
   Nonce_Header_Len      : constant := 8;
   Signed_Hdr_Overhead   : constant := Ed25519_Sig_Len + Nonce_Header_Len; --  72 bytes
   Max_Mgmt_Payload_Len  : constant := 512;
   Max_Signed_Frame_Len  : constant := Signed_Hdr_Overhead + Max_Mgmt_Payload_Len;

   AEAD_Tag_Len          : constant := 16;
   AEAD_Len_Hdr_Bytes    : constant := 2;
   Max_AEAD_Plain_Len    : constant := 1024;
   Max_AEAD_Wire_Len     : constant := AEAD_Len_Hdr_Bytes + Max_AEAD_Plain_Len + AEAD_Tag_Len;

   Update_Manifest_Len   : constant := 104; --  64B Ed25519 Sig + 8B Build Seq + 32B ELF SHA-256
   subtype Bytes_104_Array is Byte_Array (1 .. Update_Manifest_Len);

   type AEAD_Channel_Context is record
      Established : Boolean        := False;
      Rx_Key      : Bytes_32_Array := (others => 0);
      Tx_Key      : Bytes_32_Array := (others => 0);
      Rx_Seq      : Unsigned_64    := 0;
      Tx_Seq      : Unsigned_64    := 0;
   end record;

   Empty_AEAD_Channel : constant AEAD_Channel_Context :=
     (Established => False,
      Rx_Key      => (others => 0),
      Tx_Key      => (others => 0),
      Rx_Seq      => 0,
      Tx_Seq      => 0);

   ---------------------------------------------------------------------------
   --  1. Domain-Separated Salted SHA-256 Credential Hashing & Comparison   --
   ---------------------------------------------------------------------------
   procedure Hash_Credential_SHA256
     (System_Salt : Bytes_32_Array;
      Domain      : Opt_Tenant_ID;
      Secret      : Byte_Array;
      Digest_Out  : out Bytes_32_Array)
     with Pre => Secret'Length in 1 .. 256;

   function Constant_Time_Eq_32
     (A, B : Bytes_32_Array) return Boolean;

   procedure Zeroize_Bytes_32 (K : out Bytes_32_Array)
     with Post => (for all I in K'Range => K (I) = 0);

   procedure Sanitize_AEAD_Channel (Chan : out AEAD_Channel_Context)
     with Post => not Chan.Established
                  and then Chan.Rx_Seq = 0
                  and then Chan.Tx_Seq = 0;

   ---------------------------------------------------------------------------
   --  2. Ed25519 Keypair & Signed Cloud Management Protocol (Port :6380)   --
   ---------------------------------------------------------------------------
   procedure Derive_Ed25519_Public_Key
     (Secret_Seed : Bytes_32_Array;
      Public_Key  : out Bytes_32_Array);

   --  Create signed management frame: [64B Ed25519 Sig || 8B BE Nonce || Payload]
   procedure Sign_Management_Request
     (Provider_Seed : Bytes_32_Array;
      Nonce         : Unsigned_64;
      Payload       : Byte_Array;
      Frame_Out     : out Byte_Array;
      Frame_Len     : out Natural)
     with Pre  => Payload'Length in 1 .. Max_Mgmt_Payload_Len
                  and then Frame_Out'Length >= Max_Signed_Frame_Len
                  and then Frame_Out'First = 1,
          Post => Frame_Len = Signed_Hdr_Overhead + Payload'Length;

   --  Verify signed management frame against pinned Provider Ed25519 Public Key
   --  AND enforce strict monotonic anti-replay (Nonce > Last_Nonce).
   procedure Verify_Signed_Management_Request
     (Provider_PK  : Bytes_32_Array;
      Last_Nonce   : in out Unsigned_64;
      Signed_Frame : Byte_Array;
      Verified_OK  : out Boolean;
      Payload_Out  : out Byte_Array;
      Payload_Len  : out Natural)
     with Pre  => Signed_Frame'Length <= Max_Signed_Frame_Len
                  and then Payload_Out'First = 1
                  and then Payload_Out'Length >= Max_Mgmt_Payload_Len,
          Post => (if Verified_OK then
                     Payload_Len in 1 .. Max_Mgmt_Payload_Len
                     and then Last_Nonce > Last_Nonce'Old
                   else
                     Payload_Len = 0
                     and then Last_Nonce = Last_Nonce'Old
                     and then (for all I in Payload_Out'Range => Payload_Out (I) = 0));

   --  Compute SHA-256 over bounded byte buffer (for signed image/update manifests)
   procedure Compute_SHA256
     (Data       : Byte_Array;
      Digest_Out : out Bytes_32_Array)
     with Pre => Data'Length in 1 .. 1_048_576;

   --  Create 104B Ed25519-Signed Software/Appliance Update Manifest (Sections 5, 17, 21):
   --    [64B Ed25519 Sig || 8B BE Build_Version_Seq || 32B ELF_Image_SHA256]
   procedure Sign_Software_Update_Manifest
     (Provider_Seed : Bytes_32_Array;
      Build_Seq     : Unsigned_64;
      Image_SHA256  : Bytes_32_Array;
      Manifest_Out  : out Bytes_104_Array);

   --  Verify 104B Ed25519-Signed Update Manifest & enforce strict anti-rollback
   procedure Verify_Signed_Update_Manifest
     (Provider_PK    : Bytes_32_Array;
      Installed_Seq  : in out Unsigned_64;
      Manifest_In    : Bytes_104_Array;
      Image_Hash_Out : out Bytes_32_Array;
      Verified_OK    : out Boolean)
     with Post => (if Verified_OK then
                     Installed_Seq > Installed_Seq'Old
                   else
                     Installed_Seq = Installed_Seq'Old
                     and then Image_Hash_Out = Zero_Key_32);

   ---------------------------------------------------------------------------
   --  3. Authenticated Encrypted Data-Plane Transport (Port :6381)         --
   --     X25519 ECDH + Ed25519 Server Auth + HKDF-SHA256 +                 --
   --     RFC 8439 ChaCha20-Poly1305 AEAD                                   --
   ---------------------------------------------------------------------------
   procedure Derive_X25519_Public
     (Eph_Secret : Bytes_32_Array;
      Eph_Public : out Bytes_32_Array);

   --  Appliance Server Handshake:
   --    Input : 32-byte Client X25519 Ephemeral Public Key
   --    Output: 96-byte ServerHello ([32B Server_Eph_PK || 64B Ed25519_Sig])
   --            + Established AEAD_Channel_Context
   procedure Server_Accept_Encrypted_Handshake
     (Client_Eph_PK     : Bytes_32_Array;
      Ephemeral_Entropy : Bytes_32_Array;
      Server_Ident_Seed : Bytes_32_Array;
      Server_Hello_Out  : out Bytes_96_Array;
      Channel_Out       : out AEAD_Channel_Context)
     with Post => Channel_Out.Established
                  and then Channel_Out.Rx_Seq = 0
                  and then Channel_Out.Tx_Seq = 0;

   --  Client Handshake Verification:
   --    Verifies 64B Ed25519 signature over (Client_Eph_PK || Server_Eph_PK)
   --    against pinned Server_Ident_PK and derives matching AEAD keys!
   procedure Client_Complete_Encrypted_Handshake
     (Client_Eph_SK    : Bytes_32_Array;
      Client_Eph_PK    : Bytes_32_Array;
      Server_Hello     : Bytes_96_Array;
      Server_Ident_PK  : Bytes_32_Array;
      Verified_OK      : out Boolean;
      Channel_Out      : out AEAD_Channel_Context)
     with Post => (if Verified_OK then
                     Channel_Out.Established
                     and then Channel_Out.Rx_Seq = 0
                     and then Channel_Out.Tx_Seq = 0
                   else
                     not Channel_Out.Established);

   --  Encrypt plaintext RESP2 frame into RFC 8439 ChaCha20-Poly1305 AEAD wire record:
   --    [2B BE Plain_Len || Ciphertext (Plain_Len B) || 16B Poly1305 Tag]
   procedure AEAD_Seal_Record
     (Channel   : in out AEAD_Channel_Context;
      Plain     : Byte_Array;
      Wire_Out  : out Byte_Array;
      Wire_Len  : out Natural;
      Status_OK : out Boolean)
     with Pre  => Channel.Established
                  and then Plain'Length in 1 .. Max_AEAD_Plain_Len
                  and then Wire_Out'First = 1
                  and then Wire_Out'Length >= Max_AEAD_Wire_Len,
          Post => (if Status_OK then
                     Wire_Len = AEAD_Len_Hdr_Bytes + Plain'Length + AEAD_Tag_Len
                     and then Channel.Tx_Seq = Channel'Old.Tx_Seq + 1
                     and then Channel.Established
                   else
                     Wire_Len = 0);

   --  Inspect buffered TCP bytes and decrypt one complete AEAD wire record:
   --    Consumed = 0 if frame incomplete (wait for more TCP segments).
   --    Auth_Failed = True if Poly1305 MAC fails or header length > Max_AEAD_Plain_Len.
   procedure AEAD_Open_Next_Record
     (Channel     : in out AEAD_Channel_Context;
      Wire_In     : Byte_Array;
      Complete    : out Boolean;
      Auth_Failed : out Boolean;
      Consumed    : out Natural;
      Plain_Out   : out Byte_Array;
      Plain_Len   : out Natural)
     with Pre  => Channel.Established
                  and then Wire_In'Length <= 16_384
                  and then (if Wire_In'Length > 0 then
                              Wire_In'Last < Positive'Last - 16_384)
                  and then Plain_Out'First = 1
                  and then Plain_Out'Length >= Max_AEAD_Plain_Len,
          Post => (if Complete and then not Auth_Failed then
                     Consumed in 19 .. Wire_In'Length
                     and then Plain_Len in 1 .. Max_AEAD_Plain_Len
                     and then Channel.Rx_Seq = Channel'Old.Rx_Seq + 1
                   elsif not Complete and then not Auth_Failed then
                     Consumed = 0 and then Plain_Len = 0
                   else
                     Plain_Len = 0
                     and then (for all I in Plain_Out'Range => Plain_Out (I) = 0));

end NakedKV_Crypto;
