with NakedKV_E1000; use NakedKV_E1000;

package body NakedKV_NIC is

   Active_Kind : NIC_Driver_Kind := NIC_None;

   procedure Init_Active_NIC
     (PCI_Dev : PCI_NIC_Info;
      MAC_Out : out MAC_Address;
      Success : out Boolean)
   is
   begin
      MAC_Out     := (others => 0);
      Success     := False;
      Active_Kind := NIC_None;

      if not PCI_Dev.Found then
         return;
      end if;

      case PCI_Dev.Kind is
         when NIC_Intel_E1000 =>
            Init_Intel_E1000 (PCI_Dev.MMIO_Base, MAC_Out, Success);
            if Success then
               Active_Kind := NIC_Intel_E1000;
            end if;
         when NIC_VirtIO_Net =>
            Init_VirtIO_Net (PCI_Dev.IO_Base, MAC_Out, Success);
            if Success then
               Active_Kind := NIC_VirtIO_Net;
            end if;
         when NIC_None =>
            null;
      end case;
   end Init_Active_NIC;

   procedure NIC_Poll_Receive_Frame
     (Frame_Out : out Byte_Array;
      Frame_Len : out Natural;
      Received  : out Boolean)
   is
   begin
      case Active_Kind is
         when NIC_Intel_E1000 =>
            E1000_Poll_Receive_Frame (Frame_Out, Frame_Len, Received);
         when NIC_VirtIO_Net =>
            Poll_Receive_Frame (Frame_Out, Frame_Len, Received);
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
            E1000_Transmit_Frame (Frame_In, Frame_Len, Sent_OK);
         when NIC_VirtIO_Net =>
            Transmit_Frame (Frame_In, Frame_Len, Sent_OK);
         when NIC_None =>
            Sent_OK := False;
      end case;
   end NIC_Transmit_Frame;

end NakedKV_NIC;
