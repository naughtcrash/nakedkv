------------------------------------------------------------------------------
--  NakedKV_Watchdog — Bare-Metal IB700 ISA Hardware Watchdog Driver        --
--  Implements Section 5 & 17 Hardware Watchdog Protection (M10)            --
------------------------------------------------------------------------------
with Interfaces; use Interfaces;

package NakedKV_Watchdog is
   pragma Preelaborate;

   --  Arm IB700 hardware watchdog (~30 second timeout code = 0x00)
   procedure Init_Hardware_Watchdog;

   --  Refresh / pet hardware watchdog in main appliance execution loop
   procedure Pet_Hardware_Watchdog with Inline;

   --  Disarm hardware watchdog before clean administrative poweroff
   procedure Disarm_Hardware_Watchdog;

end NakedKV_Watchdog;
