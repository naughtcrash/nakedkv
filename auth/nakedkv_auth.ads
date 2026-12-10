------------------------------------------------------------------------------
--  NakedKV_Auth — Deny-By-Default RBAC, SHA-256 Digests, Session Expiry    --
--  Implements Sections 8, 16, 17, 19 & M10 (SPARK_Mode => On)              --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;      use Interfaces;
with NakedKV_Types;   use NakedKV_Types;
with NakedKV_Crypto;  use NakedKV_Crypto;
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

   Default_Auth_Salt : constant Bytes_32_Array :=
     (16#4E#, 16#61#, 16#6B#, 16#65#, 16#64#, 16#4B#, 16#56#, 16#2D#,
      16#53#, 16#48#, 16#41#, 16#32#, 16#35#, 16#36#, 16#2D#, 16#53#,
      16#61#, 16#6C#, 16#74#, 16#2D#, 16#32#, 16#30#, 16#32#, 16#36#,
      16#2D#, 16#56#, 16#65#, 16#72#, 16#69#, 16#66#, 16#79#, 16#21#);

   type Tenant_Cred_Record is record
      Installed       : Boolean        := False;
      Cred_Gen        : Cred_Gen_Type  := 0;
      RO_Secret_Hash  : Bytes_32_Array := (others => 0);
      RW_Secret_Hash  : Bytes_32_Array := (others => 0);
      Adm_Secret_Hash : Bytes_32_Array := (others => 0);
      Failed_Attempts : Natural        := 0;
      Session_TTL_Ms  : Tick_Type      := No_Expiration;
   end record;

   type Tenant_Cred_Array is array (Tenant_ID) of Tenant_Cred_Record;

   type Auth_Manager is record
      Auth_Salt            : Bytes_32_Array    := Default_Auth_Salt;
      Tenants              : Tenant_Cred_Array := (others => (others => <>));
      Provider_Installed   : Boolean           := False;
      Provider_Secret_Hash : Bytes_32_Array    := (others => 0);
      Provider_Ed25519_PK  : Bytes_32_Array    := (others => 0);
   end record;

   --  Per-Connection MULTI/EXEC/DISCARD Bounded Transaction Queue (Section 12)
   Max_Txn_Queue_Depth : constant := 4;
   Max_Txn_Cmd_Args    : constant := 6;

   subtype Txn_Count_Type is Natural  range 0 .. Max_Txn_Queue_Depth;
   subtype Txn_Slot_Index is Positive range 1 .. Max_Txn_Queue_Depth;
   subtype Txn_Arg_Count  is Natural  range 0 .. Max_Txn_Cmd_Args;
   subtype Txn_Arg_Index  is Positive range 1 .. Max_Txn_Cmd_Args;

   type Txn_Arg_Slot is record
      Bytes : Key_Buffer   := (others => 0);
      Len   : Key_Len_Type := 0;
   end record;

   Zero_Txn_Arg : constant Txn_Arg_Slot :=
     (Bytes => (others => 0), Len => 0);

   type Txn_Arg_Array is array (Txn_Arg_Index) of Txn_Arg_Slot;

   type Queued_Txn_Cmd is record
      Argc : Txn_Arg_Count := 0;
      Args : Txn_Arg_Array := (others => (Bytes => (others => 0), Len => 0));
   end record;

   Zero_Txn_Cmd : constant Queued_Txn_Cmd :=
     (Argc => 0, Args => (others => (Bytes => (others => 0), Len => 0)));

   type Queued_Txn_Array is array (Txn_Slot_Index) of Queued_Txn_Cmd;

   Empty_Txn_Queue : constant Queued_Txn_Array :=
     (others => (Argc => 0, Args => (others => (Bytes => (others => 0), Len => 0))));

   --  Immutable Connection Authentication & Protocol/Transaction Context
   type Session_Context is record
      Authenticated : Boolean          := False;
      Tenant        : Opt_Tenant_ID    := No_Tenant;
      Epoch         : Epoch_Type       := 0;
      Cred_Gen      : Cred_Gen_Type    := 0;
      Role          : Role_Type        := Role_None;
      Expires_At    : Tick_Type        := No_Expiration;
      Proto         : Resp_Proto_Ver   := Proto_RESP2;
      Conn_ID       : Natural          := 0;
      In_Multi      : Boolean          := False;
      Txn_Count     : Txn_Count_Type   := 0;
      Txn_Cmds      : Queued_Txn_Array := (others => (others => <>));
   end record;

   Unauthenticated_Session : constant Session_Context :=
     (Authenticated => False,
      Tenant        => No_Tenant,
      Epoch         => 0,
      Cred_Gen      => 0,
      Role          => Role_None,
      Expires_At    => No_Expiration,
      Proto         => Proto_RESP2,
      Conn_ID       => 0,
      In_Multi      => False,
      Txn_Count     => 0,
      Txn_Cmds      => (others => (Argc => 0, Args => (others => (Bytes => (others => 0), Len => 0)))));

   procedure Install_Provider_Credential
     (Mgr    : in out Auth_Manager;
      Secret : Byte_Array)
     with Pre  => Secret'Length in 1 .. 256,
          Post => Mgr.Provider_Installed
                  and then Mgr.Tenants = Mgr'Old.Tenants;

   procedure Install_Provider_Ed25519_Public_Key
     (Mgr        : in out Auth_Manager;
      Public_Key : Bytes_32_Array)
     with Post => Mgr.Provider_Ed25519_PK = Public_Key
                  and then Mgr.Tenants = Mgr'Old.Tenants;

   procedure Configure_Tenant_Session_TTL
     (Mgr    : in out Auth_Manager;
      T      : Tenant_ID;
      TTL_Ms : Tick_Type)
     with Post => Mgr.Tenants (T).Session_TTL_Ms = TTL_Ms
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Mgr.Tenants (Other) = Mgr'Old.Tenants (Other)));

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
                  and then (for all Other in Tenant_ID =>
                              (if Other /= T then
                                 Mgr.Tenants (Other) = Mgr'Old.Tenants (Other)));

   --  Authenticate a customer connection: AUTH <tenant_id> <secret>
   procedure Authenticate_Tenant_Session
     (Mgr       : in out Auth_Manager;
      Reg       : Tenant_Registry;
      T         : Tenant_ID;
      Secret    : Byte_Array;
      Session   : out Session_Context;
      Status    : out Op_Status;
      Now_Ticks : Tick_Type := 0)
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

   --  Deny-by-default per-request authorization check (handles credential revocation,
   --  connection expiration, and tenant suspension/deletion immediately!)
   function Authorize_Customer_Request
     (Mgr         : Auth_Manager;
      Reg         : Tenant_Registry;
      Session     : Session_Context;
      Needs_Write : Boolean;
      Needs_Admin : Boolean   := False;
      Now_Ticks   : Tick_Type := 0) return Op_Status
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
          and then (Session.Expires_At = No_Expiration
                    or else Now_Ticks < Session.Expires_At)
          and then (if Needs_Admin then Session.Role = Role_Tenant_Admin)
          and then (if Needs_Write then
                      Session.Role in Role_Read_Write | Role_Tenant_Admin));

   function Is_Authorized_Provider (Session : Session_Context) return Boolean is
     (Session.Authenticated
      and then Session.Tenant = No_Tenant
      and then Session.Role = Role_Provider_Admin);

end NakedKV_Auth;
