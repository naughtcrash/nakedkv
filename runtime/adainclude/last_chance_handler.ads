------------------------------------------------------------------------------
--  NakedKV Bare-Metal Last Chance Handler                                  --
--  Invoked on any unproved/hardware runtime check failure on bare metal.   --
------------------------------------------------------------------------------

with System;

package Last_Chance_Handler is
   pragma Preelaborate;

   procedure Last_Chance_Handler
     (Msg  : System.Address;
      Line : Integer)
     with Export,
          Convention    => C,
          External_Name => "__gnat_last_chance_handler",
          No_Return;

end Last_Chance_Handler;
