------------------------------------------------------------------------------
--  NakedKV_Appliance_State — Static NX-Protected Bare-Metal .bss Storage   --
------------------------------------------------------------------------------
with NakedKV_Types;   use NakedKV_Types;
with NakedKV_Auth;    use NakedKV_Auth;
with NakedKV_Memory;  use NakedKV_Memory;
with NakedKV_Workers; use NakedKV_Workers;
with NakedKV_Mgmt;    use NakedKV_Mgmt;

package NakedKV_Appliance_State is

   Global_Inst       : aliased NakedKV_Instance;
   Global_Mgmt       : Mgmt_State;
   Global_Page_Alloc : Physical_Frame_Allocator;
   Serial_Session    : Session_Context      := Unauthenticated_Session;
   Serial_Rx_Buf     : Byte_Array (1 .. 512) := (others => 0);
   Serial_Rx_Len     : Natural              := 0;

end NakedKV_Appliance_State;
