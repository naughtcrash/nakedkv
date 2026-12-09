------------------------------------------------------------------------------
--  NakedKV Minimal Bare-Metal x86-64 System.Parameters                     --
------------------------------------------------------------------------------
package System.Parameters is
   pragma Pure;

   type Size_Type is range -2 ** 63 .. 2 ** 63 - 1;

   Unspecified_Size : constant Size_Type := Size_Type'First;

   Runtime_Default_Sec_Stack_Size : constant Size_Type := 65_536;

   Sec_Stack_Dynamic : constant Boolean := False;

end System.Parameters;
