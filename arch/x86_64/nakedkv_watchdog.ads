------------------------------------------------------------------------------
--  NakedKV_Watchdog — Bare-Metal Hardware Watchdog Driver (IB700 on x86-64)--
------------------------------------------------------------------------------
package NakedKV_Watchdog is

   procedure Init_Hardware_Watchdog;
   procedure Pet_Hardware_Watchdog;
   procedure Disarm_Hardware_Watchdog;

end NakedKV_Watchdog;
