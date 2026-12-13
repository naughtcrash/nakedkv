------------------------------------------------------------------------------
--  NakedKV_Bare_Net — Multi-Port Appliance Transport on NakedCore TCP      --
--  Built directly on NakedCore.Networking.Stack & NakedCore.Networking.TCP --
--  (100% SPARK_Mode => On 11-state RFC 9293 TCP, ARP, IPv4, ICMP):         --
--    Port 6379: RESP2 & RESP3 Customer Data Plane (M4, M6, M7, M8 DRR)     --
--    Port 6380: Ed25519-Signed Cloud Management, Updates, HA & Migration   --
--    Port 6381: X25519+Ed25519+ChaCha20-Poly1305 AEAD Data Plane (M10)     --
------------------------------------------------------------------------------
with Interfaces;      use Interfaces;
with NakedKV_Types;   use NakedKV_Types;
with NakedKV_Crypto;  use NakedKV_Crypto;
with NakedKV_HW_Ext;  use NakedKV_HW_Ext;
with NakedKV_Workers; use NakedKV_Workers;
with NakedKV_Mgmt;    use NakedKV_Mgmt;

package NakedKV_Bare_Net is

   subtype IPv4_Addr is Byte_Array (1 .. 4);

   Default_Appliance_IP  : constant IPv4_Addr   := (10, 0, 2, 15);
   Default_RESP_Port     : constant Unsigned_16 := 6379;
   Default_Mgmt_Port     : constant Unsigned_16 := 6380;
   Default_TLS_AEAD_Port : constant Unsigned_16 := 6381;

   procedure Register_SMP_Workers;

   procedure Verify_Simultaneous_Multicore
     (Online_Count : Positive;
      Verified     : out Boolean);

   function Core_Executed_Ops (C : Core_ID) return Unsigned_64;
   procedure Increment_BSP_Ops;

   procedure Init_Network_Stack
     (Local_MAC         : MAC_Address;
      Server_Ident_Seed : Bytes_32_Array;
      Local_IP          : IPv4_Addr := Default_Appliance_IP);

   procedure Poll_And_Process_Packet
     (Inst      : aliased in out NakedKV_Instance;
      Mgmt      : in out Mgmt_State;
      Now_Ticks : Tick_Type;
      Did_Work  : out Boolean);

   procedure Sweep_Network_Timers
     (Inst      : in out NakedKV_Instance;
      Now_Ticks : Tick_Type);

end NakedKV_Bare_Net;
