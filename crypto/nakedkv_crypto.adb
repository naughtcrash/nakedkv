pragma SPARK_Mode (On);

with SPARKNaCl;                use SPARKNaCl;
with SPARKNaCl.Core;
with SPARKNaCl.Hashing.SHA256;
with SPARKNaCl.HKDF;
with SPARKNaCl.Scalar;
with SPARKNaCl.Secretbox;
with SPARKNaCl.Sign;

package body NakedKV_Crypto is

   function To_NaCl_32 (A : Bytes_32_Array) return Bytes_32 is
      Res : Bytes_32 := (others => 0);
   begin
      for I in 0 .. 31 loop
         Res (N32 (I)) := A (I + 1);
      end loop;
      return Res;
   end To_NaCl_32;

   function From_NaCl_32 (A : Bytes_32) return Bytes_32_Array is
      Res : Bytes_32_Array := (others => 0);
   begin
      for I in 0 .. 31 loop
         Res (I + 1) := A (N32 (I));
      end loop;
      return Res;
   end From_NaCl_32;

   procedure Encode_BE64 (Val : Unsigned_64; Out_8 : out Byte_Array)
     with Pre => Out_8'Length = 8
   is
   begin
      Out_8 := (others => 0);
      for B in 0 .. 7 loop
         Out_8 (Out_8'First + B) :=
           NakedKV_Types.Byte (Shift_Right (Val, (7 - B) * 8) and 16#FF#);
      end loop;
   end Encode_BE64;

   function Decode_BE64 (In_8 : Byte_Array) return Unsigned_64
     with Pre => In_8'Length = 8
   is
      Res : Unsigned_64 := 0;
   begin
      for B in 0 .. 7 loop
         Res := Shift_Left (Res, 8) or Unsigned_64 (In_8 (In_8'First + B));
      end loop;
      return Res;
   end Decode_BE64;

   procedure Build_IETF_Nonce
     (Seq : Unsigned_64;
      N   : out SPARKNaCl.Core.ChaCha20_IETF_Nonce)
   is
   begin
      N := (others => 0);
      for B in 0 .. 7 loop
         N (N32 (4 + B)) :=
           SPARKNaCl.Byte (Shift_Right (Seq, (7 - B) * 8) and 16#FF#);
      end loop;
   end Build_IETF_Nonce;

   ---------------------------------------------------------------------------
   --  1. Salted SHA-256 Credential Hashing & Constant-Time Compare         --
   ---------------------------------------------------------------------------
   procedure Hash_Credential_SHA256
     (System_Salt : Bytes_32_Array;
      Domain      : Opt_Tenant_ID;
      Secret      : Byte_Array;
      Digest_Out  : out Bytes_32_Array)
   is
      Msg_Len : constant N32 := N32 (33 + Secret'Length);
      Msg     : Byte_Seq (0 .. Msg_Len - 1) := (others => 0);
      Dig     : Bytes_32;
   begin
      for I in 0 .. 31 loop
         Msg (N32 (I)) := System_Salt (I + 1);
      end loop;
      Msg (32) := SPARKNaCl.Byte (Domain);
      for I in 0 .. Secret'Length - 1 loop
         Msg (N32 (33 + I)) := Secret (Secret'First + I);
      end loop;

      SPARKNaCl.Hashing.SHA256.Hash (Dig, Msg);
      Sanitize (Msg);
      Digest_Out := From_NaCl_32 (Dig);
   end Hash_Credential_SHA256;

   function Constant_Time_Eq_32
     (A, B : Bytes_32_Array) return Boolean
   is
      NA : constant Bytes_32 := To_NaCl_32 (A);
      NB : constant Bytes_32 := To_NaCl_32 (B);
   begin
      return SPARKNaCl.Equal (NA, NB);
   end Constant_Time_Eq_32;

   procedure Zeroize_Bytes_32 (K : out Bytes_32_Array) is
   begin
      K := (others => 0);
   end Zeroize_Bytes_32;

   procedure Sanitize_AEAD_Channel (Chan : out AEAD_Channel_Context) is
   begin
      Chan := Empty_AEAD_Channel;
   end Sanitize_AEAD_Channel;

   ---------------------------------------------------------------------------
   --  2. Ed25519 Keypair & Signed Cloud Management Protocol                --
   ---------------------------------------------------------------------------
   procedure Derive_Ed25519_Public_Key
     (Secret_Seed : Bytes_32_Array;
      Public_Key  : out Bytes_32_Array)
   is
      PK : SPARKNaCl.Sign.Signing_PK;
      SK : SPARKNaCl.Sign.Signing_SK;
   begin
      SPARKNaCl.Sign.Keypair (To_NaCl_32 (Secret_Seed), PK, SK);
      Public_Key := From_NaCl_32 (SPARKNaCl.Sign.Serialize (PK));
      SPARKNaCl.Sign.Sanitize (SK);
   end Derive_Ed25519_Public_Key;

   procedure Sign_Management_Request
     (Provider_Seed : Bytes_32_Array;
      Nonce         : Unsigned_64;
      Payload       : Byte_Array;
      Frame_Out     : out Byte_Array;
      Frame_Len     : out Natural)
   is
      PK       : SPARKNaCl.Sign.Signing_PK;
      SK       : SPARKNaCl.Sign.Signing_SK;
      M_Len    : constant N32 := N32 (Nonce_Header_Len + Payload'Length);
      SM_Len   : constant N32 := N32 (Ed25519_Sig_Len) + M_Len;
      M_Buf    : Byte_Seq (0 .. M_Len - 1)  := (others => 0);
      SM_Buf   : Byte_Seq (0 .. SM_Len - 1) := (others => 0);
      Nonce_B8 : Byte_Array (1 .. 8) := (others => 0);
   begin
      Frame_Out := (others => 0);
      Encode_BE64 (Nonce, Nonce_B8);

      for I in 0 .. 7 loop
         M_Buf (N32 (I)) := Nonce_B8 (I + 1);
      end loop;
      for I in 0 .. Payload'Length - 1 loop
         M_Buf (N32 (8 + I)) := Payload (Payload'First + I);
      end loop;

      SPARKNaCl.Sign.Keypair (To_NaCl_32 (Provider_Seed), PK, SK);
      SPARKNaCl.Sign.Sign (SM_Buf, M_Buf, SK);
      SPARKNaCl.Sign.Sanitize (SK);

      for I in 0 .. Integer (SM_Len) - 1 loop
         Frame_Out (1 + I) := SM_Buf (N32 (I));
      end loop;
      Frame_Len := Natural (SM_Len);
   end Sign_Management_Request;

   procedure Verify_Signed_Management_Request
     (Provider_PK  : Bytes_32_Array;
      Last_Nonce   : in out Unsigned_64;
      Signed_Frame : Byte_Array;
      Verified_OK  : out Boolean;
      Payload_Out  : out Byte_Array;
      Payload_Len  : out Natural)
   is
   begin
      Payload_Out := (others => 0);
      Payload_Len := 0;
      Verified_OK := False;

      if Signed_Frame'Length <= Signed_Hdr_Overhead then
         return;
      end if;

      declare
         F_Len    : constant N32 := N32 (Signed_Frame'Length);
         SM_Buf   : Byte_Seq (0 .. F_Len - 1) := (others => 0);
         M_Buf    : Byte_Seq (0 .. F_Len - 1) := (others => 0);
         PK       : SPARKNaCl.Sign.Signing_PK;
         Sig_OK   : Boolean;
         M_Actual : I32;
         Nonce_B8 : Byte_Array (1 .. 8) := (others => 0);
         Rx_Nonce : Unsigned_64;
         Body_Len : Natural;
      begin
         for I in 0 .. Signed_Frame'Length - 1 loop
            SM_Buf (N32 (I)) := Signed_Frame (Signed_Frame'First + I);
         end loop;

         SPARKNaCl.Sign.PK_From_Bytes (To_NaCl_32 (Provider_PK), PK);
         SPARKNaCl.Sign.Open (M_Buf, Sig_OK, M_Actual, SM_Buf, PK);

         if not Sig_OK
           or else M_Actual /= I32 (Signed_Frame'Length - Ed25519_Sig_Len)
         then
            Sanitize (M_Buf);
            return;
         end if;

         for I in 0 .. 7 loop
            Nonce_B8 (I + 1) := M_Buf (N32 (I));
         end loop;
         Rx_Nonce := Decode_BE64 (Nonce_B8);

         --  Monotonic anti-replay enforcement
         if Rx_Nonce <= Last_Nonce then
            Sanitize (M_Buf);
            return;
         end if;

         Body_Len := Signed_Frame'Length - Signed_Hdr_Overhead;
         for I in 0 .. Body_Len - 1 loop
            Payload_Out (1 + I) := M_Buf (N32 (8 + I));
         end loop;

         Sanitize (M_Buf);
         Last_Nonce  := Rx_Nonce;
         Payload_Len := Body_Len;
         Verified_OK := True;
      end;
   end Verify_Signed_Management_Request;

   procedure Compute_SHA256
     (Data       : Byte_Array;
      Digest_Out : out Bytes_32_Array)
   is
      M_Len : constant N32 := N32 (Data'Length);
      Msg   : Byte_Seq (0 .. M_Len - 1) := (others => 0);
      Dig   : Bytes_32;
   begin
      for I in 0 .. Data'Length - 1 loop
         Msg (N32 (I)) := Data (Data'First + I);
      end loop;
      SPARKNaCl.Hashing.SHA256.Hash (Dig, Msg);
      Digest_Out := From_NaCl_32 (Dig);
   end Compute_SHA256;

   procedure Sign_Software_Update_Manifest
     (Provider_Seed : Bytes_32_Array;
      Build_Seq     : Unsigned_64;
      Image_SHA256  : Bytes_32_Array;
      Manifest_Out  : out Bytes_104_Array)
   is
      PK     : SPARKNaCl.Sign.Signing_PK;
      SK     : SPARKNaCl.Sign.Signing_SK;
      Seq_B8 : Byte_Array (1 .. 8) := (others => 0);
      M_Buf  : Byte_Seq (0 .. 39)  := (others => 0);
      SM_Buf : Byte_Seq (0 .. 103) := (others => 0);
   begin
      Manifest_Out := (others => 0);
      Encode_BE64 (Build_Seq, Seq_B8);
      for I in 0 .. 7 loop
         M_Buf (N32 (I)) := Seq_B8 (I + 1);
      end loop;
      for I in 0 .. 31 loop
         M_Buf (N32 (8 + I)) := Image_SHA256 (I + 1);
      end loop;

      SPARKNaCl.Sign.Keypair (To_NaCl_32 (Provider_Seed), PK, SK);
      SPARKNaCl.Sign.Sign (SM_Buf, M_Buf, SK);
      SPARKNaCl.Sign.Sanitize (SK);

      for I in 0 .. 103 loop
         Manifest_Out (1 + I) := SM_Buf (N32 (I));
      end loop;
   end Sign_Software_Update_Manifest;

   procedure Verify_Signed_Update_Manifest
     (Provider_PK    : Bytes_32_Array;
      Installed_Seq  : in out Unsigned_64;
      Manifest_In    : Bytes_104_Array;
      Image_Hash_Out : out Bytes_32_Array;
      Verified_OK    : out Boolean)
   is
      SM_Buf   : Byte_Seq (0 .. 103) := (others => 0);
      M_Buf    : Byte_Seq (0 .. 103) := (others => 0);
      PK       : SPARKNaCl.Sign.Signing_PK;
      Sig_OK   : Boolean;
      M_Actual : I32;
      Seq_B8   : Byte_Array (1 .. 8) := (others => 0);
      Rx_Seq   : Unsigned_64;
   begin
      Image_Hash_Out := Zero_Key_32;
      Verified_OK    := False;

      for I in 0 .. 103 loop
         SM_Buf (N32 (I)) := Manifest_In (1 + I);
      end loop;

      SPARKNaCl.Sign.PK_From_Bytes (To_NaCl_32 (Provider_PK), PK);
      SPARKNaCl.Sign.Open (M_Buf, Sig_OK, M_Actual, SM_Buf, PK);

      if not Sig_OK or else M_Actual /= 40 then
         Sanitize (M_Buf);
         return;
      end if;

      for I in 0 .. 7 loop
         Seq_B8 (I + 1) := M_Buf (N32 (I));
      end loop;
      Rx_Seq := Decode_BE64 (Seq_B8);

      --  Strict anti-rollback enforcement (Build_Seq > Installed_Seq)
      if Rx_Seq <= Installed_Seq then
         Sanitize (M_Buf);
         return;
      end if;

      for I in 0 .. 31 loop
         Image_Hash_Out (1 + I) := M_Buf (N32 (8 + I));
      end loop;

      Sanitize (M_Buf);
      Installed_Seq := Rx_Seq;
      Verified_OK   := True;
   end Verify_Signed_Update_Manifest;

   ---------------------------------------------------------------------------
   --  3. Authenticated Encrypted Data-Plane Transport (:6381)              --
   ---------------------------------------------------------------------------
   procedure Derive_X25519_Public
     (Eph_Secret : Bytes_32_Array;
      Eph_Public : out Bytes_32_Array)
   is
   begin
      Eph_Public := From_NaCl_32 (SPARKNaCl.Scalar.Mult_Base (To_NaCl_32 (Eph_Secret)));
   end Derive_X25519_Public;

   procedure Derive_Directional_Keys
     (Client_PK : Bytes_32;
      Server_PK : Bytes_32;
      Shared_Z  : Bytes_32;
      C2S_Key   : out Bytes_32_Array;
      S2C_Key   : out Bytes_32_Array)
   is
      Transcript : Byte_Seq (0 .. 63) := (others => 0);
      Salt       : Bytes_32;
      Info_Ctx   : constant Byte_Seq (0 .. 14) :=
        (Character'Pos ('N'), Character'Pos ('a'), Character'Pos ('k'),
         Character'Pos ('e'), Character'Pos ('d'), Character'Pos ('K'),
         Character'Pos ('V'), Character'Pos ('-'), Character'Pos ('A'),
         Character'Pos ('E'), Character'Pos ('A'), Character'Pos ('D'),
         Character'Pos ('-'), Character'Pos ('v'), Character'Pos ('1'));
      OKM        : SPARKNaCl.HKDF.OKM_Seq (0 .. 63) := (others => 0);
   begin
      for I in 0 .. 31 loop
         Transcript (N32 (I))      := Client_PK (N32 (I));
         Transcript (N32 (32 + I)) := Server_PK (N32 (I));
      end loop;
      SPARKNaCl.Hashing.SHA256.Hash (Salt, Transcript);

      SPARKNaCl.HKDF.KDF
        (OKM  => OKM,
         IKM  => Shared_Z,
         Salt => Salt,
         Info => Info_Ctx);

      C2S_Key := (others => 0);
      S2C_Key := (others => 0);
      for I in 0 .. 31 loop
         C2S_Key (I + 1) := OKM (N32 (I));
         S2C_Key (I + 1) := OKM (N32 (32 + I));
      end loop;
      OKM := (others => 0);
   end Derive_Directional_Keys;

   procedure Server_Accept_Encrypted_Handshake
     (Client_Eph_PK     : Bytes_32_Array;
      Ephemeral_Entropy : Bytes_32_Array;
      Server_Ident_Seed : Bytes_32_Array;
      Server_Hello_Out  : out Bytes_96_Array;
      Channel_Out       : out AEAD_Channel_Context)
   is
      Cli_PK     : constant Bytes_32 := To_NaCl_32 (Client_Eph_PK);
      Srv_SK     : Bytes_32;
      Srv_PK     : Bytes_32;
      Shared_Z   : Bytes_32;
      C2S_K      : Bytes_32_Array;
      S2C_K      : Bytes_32_Array;
      Transcript : Byte_Seq (0 .. 63)  := (others => 0);
      Signed_Tr  : Byte_Seq (0 .. 127) := (others => 0);
      Id_PK      : SPARKNaCl.Sign.Signing_PK;
      Id_SK      : SPARKNaCl.Sign.Signing_SK;
   begin
      SPARKNaCl.Hashing.SHA256.Hash (Srv_SK, To_NaCl_32 (Ephemeral_Entropy));
      Srv_PK   := SPARKNaCl.Scalar.Mult_Base (Srv_SK);
      Shared_Z := SPARKNaCl.Scalar.Mult (Srv_SK, Cli_PK);

      Derive_Directional_Keys (Cli_PK, Srv_PK, Shared_Z, C2S_K, S2C_K);
      Sanitize (Srv_SK);
      Sanitize (Shared_Z);

      for I in 0 .. 31 loop
         Transcript (N32 (I))      := Cli_PK (N32 (I));
         Transcript (N32 (32 + I)) := Srv_PK (N32 (I));
      end loop;

      SPARKNaCl.Sign.Keypair (To_NaCl_32 (Server_Ident_Seed), Id_PK, Id_SK);
      SPARKNaCl.Sign.Sign (Signed_Tr, Transcript, Id_SK);
      SPARKNaCl.Sign.Sanitize (Id_SK);

      Server_Hello_Out := (others => 0);
      for I in 0 .. 31 loop
         Server_Hello_Out (1 + I) := Srv_PK (N32 (I));
      end loop;
      for I in 0 .. 63 loop
         Server_Hello_Out (33 + I) := Signed_Tr (N32 (I));
      end loop;

      Channel_Out :=
        (Established => True,
         Rx_Key      => C2S_K,
         Tx_Key      => S2C_K,
         Rx_Seq      => 0,
         Tx_Seq      => 0);
   end Server_Accept_Encrypted_Handshake;

   procedure Client_Complete_Encrypted_Handshake
     (Client_Eph_SK    : Bytes_32_Array;
      Client_Eph_PK    : Bytes_32_Array;
      Server_Hello     : Bytes_96_Array;
      Server_Ident_PK  : Bytes_32_Array;
      Verified_OK      : out Boolean;
      Channel_Out      : out AEAD_Channel_Context)
   is
      Cli_SK    : constant Bytes_32 := To_NaCl_32 (Client_Eph_SK);
      Cli_PK    : constant Bytes_32 := To_NaCl_32 (Client_Eph_PK);
      Srv_PK    : Bytes_32 := (others => 0);
      SM_Buf    : Byte_Seq (0 .. 127) := (others => 0);
      M_Out     : Byte_Seq (0 .. 127) := (others => 0);
      Id_PK     : SPARKNaCl.Sign.Signing_PK;
      Sig_OK    : Boolean;
      M_Len     : I32;
      Shared_Z  : Bytes_32;
      C2S_K     : Bytes_32_Array;
      S2C_K     : Bytes_32_Array;
   begin
      Channel_Out := Empty_AEAD_Channel;
      Verified_OK := False;

      for I in 0 .. 31 loop
         Srv_PK (N32 (I)) := Server_Hello (1 + I);
      end loop;

      --  Reconstruct Signed_Transcript = [64B Signature || 32B Cli_PK || 32B Srv_PK]
      for I in 0 .. 63 loop
         SM_Buf (N32 (I)) := Server_Hello (33 + I);
      end loop;
      for I in 0 .. 31 loop
         SM_Buf (N32 (64 + I)) := Cli_PK (N32 (I));
         SM_Buf (N32 (96 + I)) := Srv_PK (N32 (I));
      end loop;

      SPARKNaCl.Sign.PK_From_Bytes (To_NaCl_32 (Server_Ident_PK), Id_PK);
      SPARKNaCl.Sign.Open (M_Out, Sig_OK, M_Len, SM_Buf, Id_PK);
      Sanitize (M_Out);

      if not Sig_OK or else M_Len /= 64 then
         return;
      end if;

      Shared_Z := SPARKNaCl.Scalar.Mult (Cli_SK, Srv_PK);
      Derive_Directional_Keys (Cli_PK, Srv_PK, Shared_Z, C2S_K, S2C_K);
      Sanitize (Shared_Z);

      Channel_Out :=
        (Established => True,
         Rx_Key      => S2C_K,
         Tx_Key      => C2S_K,
         Rx_Seq      => 0,
         Tx_Seq      => 0);
      Verified_OK := True;
   end Client_Complete_Encrypted_Handshake;

   procedure AEAD_Seal_Record
     (Channel   : in out AEAD_Channel_Context;
      Plain     : Byte_Array;
      Wire_Out  : out Byte_Array;
      Wire_Len  : out Natural;
      Status_OK : out Boolean)
   is
      P_Len   : constant Natural := Plain'Length;
      M_Seq   : Byte_Seq (0 .. N32 (P_Len - 1)) := (others => 0);
      C_Seq   : Byte_Seq (0 .. N32 (P_Len - 1)) := (others => 0);
      AAD     : Byte_Seq (0 .. 1) := (others => 0);
      Nonce   : SPARKNaCl.Core.ChaCha20_IETF_Nonce;
      Key_Obj : SPARKNaCl.Core.ChaCha20_Key;
      Tag     : Bytes_16;
   begin
      Wire_Out  := (others => 0);
      Wire_Len  := 0;
      Status_OK := False;

      if Channel.Tx_Seq = Unsigned_64'Last then
         return;
      end if;

      AAD (0) := SPARKNaCl.Byte ((P_Len / 256) mod 256);
      AAD (1) := SPARKNaCl.Byte (P_Len mod 256);

      for I in 0 .. P_Len - 1 loop
         M_Seq (N32 (I)) := Plain (Plain'First + I);
      end loop;

      Build_IETF_Nonce (Channel.Tx_Seq, Nonce);
      SPARKNaCl.Core.Construct (Key_Obj, To_NaCl_32 (Channel.Tx_Key));
      SPARKNaCl.Secretbox.Create
        (C   => C_Seq,
         Tag => Tag,
         M   => M_Seq,
         N   => Nonce,
         K   => Key_Obj,
         AAD => AAD);
      SPARKNaCl.Core.Sanitize (Key_Obj);
      Sanitize (M_Seq);

      Wire_Out (1) := AAD (0);
      Wire_Out (2) := AAD (1);
      for I in 0 .. P_Len - 1 loop
         Wire_Out (3 + I) := C_Seq (N32 (I));
      end loop;
      for I in 0 .. 15 loop
         Wire_Out (3 + P_Len + I) := Tag (N32 (I));
      end loop;

      Channel.Tx_Seq := Channel.Tx_Seq + 1;
      Wire_Len       := 2 + P_Len + 16;
      Status_OK      := True;
   end AEAD_Seal_Record;

   procedure AEAD_Open_Next_Record
     (Channel     : in out AEAD_Channel_Context;
      Wire_In     : Byte_Array;
      Complete    : out Boolean;
      Auth_Failed : out Boolean;
      Consumed    : out Natural;
      Plain_Out   : out Byte_Array;
      Plain_Len   : out Natural)
   is
   begin
      Plain_Out   := (others => 0);
      Plain_Len   := 0;
      Consumed    := 0;
      Complete    := False;
      Auth_Failed := False;

      if Wire_In'Length < 2 then
         return;
      end if;

      declare
         Hdr_B0  : constant Natural := Natural (Wire_In (Wire_In'First));
         Hdr_B1  : constant Natural := Natural (Wire_In (Wire_In'First + 1));
         C_Len   : constant Natural := Hdr_B0 * 256 + Hdr_B1;
         Tot_Len : Natural;
      begin
         if C_Len not in 1 .. Max_AEAD_Plain_Len
           or else Channel.Rx_Seq = Unsigned_64'Last
         then
            Auth_Failed := True;
            return;
         end if;

         Tot_Len := 2 + C_Len + 16;
         if Wire_In'Length < Tot_Len then
            --  Fragmented TCP stream: wait for remaining ciphertext/tag bytes
            return;
         end if;

         declare
            C_Seq   : Byte_Seq (0 .. N32 (C_Len - 1)) := (others => 0);
            M_Seq   : Byte_Seq (0 .. N32 (C_Len - 1)) := (others => 0);
            AAD     : constant Byte_Seq (0 .. 1) :=
              (0 => Wire_In (Wire_In'First),
               1 => Wire_In (Wire_In'First + 1));
            Tag     : Bytes_16 := (others => 0);
            Nonce   : SPARKNaCl.Core.ChaCha20_IETF_Nonce;
            Key_Obj : SPARKNaCl.Core.ChaCha20_Key;
            Tag_OK  : Boolean;
         begin
            for I in 0 .. C_Len - 1 loop
               C_Seq (N32 (I)) := Wire_In (Wire_In'First + 2 + I);
            end loop;
            for I in 0 .. 15 loop
               Tag (N32 (I)) := Wire_In (Wire_In'First + 2 + C_Len + I);
            end loop;

            Build_IETF_Nonce (Channel.Rx_Seq, Nonce);
            SPARKNaCl.Core.Construct (Key_Obj, To_NaCl_32 (Channel.Rx_Key));
            SPARKNaCl.Secretbox.Open
              (M      => M_Seq,
               Status => Tag_OK,
               Tag    => Tag,
               C      => C_Seq,
               N      => Nonce,
               K      => Key_Obj,
               AAD    => AAD);
            SPARKNaCl.Core.Sanitize (Key_Obj);

            if not Tag_OK then
               Sanitize (M_Seq);
               Auth_Failed := True;
               return;
            end if;

            for I in 0 .. C_Len - 1 loop
               Plain_Out (1 + I) := M_Seq (N32 (I));
            end loop;
            Sanitize (M_Seq);

            Channel.Rx_Seq := Channel.Rx_Seq + 1;
            Consumed       := Tot_Len;
            Plain_Len      := C_Len;
            Complete       := True;
         end;
      end;
   end AEAD_Open_Next_Record;

end NakedKV_Crypto;
