with System;
with System.Storage_Elements; use System.Storage_Elements;
with NakedKV_X86_IO;          use NakedKV_X86_IO;

package body NakedKV_VirtIO_Net is

   --  Legacy VirtIO PCI I/O Register Offsets
   VIRTIO_PCI_HOST_FEATURES  : constant Unsigned_16 := 16#00#;
   VIRTIO_PCI_GUEST_FEATURES : constant Unsigned_16 := 16#04#;
   VIRTIO_PCI_QUEUE_PFN      : constant Unsigned_16 := 16#08#;
   VIRTIO_PCI_QUEUE_NUM      : constant Unsigned_16 := 16#0C#;
   VIRTIO_PCI_QUEUE_SEL      : constant Unsigned_16 := 16#0E#;
   VIRTIO_PCI_QUEUE_NOTIFY   : constant Unsigned_16 := 16#10#;
   VIRTIO_PCI_STATUS         : constant Unsigned_16 := 16#12#;
   VIRTIO_PCI_MAC_BASE       : constant Unsigned_16 := 16#14#;

   VIRTIO_STATUS_ACKNOWLEDGE : constant Unsigned_8 := 1;
   VIRTIO_STATUS_DRIVER      : constant Unsigned_8 := 2;
   VIRTIO_STATUS_DRIVER_OK   : constant Unsigned_8 := 4;

   VIRTIO_NET_F_MAC          : constant Unsigned_32 := Shift_Left (1, 5);
   VRING_DESC_F_WRITE        : constant Unsigned_16 := 2;

   VirtIO_Net_Hdr_Bytes      : constant := 10;
   Num_RX_Buffers            : constant := 16;
   DMA_Buf_Size              : constant := 2048;

   --  16 KiB 4096-byte aligned raw DMA Arenas for Queue 0 (RX) and Queue 1 (TX)
   --  Supports any hardware Queue_Num up to 256 descriptors.
   RX_Queue_Arena : Byte_Array (1 .. 16_384) := (others => 0) with Alignment => 4096;
   TX_Queue_Arena : Byte_Array (1 .. 16_384) := (others => 0) with Alignment => 4096;

   type RX_DMA_Pool is array (0 .. Num_RX_Buffers - 1) of Byte_Array (1 .. DMA_Buf_Size)
     with Alignment => 4096;

   RX_Buffers : RX_DMA_Pool := (others => (others => 0));
   TX_Buffer  : Byte_Array (1 .. DMA_Buf_Size) := (others => 0) with Alignment => 64;

   Dev_Ready      : Boolean     := False;
   Dev_IO_Base    : Unsigned_16 := 0;
   RX_Q_Size      : Natural     := 0;
   TX_Q_Size      : Natural     := 0;
   RX_Base_Phys   : Unsigned_64 := 0;
   TX_Base_Phys   : Unsigned_64 := 0;
   RX_Avail_Phys  : Unsigned_64 := 0;
   RX_Used_Phys   : Unsigned_64 := 0;
   TX_Avail_Phys  : Unsigned_64 := 0;
   TX_Used_Phys   : Unsigned_64 := 0;
   RX_Last_Used   : Unsigned_16 := 0;
   RX_Avail_Idx   : Unsigned_16 := 0;
   TX_Last_Used   : Unsigned_16 := 0;
   TX_Avail_Idx   : Unsigned_16 := 0;

   procedure Mem_Write_16 (Phys : Unsigned_64; Val : Unsigned_16) is
   begin
      Mem_Write_8 (Phys,     Unsigned_8 (Val and 16#FF#));
      Mem_Write_8 (Phys + 1, Unsigned_8 (Shift_Right (Val, 8) and 16#FF#));
   end Mem_Write_16;

   procedure Mem_Write_32 (Phys : Unsigned_64; Val : Unsigned_32) is
   begin
      Mem_Write_16 (Phys,     Unsigned_16 (Val and 16#FFFF#));
      Mem_Write_16 (Phys + 2, Unsigned_16 (Shift_Right (Val, 16) and 16#FFFF#));
   end Mem_Write_32;

   procedure Write_Descriptor
     (Ring_Base : Unsigned_64;
      Desc_Idx  : Natural;
      Buf_Phys  : Unsigned_64;
      Buf_Len   : Unsigned_32;
      Flags     : Unsigned_16;
      Next_Idx  : Unsigned_16)
   is
      Off : constant Unsigned_64 := Ring_Base + Unsigned_64 (Desc_Idx * 16);
   begin
      Mem_Write_64 (Off + 0,  Buf_Phys);
      Mem_Write_32 (Off + 8,  Buf_Len);
      Mem_Write_16 (Off + 12, Flags);
      Mem_Write_16 (Off + 14, Next_Idx);
   end Write_Descriptor;

   function Compute_Used_Offset (Q_Size : Natural) return Unsigned_64 is
      Avail_End : constant Natural := 16 * Q_Size + 6 + 2 * Q_Size;
      Aligned   : constant Natural := ((Avail_End + 4095) / 4096) * 4096;
   begin
      return Unsigned_64 (Aligned);
   end Compute_Used_Offset;

   procedure Init_VirtIO_Net
     (IO_Base : Unsigned_16;
      MAC_Out : out MAC_Address;
      Success : out Boolean)
   is
      Host_Feat : Unsigned_32;
      Q0_Num    : Unsigned_16;
      Q1_Num    : Unsigned_16;
   begin
      MAC_Out   := (others => 0);
      Dev_Ready := False;
      Success   := False;

      if IO_Base = 0 then
         return;
      end if;
      Dev_IO_Base := IO_Base;

      --  1. Reset VirtIO device & advertise ACKNOWLEDGE | DRIVER
      Out_8 (IO_Base + VIRTIO_PCI_STATUS, 0);
      Out_8 (IO_Base + VIRTIO_PCI_STATUS,
             VIRTIO_STATUS_ACKNOWLEDGE or VIRTIO_STATUS_DRIVER);

      --  2. Feature negotiation: negotiate ONLY VIRTIO_NET_F_MAC (10-byte hdr, full checksums)
      Host_Feat := In_32 (IO_Base + VIRTIO_PCI_HOST_FEATURES);
      Out_32 (IO_Base + VIRTIO_PCI_GUEST_FEATURES, Host_Feat and VIRTIO_NET_F_MAC);

      for I in 0 .. 5 loop
         MAC_Out (I + 1) := In_8 (IO_Base + VIRTIO_PCI_MAC_BASE + Unsigned_16 (I));
      end loop;

      --  3. Configure Queue 0 (Receive Virtqueue)
      Out_16 (IO_Base + VIRTIO_PCI_QUEUE_SEL, 0);
      Q0_Num := In_16 (IO_Base + VIRTIO_PCI_QUEUE_NUM);
      if Q0_Num < Num_RX_Buffers or else Q0_Num > 256 then
         return;
      end if;

      RX_Q_Size     := Natural (Q0_Num);
      RX_Queue_Arena := (others => 0);
      RX_Base_Phys  := Unsigned_64 (To_Integer (RX_Queue_Arena'Address));
      RX_Avail_Phys := RX_Base_Phys + Unsigned_64 (16 * RX_Q_Size);
      RX_Used_Phys  := RX_Base_Phys + Compute_Used_Offset (RX_Q_Size);

      Out_32 (IO_Base + VIRTIO_PCI_QUEUE_PFN,
              Unsigned_32 (Shift_Right (RX_Base_Phys, 12)));

      --  4. Configure Queue 1 (Transmit Virtqueue)
      Out_16 (IO_Base + VIRTIO_PCI_QUEUE_SEL, 1);
      Q1_Num := In_16 (IO_Base + VIRTIO_PCI_QUEUE_NUM);
      if Q1_Num < 4 or else Q1_Num > 256 then
         return;
      end if;

      TX_Q_Size     := Natural (Q1_Num);
      TX_Queue_Arena := (others => 0);
      TX_Base_Phys  := Unsigned_64 (To_Integer (TX_Queue_Arena'Address));
      TX_Avail_Phys := TX_Base_Phys + Unsigned_64 (16 * TX_Q_Size);
      TX_Used_Phys  := TX_Base_Phys + Compute_Used_Offset (TX_Q_Size);

      Out_32 (IO_Base + VIRTIO_PCI_QUEUE_PFN,
              Unsigned_32 (Shift_Right (TX_Base_Phys, 12)));

      --  5. Post preallocated DMA RX buffers into Queue 0
      RX_Last_Used := 0;
      RX_Avail_Idx := 0;
      TX_Last_Used := 0;
      TX_Avail_Idx := 0;

      for D in 0 .. Num_RX_Buffers - 1 loop
         declare
            Buf_Phys : constant Unsigned_64 :=
              Unsigned_64 (To_Integer (RX_Buffers (D)'Address));
         begin
            Write_Descriptor
              (Ring_Base => RX_Base_Phys,
               Desc_Idx  => D,
               Buf_Phys  => Buf_Phys,
               Buf_Len   => Unsigned_32 (DMA_Buf_Size),
               Flags     => VRING_DESC_F_WRITE,
               Next_Idx  => 0);
            --  avail.ring[D] = D
            Mem_Write_16 (RX_Avail_Phys + 4 + Unsigned_64 (D * 2), Unsigned_16 (D));
            RX_Avail_Idx := RX_Avail_Idx + 1;
         end;
      end loop;

      Memory_Fence;
      Mem_Write_16 (RX_Avail_Phys + 2, RX_Avail_Idx);
      Memory_Fence;

      --  6. Set DRIVER_OK and notify Queue 0 that RX buffers are posted
      Out_8 (IO_Base + VIRTIO_PCI_STATUS,
             VIRTIO_STATUS_ACKNOWLEDGE or VIRTIO_STATUS_DRIVER or VIRTIO_STATUS_DRIVER_OK);
      Out_16 (IO_Base + VIRTIO_PCI_QUEUE_NOTIFY, 0);

      Dev_Ready := True;
      Success   := True;
   end Init_VirtIO_Net;

   procedure Poll_Receive_Frame
     (Frame_Out : out Byte_Array;
      Frame_Len : out Natural;
      Received  : out Boolean)
   is
      Used_Idx : Unsigned_16;
   begin
      Frame_Out := (others => 0);
      Frame_Len := 0;
      Received  := False;

      if not Dev_Ready then
         return;
      end if;

      Memory_Fence;
      Used_Idx := Mem_Read_16 (RX_Used_Phys + 2);
      if Used_Idx = RX_Last_Used then
         return;
      end if;

      declare
         Slot_Off  : constant Unsigned_64 :=
           RX_Used_Phys + 4 + Unsigned_64 (Natural (RX_Last_Used) mod RX_Q_Size) * 8;
         Desc_ID   : constant Natural     :=
           Natural (Mem_Read_32 (Slot_Off)) mod Num_RX_Buffers;
         Total_Len : constant Natural     :=
           Natural (Mem_Read_32 (Slot_Off + 4));
      begin
         if Total_Len > VirtIO_Net_Hdr_Bytes then
            declare
               Eth_Len  : constant Natural := Total_Len - VirtIO_Net_Hdr_Bytes;
               Copy_Len : constant Natural :=
                 (if Eth_Len > Frame_Out'Length then Frame_Out'Length else Eth_Len);
            begin
               for I in 0 .. Copy_Len - 1 loop
                  Frame_Out (Frame_Out'First + I) :=
                    RX_Buffers (Desc_ID) (VirtIO_Net_Hdr_Bytes + 1 + I);
               end loop;
               --  Securely zeroize recycled DMA buffer before reposting (Section 13!)
               for I in 1 .. VirtIO_Net_Hdr_Bytes + Copy_Len loop
                  RX_Buffers (Desc_ID) (I) := 0;
               end loop;
               Frame_Len := Copy_Len;
               Received  := True;
            end;
         end if;

         RX_Last_Used := RX_Last_Used + 1;

         --  Repost descriptor to RX Avail ring
         declare
            Avail_Slot : constant Natural := Natural (RX_Avail_Idx) mod RX_Q_Size;
         begin
            Mem_Write_16
              (RX_Avail_Phys + 4 + Unsigned_64 (Avail_Slot * 2),
               Unsigned_16 (Desc_ID));
            Memory_Fence;
            RX_Avail_Idx := RX_Avail_Idx + 1;
            Mem_Write_16 (RX_Avail_Phys + 2, RX_Avail_Idx);
            Memory_Fence;
            Out_16 (Dev_IO_Base + VIRTIO_PCI_QUEUE_NOTIFY, 0);
         end;
      end;
   end Poll_Receive_Frame;

   procedure Transmit_Frame
     (Frame_In  : Byte_Array;
      Frame_Len : Positive;
      Sent_OK   : out Boolean)
   is
      Total_DMA_Len : Natural;
      Buf_Phys      : Unsigned_64;
      Avail_Slot    : Natural;
   begin
      Sent_OK := False;
      if not Dev_Ready or else Frame_Len > Max_Eth_Frame_Size or else Frame_Len > Frame_In'Length then
         return;
      end if;

      --  10-byte zeroed virtio_net_hdr + Ethernet frame
      for I in 1 .. VirtIO_Net_Hdr_Bytes loop
         TX_Buffer (I) := 0;
      end loop;
      for I in 0 .. Frame_Len - 1 loop
         TX_Buffer (VirtIO_Net_Hdr_Bytes + 1 + I) := Frame_In (Frame_In'First + I);
      end loop;

      Total_DMA_Len := VirtIO_Net_Hdr_Bytes + Frame_Len;
      if Total_DMA_Len < VirtIO_Net_Hdr_Bytes + 60 then
         for Pad in Total_DMA_Len + 1 .. VirtIO_Net_Hdr_Bytes + 60 loop
            TX_Buffer (Pad) := 0;
         end loop;
         Total_DMA_Len := VirtIO_Net_Hdr_Bytes + 60;
      end if;

      Buf_Phys := Unsigned_64 (To_Integer (TX_Buffer'Address));
      Write_Descriptor
        (Ring_Base => TX_Base_Phys,
         Desc_Idx  => 0,
         Buf_Phys  => Buf_Phys,
         Buf_Len   => Unsigned_32 (Total_DMA_Len),
         Flags     => 0,
         Next_Idx  => 0);

      Avail_Slot := Natural (TX_Avail_Idx) mod TX_Q_Size;
      Mem_Write_16 (TX_Avail_Phys + 4 + Unsigned_64 (Avail_Slot * 2), 0);
      Memory_Fence;
      TX_Avail_Idx := TX_Avail_Idx + 1;
      Mem_Write_16 (TX_Avail_Phys + 2, TX_Avail_Idx);
      Memory_Fence;

      Out_16 (Dev_IO_Base + VIRTIO_PCI_QUEUE_NOTIFY, 1);

      --  Await DMA completion on TX Used Ring (bounded spin)
      for Spin in 1 .. 200_000 loop
         pragma Unreferenced (Spin);
         Memory_Fence;
         if Mem_Read_16 (TX_Used_Phys + 2) /= TX_Last_Used then
            TX_Last_Used := Mem_Read_16 (TX_Used_Phys + 2);
            Sent_OK      := True;
            exit;
         end if;
         CPU_Pause;
      end loop;

      --  Zeroize TX staging buffer after DMA completion (Section 13!)
      for I in 1 .. Total_DMA_Len loop
         TX_Buffer (I) := 0;
      end loop;
   end Transmit_Frame;

end NakedKV_VirtIO_Net;
