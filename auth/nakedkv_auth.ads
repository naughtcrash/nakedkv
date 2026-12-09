------------------------------------------------------------------------------
--  NakedKV_Auth — Deny-By-Default RBAC, Credential Rotation & Revocation   --
--  Implements Sections 8, 16, 19 (SPARK_Mode => On)                        --
--  Enforces strict separation between Tenant Admin and Provider Admin.     --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;      use Interfaces;
with NakedKV_Types;   use NakedKV_Types;
with NakedKV_Hash;    use NakedKV_Hash;
with NakedKV_Tenancy; use NakedKV_Tenancy;

package NakedKV_Auth is
   pragma Preelaborate;

   --  Separate Authorization Domains (Section 16)
   type Role_Type is
     (Role_None,
      Role_Read_Only,
      Role_Read_Write,
      Role_Tenant_Admin,
      Role_Provider_Admin);

   subtype Customer_Data_Role is Role_Type range Role_Read_Only .. Role_Tenant_Admin;

   Max_Auth_Failures : constant := 5;

   type Tenant_Cred_Record is record
      Installed       : Boolean       := False;
      Cred_Gen        : Cred_Gen_Type := 0;
      RO_Secret_Hash  : Unsigned_64   := 0;
      RW_Secret_Hash  : Unsigned_64   := 0;
      Adm_Secret_Hash : Unsigned_64   := 0;
      Failed_Attempts : Natural       := 0;
   end record;

   type Tenant_Cred_Array is array (Tenant_ID) of Tenant_Cred_Record;

   type Auth_Manager is record
      Auth_Seed            : Sip_Key           := Default_Auth_Seed;
      Tenants              : Tenant_Cred_Array := (others => (others => <>));
      Provider_Installed   : Boolean           := False;
      Provider_Secret_Hash : Unsigned_64       := 0;
   end record;

   --  Immutable Connection Authentication Context (Section 8 & 16)
   type Session_Context is record
      Authenticated : Boolean       := False;
      Tenant        : Opt_Tenant_ID := No_Tenant;
      Epoch         : Epoch_Type    := 0;
      Cred_Gen      : Cred_Gen_Type := 0;
      Role          : Role_Type     := Role_None;
   end record;

   Unauthenticated_Session : constant Session_Context :=
     (Authenticated => False,
      Tenant        => No_Tenant,
      Epoch         => 0,
      Cred_Gen      => 0,
      Role          => Role_None);

   function Compute_Secret_Digest
     (Seed   : Sip_Key;
      Domain : Opt_Tenant_ID;
      Secret : Byte_Array) return Unsigned_64
     with Pre => Secret'Length in 1 .. 256;

   procedure Install_Provider_Credential
     (Mgr    : in out Auth_Manager;
      Secret : Byte_Array)
     with Pre  => Secret'Length in 1 .. 256,
          Post => Mgr.Provider_Installed
                  and then Mgr.Tenants = Mgr'Old.Tenants;

   procedure Install_Or_Rotate_Tenant_Credentials
     (Mgr        : in out Auth_Manager;
      T          : Tenant_ID;
      RO_Secret  : Byte_Array;
      RW_Secret  : Byte_Array;
      Adm_Secret : Byte_Array;
      Success    : out Boolean)
     with Pre  => RO_Secret'Length in 1 .. 256
                  and then RW_Secret'Length in 1 .. 256
                  and then Adm_Secret'Length in 1 .. 256,
          Post => (for all Other in Tenant_ID =>
                     (if Other /= T then Mgr.Tenants (Other) = Mgr'Old.Tenants (Other)))
                  and then (if Success then
                              Mgr.Tenants (T).Installed
                              and then Mgr.Tenants (T).Cred_Gen =
                                       Mgr'Old.Tenants (T).Cred_Gen + 1);

   procedure Revoke_Tenant_Credentials
     (Mgr : in out Auth_Manager;
      T   : Tenant_ID)
     with Post => not Mgr.Tenants (T).Installed
                  and then Mgr.Tenants (T).RO_Secret_Hash = 0
                  and then Mgr.Tenants (T).RW_Secret_Hash = 0
                  and then Mgr.Tenants (T).Adm_Secret_Hash = 0
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Mgr.Tenants (Other) = Mgr'Old.Tenants (Other)));

   --  Authenticate a customer connection: AUTH <tenant_id> <secret>
   --  Binds (Tenant_ID, Epoch, Cred_Gen, Role) from live registry & credential store.
   procedure Authenticate_Tenant_Session
     (Mgr     : in out Auth_Manager;
      Reg     : Tenant_Registry;
      T       : Tenant_ID;
      Secret  : Byte_Array;
      Session : out Session_Context;
      Status  : out Op_Status)
     with Pre  => Secret'Length in 1 .. 256,
          Post => (if Status = Status_OK then
                     Session.Authenticated
                     and then Session.Tenant = T
                     and then Session.Epoch = Reg.Tenants (T).Epoch
                     and then Session.Cred_Gen = Mgr.Tenants (T).Cred_Gen
                     and then Session.Role in Customer_Data_Role
                     and then Reg.Tenants (T).State = State_Active
                     and then Mgr.Tenants (T).Installed
                   else
                     Session = Unauthenticated_Session);

   --  Authenticate a provider control-plane session (separate domain: Tenant = No_Tenant!)
   procedure Authenticate_Provider_Session
     (Mgr     : Auth_Manager;
      Secret  : Byte_Array;
      Session : out Session_Context;
      Status  : out Op_Status)
     with Pre  => Secret'Length in 1 .. 256,
          Post => (if Status = Status_OK then
                     Session.Authenticated
                     and then Session.Tenant = No_Tenant
                     and then Session.Role = Role_Provider_Admin
                   else
                     Session = Unauthenticated_Session);

   --  Deny-by-default per-request authorization check (handles credential revocation
   --  and tenant suspension/deletion immediately for subsequent or in-flight requests!)
   function Authorize_Customer_Request
     (Mgr         : Auth_Manager;
      Reg         : Tenant_Registry;
      Session     : Session_Context;
      Needs_Write : Boolean;
      Needs_Admin : Boolean := False) return Op_Status
     with Post =>
       (if Authorize_Customer_Request'Result = Status_OK then
          Session.Authenticated
          and then Session.Tenant in Tenant_ID
          and then Reg.Tenants (Session.Tenant).State = State_Active
          and then Reg.Tenants (Session.Tenant).Epoch = Session.Epoch
          and then Mgr.Tenants (Session.Tenant).Installed
          and then Mgr.Tenants (Session.Tenant).Cred_Gen = Session.Cred_Gen
          and then Session.Role in Customer_Data_Role
          and then Session.Role /= Role_Provider_Admin
          and then (if Needs_Admin then Session.Role = Role_Tenant_Admin)
          and then (if Needs_Write then
                      Session.Role in Role_Read_Write | Role_Tenant_Admin));

   --  Verify provider control-plane privilege (Tenant Admins can NEVER pass this check!)
   function Is_Authorized_Provider (Session : Session_Context) return Boolean is
     (Session.Authenticated
      and then Session.Tenant = No_Tenant
      and then Session.Role = Role_Provider_Admin);

end NakedKV_Auth;
