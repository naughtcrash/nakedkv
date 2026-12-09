with Last_Chance_Handler;

package body System.Secondary_Stack is
   use type SSE.Storage_Offset;

   SS_Capacity : constant SSE.Storage_Count := 65_536;

   Buffer : SSE.Storage_Array (1 .. SS_Capacity) := (others => 0)
     with Alignment => 16;
   Top    : SSE.Storage_Count := 0;

   procedure SS_Allocate
     (Addr         : out Address;
      Storage_Size : SSE.Storage_Count;
      Alignment    : SSE.Storage_Count := Standard'Maximum_Alignment)
   is
      Align_Val : constant SSE.Storage_Count :=
        (if Alignment > 0 then Alignment else 16);
      Rem_Align : constant SSE.Storage_Count := Top mod Align_Val;
      Pad       : constant SSE.Storage_Count :=
        (if Rem_Align = 0 then 0 else Align_Val - Rem_Align);
      Start_Off : constant SSE.Storage_Count := Top + Pad;
   begin
      if Start_Off + Storage_Size > SS_Capacity then
         Last_Chance_Handler.Last_Chance_Handler (Null_Address, 25);
      end if;

      Top  := Start_Off + Storage_Size;
      Addr := Buffer (Start_Off + 1)'Address;
   end SS_Allocate;

   function SS_Mark return Mark_Id is
   begin
      return Mark_Id (Top);
   end SS_Mark;

   procedure SS_Release (M : Mark_Id) is
      New_Top : constant SSE.Storage_Count := SSE.Storage_Count (M);
   begin
      if New_Top < Top then
         --  Zeroize released temporary secondary-stack slice (Section 13 & 19)
         for I in New_Top + 1 .. Top loop
            Buffer (I) := 0;
         end loop;
         Top := New_Top;
      end if;
   end SS_Release;

end System.Secondary_Stack;
