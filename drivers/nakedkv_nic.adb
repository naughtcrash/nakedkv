with NakedCore;
with NakedCore.Drivers.Virtio.Net;

package body NakedKV_NIC is

   use type NakedCore.Status_Code;
   package VNet renames NakedCore.Drivers.Virtio.Net;

   Active_Kind : Active_NIC_Driver := NIC_None;

   procedure Discover_And_Init_NIC
     (Driver_Out : out Active_NIC_Driver;
      MMIO_Out   : out Unsigned_64;
      IO_Out     : out Unsigned_16;
      MAC_Out    : out MAC_Address;
      Success    : out Boolean)
   is
      Phys_Found : Boolean;
      V_MAC      : VNet.MAC_Bytes := (others => 0);
      V_St       : NakedCore.Status_Code;
   begin
      Active_Kind := NIC_None;
      Driver_Out  := NIC_None;
      MMIO_Out    := 0;
      IO_Out      := 0;
      MAC_Out     := (others => 0);
      Success     := False;

      --  1. Prefer physical Intel e1000 Gigabit Ethernet when attached on PCIe
      Try_Init_Physical_NIC (Phys_Found, MMIO_Out, IO_Out, MAC_Out);
      if Phys_Found then
         Active_Kind := NIC_Intel_E1000;
         Driver_Out  := NIC_Intel_E1000;
         Success     := True;
         return;
      end if;

      --  2. Otherwise attach NakedCore VirtIO-Net (x86-64 VirtIO-PCI or ARM64 VirtIO-MMIO)
      VNet.Discover_And_Initialize (V_MAC, V_St);
      if V_St = NakedCore.Status_OK then
         for I in 1 .. 6 loop
            MAC_Out (I) := V_MAC (I);
         end loop;
         Active_Kind := NIC_NakedCore_VirtIO;
         Driver_Out  := NIC_NakedCore_VirtIO;
         Success     := True;
      end if;
   end Discover_And_Init_NIC;

   procedure NIC_Poll_Receive_Frame
     (Frame_Out : out Byte_Array;
      Frame_Len : out Natural;
      Received  : out Boolean)
   is
      V_Buf : NakedCore.Byte_Array (1 .. VNet.Max_Ethernet_Frame_Bytes);
   begin
      case Active_Kind is
         when NIC_Intel_E1000 =>
            Physical_NIC_Poll_Receive (Frame_Out, Frame_Len, Received);

         when NIC_NakedCore_VirtIO =>
            Frame_Out := (others => 0);
            VNet.Poll_Receive (V_Buf, Frame_Len, Received);
            if Received and then Frame_Len > 0 then
               declare
                  Lim : constant Natural :=
                    (if Frame_Len <= Frame_Out'Length then Frame_Len else Frame_Out'Length);
               begin
                  for I in 0 .. Lim - 1 loop
                     Frame_Out (Frame_Out'First + I) := V_Buf (1 + I);
                  end loop;
                  Frame_Len := Lim;
               end;
            else
               Frame_Len := 0;
               Received  := False;
            end if;

         when NIC_None =>
            Frame_Out := (others => 0);
            Frame_Len := 0;
            Received  := False;
      end case;
   end NIC_Poll_Receive_Frame;

   procedure NIC_Transmit_Frame
     (Frame_In  : Byte_Array;
      Frame_Len : Positive;
      Sent_OK   : out Boolean)
   is
   begin
      case Active_Kind is
         when NIC_Intel_E1000 =>
            Physical_NIC_Transmit (Frame_In, Frame_Len, Sent_OK);

         when NIC_NakedCore_VirtIO =>
            if Frame_Len > Frame_In'Length or else Frame_Len > VNet.Max_Ethernet_Frame_Bytes then
               Sent_OK := False;
               return;
            end if;
            declare
               V_Buf : NakedCore.Byte_Array (1 .. Frame_Len);
               V_St  : NakedCore.Status_Code;
            begin
               for I in 0 .. Frame_Len - 1 loop
                  V_Buf (1 + I) := Frame_In (Frame_In'First + I);
               end loop;
               VNet.Transmit (V_Buf, Frame_Len, V_St);
               Sent_OK := (V_St = NakedCore.Status_OK);
            end;

         when NIC_None =>
            Sent_OK := False;
      end case;
   end NIC_Transmit_Frame;

end NakedKV_NIC;
