------------------------------------------------------------------------------
--  NakedKV_Bare_Net — Bare-Metal Ethernet / ARP / IPv4 / ICMP / TCP Stack  --
--  Integrates VirtIO-Net DMA directly with Verified SPARK RESP2 & Multicore--
--  Sharded Storage Workers on TCP Port 6379 (Sections 14, 15, M4, M6, M7). --
------------------------------------------------------------------------------
with Interfaces;         use Interfaces;
with NakedKV_Types;      use NakedKV_Types;
with NakedKV_VirtIO_Net; use NakedKV_VirtIO_Net;
with NakedKV_Workers;    use NakedKV_Workers;

package NakedKV_Bare_Net is

   subtype IPv4_Addr is Byte_Array (1 .. 4);

   Default_Appliance_IP : constant IPv4_Addr := (10, 0, 2, 15);
   Default_RESP_Port    : constant Unsigned_16 := 6379;

   procedure Init_Network_Stack
     (Local_MAC : MAC_Address;
      Local_IP  : IPv4_Addr := Default_Appliance_IP);

   --  Poll VirtIO-Net RX ring and process Ethernet/ARP/IPv4/ICMP/TCP:6379
   procedure Poll_And_Process_Packet
     (Inst      : aliased in out NakedKV_Instance;
      Now_Ticks : Tick_Type;
      Did_Work  : out Boolean);

end NakedKV_Bare_Net;
