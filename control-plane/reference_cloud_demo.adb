------------------------------------------------------------------------------
--  NakedKV Cloud Service Provisioning Reference Application (Section 22)   --
--  Demonstrates the full 14-step provider -> tenant -> Redis client flow.  --
------------------------------------------------------------------------------
with Ada.Text_IO;     use Ada.Text_IO;
with Interfaces;      use Interfaces;
with NakedKV_Types;   use NakedKV_Types;
with NakedKV_Tenancy; use NakedKV_Tenancy;
with NakedKV_Auth;    use NakedKV_Auth;
with NakedKV_RESP;    use NakedKV_RESP;
with NakedKV_Workers; use NakedKV_Workers;
with NakedKV_Mgmt;    use NakedKV_Mgmt;

procedure Reference_Cloud_Demo is
   Inst      : NakedKV_Instance;
   Mgmt      : Mgmt_State;
   Prov_Sess : Session_Context;
   Cust_A    : Session_Context := Unauthenticated_Session;
   Cust_B    : Session_Context := Unauthenticated_Session;
   St        : Op_Status;
   Resp      : Encoded_Response;

   function To_Bytes (S : String) return Byte_Array is
      Res : Byte_Array (1 .. S'Length) := (others => 0);
   begin
      for I in 0 .. S'Length - 1 loop
         Res (I + 1) := Byte (Character'Pos (S (S'First + I)));
      end loop;
      return Res;
   end To_Bytes;

   function Wire_Text (R : Encoded_Response) return String is
      S : String (1 .. R.Len);
   begin
      for I in 1 .. R.Len loop
         if R.Bytes (I) >= 32 and then R.Bytes (I) <= 126 then
            S (I) := Character'Val (Natural (R.Bytes (I)));
         else
            S (I) := ' ';
         end if;
      end loop;
      return S;
   end Wire_Text;

   procedure Exec_Client
     (S    : in out Session_Context;
      Line : String)
   is
      Raw  : constant Byte_Array := To_Bytes (Line & ASCII.CR & ASCII.LF);
      PSt  : Parse_Status;
      Cons : Natural;
      Cmd  : Parsed_Command;
   begin
      Parse_Next_Frame (Raw, PSt, Cons, Cmd);
      Execute_Command (Inst, S, Cmd, 1_000, Raw'Length, Resp);
      Put_Line ("  Client >> " & Line & "   ==> " & Wire_Text (Resp));
   end Exec_Client;

begin
   Put_Line ("=== NakedKV Cloud Provider Control-Plane Reference Workflow ===");
   Init_Instance (Inst, Num_Shards => 4, Num_Cores => 4);
   Install_Provider_Credential (Inst.Auth, To_Bytes ("cloud-provider-root-key"));
   Authenticate_Provider_Session (Inst.Auth, To_Bytes ("cloud-provider-root-key"), Prov_Sess, St);
   Put_Line ("[Step 1-3] Node registered; free capacity:" &
             Natural'Image (Total_System_Slots - System_Reserve_Slots - Inst.Tenants.Reserved_Total) &
             " slots (System Reserve =" & Natural'Image (System_Reserve_Slots) & ")");

   Provision_Tenant_Atomic
     (Inst, Mgmt, Prov_Sess, 1001, 1, 32, Mode_A_Shared, Policy_Tenant_Local_Evict,
      To_Bytes ("acme_ro_key"), To_Bytes ("acme_rw_key"), To_Bytes ("acme_adm_key"), St);
   Put_Line ("[Step 4-8] Provisioned Customer 'AcmeCorp' -> Tenant_ID=1, Epoch=" &
             Epoch_Type'Image (Inst.Tenants.Tenants (1).Epoch) & ", Quota=32 slots");

   Provision_Tenant_Atomic
     (Inst, Mgmt, Prov_Sess, 1002, 2, 16, Mode_B_Dedicated_Resources, Policy_No_Eviction,
      To_Bytes ("globex_ro_key"), To_Bytes ("globex_rw_key"), To_Bytes ("globex_adm_key"), St);
   Put_Line ("[Step 4-8] Provisioned Customer 'Globex'   -> Tenant_ID=2, Epoch=" &
             Epoch_Type'Image (Inst.Tenants.Tenants (2).Epoch) & ", Quota=16 slots");

   Put_Line ("[Step 9-12] Customers connect & execute isolated workloads:");
   Exec_Client (Cust_A, "AUTH 1 acme_rw_key");
   Exec_Client (Cust_A, "SET invoice:100 paid_by_acme");
   Exec_Client (Cust_B, "AUTH 2 globex_rw_key");
   Exec_Client (Cust_B, "SET invoice:100 pending_globex");
   Exec_Client (Cust_A, "GET invoice:100");
   Exec_Client (Cust_B, "GET invoice:100");

   Put_Line ("[Step 13] Attributable Billing & Usage Metrics:");
   Put_Line ("  Tenant 1 (Acme)   -> Writes:" &
             Unsigned_64'Image (Inst.Metrics.Tenants (1).Write_Ops) &
             ", Reads:" & Unsigned_64'Image (Inst.Metrics.Tenants (1).Read_Ops) &
             ", WorkUnits:" & Unsigned_64'Image (Inst.Metrics.Tenants (1).CPU_Work_Units) &
             ", ChargedSlots:" & Natural'Image (Inst.Tenants.Tenants (1).Charged_Slots));
   Put_Line ("  Tenant 2 (Globex) -> Writes:" &
             Unsigned_64'Image (Inst.Metrics.Tenants (2).Write_Ops) &
             ", Reads:" & Unsigned_64'Image (Inst.Metrics.Tenants (2).Read_Ops) &
             ", WorkUnits:" & Unsigned_64'Image (Inst.Metrics.Tenants (2).CPU_Work_Units) &
             ", ChargedSlots:" & Natural'Image (Inst.Tenants.Tenants (2).Charged_Slots));

   Delete_Tenant_Atomic (Inst, Mgmt, Prov_Sess, 2, St);
   Put_Line ("[Step 14] Deleted Tenant 2 (Globex): State=" &
             Lifecycle_State'Image (Inst.Tenants.Tenants (2).State) &
             ", ChargedSlots=" & Natural'Image (Inst.Tenants.Tenants (2).Charged_Slots));
   Exec_Client (Cust_A, "GET invoice:100");
   Put_Line ("=== Reference Cloud Provisioning Workflow Complete ===");
end Reference_Cloud_Demo;
