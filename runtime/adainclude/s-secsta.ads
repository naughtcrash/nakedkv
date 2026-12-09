------------------------------------------------------------------------------
--  NakedKV Minimal Static Zeroized Secondary Stack for Bare-Metal x86-64   --
--  Zero dynamic allocation; automatically zeroizes popped cryptographic    --
--  frames on SS_Release to prevent residual key/plaintext leakage.         --
------------------------------------------------------------------------------
with System.Parameters;
with System.Storage_Elements;

package System.Secondary_Stack is
   pragma Preelaborate;

   package SSE renames System.Storage_Elements;

   SS_Pool : Integer := 0;

   type SS_Stack (Default_Chunk_Size : System.Parameters.Size_Type) is record
      Dummy : Integer := 0;
   end record;

   Binder_SS_Count : Natural := 0
     with Export, Convention => Ada, External_Name => "__gnat_binder_ss_count";

   Default_SS_Size : System.Parameters.Size_Type :=
     System.Parameters.Runtime_Default_Sec_Stack_Size
     with Export, Convention => C, External_Name => "__gnat_default_ss_size";

   Default_SS_Pool : System.Address := System.Null_Address
     with Export, Convention => Ada, External_Name => "__gnat_default_ss_pool";

   type Mark_Id is private;

   procedure SS_Allocate
     (Addr         : out Address;
      Storage_Size : SSE.Storage_Count;
      Alignment    : SSE.Storage_Count := Standard'Maximum_Alignment);

   function SS_Mark return Mark_Id;

   procedure SS_Release (M : Mark_Id);

private
   type Mark_Id is new SSE.Storage_Count;
end System.Secondary_Stack;
