pragma SPARK_Mode (On);

package body NakedKV_Auth is

   function Compute_Secret_Digest
     (Seed   : Sip_Key;
      Domain : Opt_Tenant_ID;
      Secret : Byte_Array) return Unsigned_64
   is
      Dom_Seed : constant Sip_Key :=
        (K0 => Seed.K0 xor (Unsigned_64 (Domain) * 16#517C_C1B7_2722_0A95#),
         K1 => Seed.K1 xor (Unsigned_64 (Domain) * 16#94D0_49BB_1331_11EB#));
   begin
      return SipHash_Bytes (Dom_Seed, Secret);
   end Compute_Secret_Digest;

   procedure Install_Provider_Credential
     (Mgr    : in out Auth_Manager;
      Secret : Byte_Array)
   is
   begin
      Mgr.Provider_Secret_Hash := Compute_Secret_Digest (Mgr.Auth_Seed, No_Tenant, Secret);
      Mgr.Provider_Installed   := True;
   end Install_Provider_Credential;

   procedure Install_Or_Rotate_Tenant_Credentials
     (Mgr        : in out Auth_Manager;
      T          : Tenant_ID;
      RO_Secret  : Byte_Array;
      RW_Secret  : Byte_Array;
      Adm_Secret : Byte_Array;
      Success    : out Boolean)
   is
   begin
      if Mgr.Tenants (T).Cred_Gen = Cred_Gen_Type'Last then
         Success := False;
         return;
      end if;

      Mgr.Tenants (T).Cred_Gen        := Mgr.Tenants (T).Cred_Gen + 1;
      Mgr.Tenants (T).RO_Secret_Hash  := Compute_Secret_Digest (Mgr.Auth_Seed, T, RO_Secret);
      Mgr.Tenants (T).RW_Secret_Hash  := Compute_Secret_Digest (Mgr.Auth_Seed, T, RW_Secret);
      Mgr.Tenants (T).Adm_Secret_Hash := Compute_Secret_Digest (Mgr.Auth_Seed, T, Adm_Secret);
      Mgr.Tenants (T).Failed_Attempts := 0;
      Mgr.Tenants (T).Installed       := True;
      Success := True;
   end Install_Or_Rotate_Tenant_Credentials;

   procedure Revoke_Tenant_Credentials
     (Mgr : in out Auth_Manager;
      T   : Tenant_ID)
   is
   begin
      Mgr.Tenants (T).Installed       := False;
      Mgr.Tenants (T).RO_Secret_Hash  := 0;
      Mgr.Tenants (T).RW_Secret_Hash  := 0;
      Mgr.Tenants (T).Adm_Secret_Hash := 0;
      if Mgr.Tenants (T).Cred_Gen < Cred_Gen_Type'Last then
         Mgr.Tenants (T).Cred_Gen := Mgr.Tenants (T).Cred_Gen + 1;
      end if;
   end Revoke_Tenant_Credentials;

   procedure Authenticate_Tenant_Session
     (Mgr     : in out Auth_Manager;
      Reg     : Tenant_Registry;
      T       : Tenant_ID;
      Secret  : Byte_Array;
      Session : out Session_Context;
      Status  : out Op_Status)
   is
      Digest   : Unsigned_64;
      Match_RO : Boolean;
      Match_RW : Boolean;
      Match_Ad : Boolean;
   begin
      Session := Unauthenticated_Session;

      if Reg.Tenants (T).State /= State_Active then
         Status := Status_Tenant_Inactive;
         return;
      end if;

      if not Mgr.Tenants (T).Installed then
         Status := Status_Unauthenticated;
         return;
      end if;

      if Mgr.Tenants (T).Failed_Attempts >= Max_Auth_Failures then
         Status := Status_Rate_Limited;
         return;
      end if;

      Digest   := Compute_Secret_Digest (Mgr.Auth_Seed, T, Secret);
      Match_RO := Constant_Time_Eq_U64 (Digest, Mgr.Tenants (T).RO_Secret_Hash);
      Match_RW := Constant_Time_Eq_U64 (Digest, Mgr.Tenants (T).RW_Secret_Hash);
      Match_Ad := Constant_Time_Eq_U64 (Digest, Mgr.Tenants (T).Adm_Secret_Hash);

      if Match_Ad then
         Mgr.Tenants (T).Failed_Attempts := 0;
         Session :=
           (Authenticated => True,
            Tenant        => T,
            Epoch         => Reg.Tenants (T).Epoch,
            Cred_Gen      => Mgr.Tenants (T).Cred_Gen,
            Role          => Role_Tenant_Admin);
         Status := Status_OK;
      elsif Match_RW then
         Mgr.Tenants (T).Failed_Attempts := 0;
         Session :=
           (Authenticated => True,
            Tenant        => T,
            Epoch         => Reg.Tenants (T).Epoch,
            Cred_Gen      => Mgr.Tenants (T).Cred_Gen,
            Role          => Role_Read_Write);
         Status := Status_OK;
      elsif Match_RO then
         Mgr.Tenants (T).Failed_Attempts := 0;
         Session :=
           (Authenticated => True,
            Tenant        => T,
            Epoch         => Reg.Tenants (T).Epoch,
            Cred_Gen      => Mgr.Tenants (T).Cred_Gen,
            Role          => Role_Read_Only);
         Status := Status_OK;
      else
         if Mgr.Tenants (T).Failed_Attempts < Natural'Last then
            Mgr.Tenants (T).Failed_Attempts := Mgr.Tenants (T).Failed_Attempts + 1;
         end if;
         Status := Status_Unauthenticated;
      end if;
   end Authenticate_Tenant_Session;

   procedure Authenticate_Provider_Session
     (Mgr     : Auth_Manager;
      Secret  : Byte_Array;
      Session : out Session_Context;
      Status  : out Op_Status)
   is
      Digest : Unsigned_64;
   begin
      Session := Unauthenticated_Session;
      if not Mgr.Provider_Installed then
         Status := Status_Unauthenticated;
         return;
      end if;

      Digest := Compute_Secret_Digest (Mgr.Auth_Seed, No_Tenant, Secret);
      if Constant_Time_Eq_U64 (Digest, Mgr.Provider_Secret_Hash) then
         Session :=
           (Authenticated => True,
            Tenant        => No_Tenant,
            Epoch         => 0,
            Cred_Gen      => 0,
            Role          => Role_Provider_Admin);
         Status := Status_OK;
      else
         Status := Status_Unauthenticated;
      end if;
   end Authenticate_Provider_Session;

   function Authorize_Customer_Request
     (Mgr         : Auth_Manager;
      Reg         : Tenant_Registry;
      Session     : Session_Context;
      Needs_Write : Boolean;
      Needs_Admin : Boolean := False) return Op_Status
   is
   begin
      if not Session.Authenticated or else Session.Tenant not in Tenant_ID then
         return Status_Unauthenticated;
      end if;

      if Session.Role not in Customer_Data_Role then
         return Status_Forbidden_Role;
      end if;

      declare
         T : constant Tenant_ID := Session.Tenant;
      begin
         if Reg.Tenants (T).Epoch /= Session.Epoch then
            return Status_Stale_Epoch;
         end if;

         if Reg.Tenants (T).State /= State_Active then
            return Status_Tenant_Inactive;
         end if;

         if not Mgr.Tenants (T).Installed
           or else Mgr.Tenants (T).Cred_Gen /= Session.Cred_Gen
         then
            return Status_Unauthenticated;
         end if;

         if Needs_Admin and then Session.Role /= Role_Tenant_Admin then
            return Status_Forbidden_Role;
         end if;

         if Needs_Write
           and then Session.Role not in Role_Read_Write | Role_Tenant_Admin
         then
            return Status_Forbidden_Role;
         end if;

         return Status_OK;
      end;
   end Authorize_Customer_Request;

end NakedKV_Auth;
