pragma SPARK_Mode (On);

package body NakedKV_Auth is

   procedure Install_Provider_Credential
     (Mgr    : in out Auth_Manager;
      Secret : Byte_Array)
   is
   begin
      Hash_Credential_SHA256
        (Mgr.Auth_Salt, No_Tenant, Secret, Mgr.Provider_Secret_Hash);
      Mgr.Provider_Installed := True;
   end Install_Provider_Credential;

   procedure Install_Provider_Ed25519_Public_Key
     (Mgr        : in out Auth_Manager;
      Public_Key : Bytes_32_Array)
   is
   begin
      Mgr.Provider_Ed25519_PK := Public_Key;
   end Install_Provider_Ed25519_Public_Key;

   procedure Configure_Tenant_Session_TTL
     (Mgr    : in out Auth_Manager;
      T      : Tenant_ID;
      TTL_Ms : Tick_Type)
   is
   begin
      Mgr.Tenants (T).Session_TTL_Ms := TTL_Ms;
   end Configure_Tenant_Session_TTL;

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

      Mgr.Tenants (T).Cred_Gen := Mgr.Tenants (T).Cred_Gen + 1;
      Hash_Credential_SHA256
        (Mgr.Auth_Salt, T, RO_Secret, Mgr.Tenants (T).RO_Secret_Hash);
      Hash_Credential_SHA256
        (Mgr.Auth_Salt, T, RW_Secret, Mgr.Tenants (T).RW_Secret_Hash);
      Hash_Credential_SHA256
        (Mgr.Auth_Salt, T, Adm_Secret, Mgr.Tenants (T).Adm_Secret_Hash);
      Mgr.Tenants (T).Failed_Attempts := 0;
      Mgr.Tenants (T).Installed       := True;
      Success := True;
   end Install_Or_Rotate_Tenant_Credentials;

   procedure Revoke_Tenant_Credentials
     (Mgr : in out Auth_Manager;
      T   : Tenant_ID)
   is
   begin
      Mgr.Tenants (T).Installed := False;
      Zeroize_Bytes_32 (Mgr.Tenants (T).RO_Secret_Hash);
      Zeroize_Bytes_32 (Mgr.Tenants (T).RW_Secret_Hash);
      Zeroize_Bytes_32 (Mgr.Tenants (T).Adm_Secret_Hash);
      if Mgr.Tenants (T).Cred_Gen < Cred_Gen_Type'Last then
         Mgr.Tenants (T).Cred_Gen := Mgr.Tenants (T).Cred_Gen + 1;
      end if;
   end Revoke_Tenant_Credentials;

   procedure Authenticate_Tenant_Session
     (Mgr       : in out Auth_Manager;
      Reg       : Tenant_Registry;
      T         : Tenant_ID;
      Secret    : Byte_Array;
      Session   : out Session_Context;
      Status    : out Op_Status;
      Now_Ticks : Tick_Type := 0)
   is
      Digest   : Bytes_32_Array;
      Match_RO : Boolean;
      Match_RW : Boolean;
      Match_Ad : Boolean;
      Exp_Tick : Tick_Type := No_Expiration;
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

      Hash_Credential_SHA256 (Mgr.Auth_Salt, T, Secret, Digest);
      Match_RO := Constant_Time_Eq_32 (Digest, Mgr.Tenants (T).RO_Secret_Hash);
      Match_RW := Constant_Time_Eq_32 (Digest, Mgr.Tenants (T).RW_Secret_Hash);
      Match_Ad := Constant_Time_Eq_32 (Digest, Mgr.Tenants (T).Adm_Secret_Hash);
      Zeroize_Bytes_32 (Digest);

      if Mgr.Tenants (T).Session_TTL_Ms /= No_Expiration then
         if Tick_Type'Last - Now_Ticks < Mgr.Tenants (T).Session_TTL_Ms then
            Exp_Tick := Tick_Type'Last;
         else
            Exp_Tick := Now_Ticks + Mgr.Tenants (T).Session_TTL_Ms;
         end if;
         if Exp_Tick = No_Expiration then
            Exp_Tick := 1;
         end if;
      end if;

      if Match_Ad then
         Mgr.Tenants (T).Failed_Attempts := 0;
         Session :=
           (Authenticated => True,
            Tenant        => T,
            Epoch         => Reg.Tenants (T).Epoch,
            Cred_Gen      => Mgr.Tenants (T).Cred_Gen,
            Role          => Role_Tenant_Admin,
            Expires_At    => Exp_Tick,
            Proto         => Proto_RESP2,
            Conn_ID       => 0,
            In_Multi      => False,
            Txn_Count     => 0,
            Txn_Cmds      => Empty_Txn_Queue);
         Status := Status_OK;
      elsif Match_RW then
         Mgr.Tenants (T).Failed_Attempts := 0;
         Session :=
           (Authenticated => True,
            Tenant        => T,
            Epoch         => Reg.Tenants (T).Epoch,
            Cred_Gen      => Mgr.Tenants (T).Cred_Gen,
            Role          => Role_Read_Write,
            Expires_At    => Exp_Tick,
            Proto         => Proto_RESP2,
            Conn_ID       => 0,
            In_Multi      => False,
            Txn_Count     => 0,
            Txn_Cmds      => Empty_Txn_Queue);
         Status := Status_OK;
      elsif Match_RO then
         Mgr.Tenants (T).Failed_Attempts := 0;
         Session :=
           (Authenticated => True,
            Tenant        => T,
            Epoch         => Reg.Tenants (T).Epoch,
            Cred_Gen      => Mgr.Tenants (T).Cred_Gen,
            Role          => Role_Read_Only,
            Expires_At    => Exp_Tick,
            Proto         => Proto_RESP2,
            Conn_ID       => 0,
            In_Multi      => False,
            Txn_Count     => 0,
            Txn_Cmds      => Empty_Txn_Queue);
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
      Digest : Bytes_32_Array;
      Match  : Boolean;
   begin
      Session := Unauthenticated_Session;
      if not Mgr.Provider_Installed then
         Status := Status_Unauthenticated;
         return;
      end if;

      Hash_Credential_SHA256 (Mgr.Auth_Salt, No_Tenant, Secret, Digest);
      Match := Constant_Time_Eq_32 (Digest, Mgr.Provider_Secret_Hash);
      Zeroize_Bytes_32 (Digest);

      if Match then
         Session :=
           (Authenticated => True,
            Tenant        => No_Tenant,
            Epoch         => 0,
            Cred_Gen      => 0,
            Role          => Role_Provider_Admin,
            Expires_At    => No_Expiration,
            Proto         => Proto_RESP2,
            Conn_ID       => 0,
            In_Multi      => False,
            Txn_Count     => 0,
            Txn_Cmds      => Empty_Txn_Queue);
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
      Needs_Admin : Boolean   := False;
      Now_Ticks   : Tick_Type := 0) return Op_Status
   is
   begin
      if not Session.Authenticated or else Session.Tenant not in Tenant_ID then
         return Status_Unauthenticated;
      end if;

      if Session.Role not in Customer_Data_Role then
         return Status_Forbidden_Role;
      end if;

      if Session.Expires_At /= No_Expiration
        and then Now_Ticks >= Session.Expires_At
      then
         return Status_Unauthenticated;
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
