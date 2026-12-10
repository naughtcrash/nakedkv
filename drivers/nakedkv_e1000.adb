with System;
with System.Storage_Elements; use System.Storage_Elements;
with NakedKV_X86_IO;          use NakedKV_X86_IO;

package body NakedKV_E1000 is

   --  Intel 8254x MMIO Register Offsets
   REG_CTRL   : constant Unsigned_64 := 16#0000#;
   REG_EERD   : constant Unsigned_64 := 16#0014#;
   REG_ICR    : constant Unsigned_64 := 16#00C0#;
   REG_ITR    : constant Unsigned_64 := 16#00C4#;
   REG_IMC    : constant Unsigned_64 := 16#00D8#;
   REG_RCTL   : constant Unsigned_64 := 16#0100#;
   REG_TCTL   : constant Unsigned_64 := 16#0400#;
   REG_TIPG   : constant Unsigned_64 := 16#0410#;
   REG_RDBAL  : constant Unsigned_64 := 16#2800#;
   REG_RDBAH  : constant Unsigned_64 := 16#2804#;
   REG_RDLEN  : constant Unsigned_64 := 16#2808#;
   REG_RDH    : constant Unsigned_64 := 16#2810#;
   REG_RDT    : constant Unsigned_64 := 16#2818#;
   REG_TDBAL  : constant Unsigned_64 := 16#3800#;
   REG_TDBAH  : constant Unsigned_64 := 16#3804#;
   REG_TDLEN  : constant Unsigned_64 := 16#3808#;
   REG_TDH    : constant Unsigned_64 := 16#3810#;
   REG_TDT    : constant Unsigned_64 := 16#3818#;
   REG_MTA    : constant Unsigned_64 := 16#5200#;
   REG_RAL0   : constant Unsigned_64 := 16#5400#;
   REG_RAH0   : constant Unsigned_64 := 16#5404#;

   --  Control & Descriptor Bitmasks
   CTRL_SLU       : constant Unsigned_32 := 16#0000_0040#; --  Set Link Up
   CTRL_ASDE      : constant Unsigned_32 := 16#0000_0020#; --  Auto-Speed Detection
   CTRL_RST       : constant Unsigned_32 := 16#0400_0000#; --  Device Reset

   RCTL_EN        : constant Unsigned_32 := 16#0000_0002#;
   RCTL_SBP       : constant Unsigned_32 := 16#0000_0004#;
   RCTL_UPE       : constant Unsigned_32 := 16#0000_0008#;
   RCTL_MPE       : constant Unsigned_32 := 16#0000_0010#;
   RCTL_BAM       : constant Unsigned_32 := 16#0000_8000#; --  Broadcast Accept
   RCTL_SECRC     : constant Unsigned_32 := 16#0400_0000#; --  Strip Ethernet CRC

   TCTL_EN        : constant Unsigned_32 := 16#0000_0002#;
   TCTL_PSP       : constant Unsigned_32 := 16#0000_0008#; --  Pad Short Packets
   TCTL_CT_15     : constant Unsigned_32 := 16#0000_00F0#;
   TCTL_COLD_FULL : constant Unsigned_32 := 16#0004_0000#;

   TX_CMD_EOP     : constant Unsigned_8  := 16#01#;
   TX_CMD_IFCS    : constant Unsigned_8  := 16#02#;
   TX_CMD_RS      : constant Unsigned_8  := 16#08#;
   DESC_STAT_DD   : constant Unsigned_8  := 16#01#;

   Num_Desc : constant := 32;
   subtype Desc_Index is Natural range 0 .. Num_Desc - 1;
   type Packet_Buf is array (1 .. 2048) of Byte
     with Volatile_Components;

   type E1000_RX_Desc is record
      Buffer_Addr : Unsigned_64 := 0;
      Length      : Unsigned_16 := 0;
      Checksum    : Unsigned_16 := 0;
      Status      : Unsigned_8  := 0;
      Errors      : Unsigned_8  := 0;
      Special     : Unsigned_16 := 0;
   end record
     with Size => 128;

   for E1000_RX_Desc use record
      Buffer_Addr at 0  range 0 .. 63;
      Length      at 8  range 0 .. 15;
      Checksum    at 10 range 0 .. 15;
      Status      at 12 range 0 .. 7;
      Errors      at 13 range 0 .. 7;
      Special     at 14 range 0 .. 15;
   end record;

   type E1000_TX_Desc is record
      Buffer_Addr : Unsigned_64 := 0;
      Length      : Unsigned_16 := 0;
      CSO         : Unsigned_8  := 0;
      CMD         : Unsigned_8  := 0;
      Status      : Unsigned_8  := 0;
      CSS         : Unsigned_8  := 0;
      Special     : Unsigned_16 := 0;
   end record
     with Size => 128;

   for E1000_TX_Desc use record
      Buffer_Addr at 0  range 0 .. 63;
      Length      at 8  range 0 .. 15;
      CSO         at 10 range 0 .. 7;
      CMD         at 11 range 0 .. 7;
      Status      at 12 range 0 .. 7;
      CSS         at 13 range 0 .. 7;
      Special     at 14 range 0 .. 15;
   end record;

   type RX_Ring_Array is array (Desc_Index) of aliased E1000_RX_Desc
     with Alignment => 16, Volatile_Components;
   type TX_Ring_Array is array (Desc_Index) of aliased E1000_TX_Desc
     with Alignment => 16, Volatile_Components;

   type DMA_Buf_Array is array (Desc_Index) of aliased Packet_Buf
     with Alignment => 16;

   Active_MMIO : Unsigned_64 := 0;
   Driver_Up   : Boolean     := False;
   RX_Ring     : aliased RX_Ring_Array;
   TX_Ring     : aliased TX_Ring_Array;
   RX_Bufs     : aliased DMA_Buf_Array;
   TX_Bufs     : aliased DMA_Buf_Array;
   RX_Cur      : Desc_Index  := 0;
   TX_Cur      : Desc_Index  := 0;

   function Phys_Of (A : System.Address) return Unsigned_64 is
   begin
      return Unsigned_64 (To_Integer (A));
   end Phys_Of;

   function Read_Reg (Off : Unsigned_64) return Unsigned_32 is
   begin
      return MMIO_Read_32 (Active_MMIO + Off);
   end Read_Reg;

   procedure Write_Reg (Off : Unsigned_64; Val : Unsigned_32) is
   begin
      MMIO_Write_32 (Active_MMIO + Off, Val);
   end Write_Reg;

   procedure Read_EEPROM_Word
     (Word_Addr : Unsigned_8;
      Word_Out  : out Unsigned_16;
      Ok        : out Boolean)
   is
      V : Unsigned_32;
   begin
      Word_Out := 0;
      Ok       := False;
      Write_Reg (REG_EERD, Shift_Left (Unsigned_32 (Word_Addr), 8) or 16#01#);
      for Poll in 1 .. 10_000 loop
         pragma Unreferenced (Poll);
         V := Read_Reg (REG_EERD);
         if (V and 16#10#) /= 0 then
            Word_Out := Unsigned_16 (Shift_Right (V, 16) and 16#FFFF#);
            Ok       := True;
            return;
         end if;
         CPU_Pause;
      end loop;
   end Read_EEPROM_Word;

   procedure Init_Intel_E1000
     (MMIO_Base : Unsigned_64;
      MAC_Out   : out MAC_Address;
      Success   : out Boolean)
   is
      Discard : Unsigned_32;
      RAL_Val : Unsigned_32;
      RAH_Val : Unsigned_32;
      W0, W1, W2 : Unsigned_16;
      Ok0, Ok1, Ok2 : Boolean;
      RX_Phys : Unsigned_64;
      TX_Phys : Unsigned_64;
   begin
      MAC_Out   := (others => 0);
      Success   := False;
      Driver_Up := False;

      if MMIO_Base = 0 or else MMIO_Base >= 16#1_0000_0000# then
         return;
      end if;

      Active_MMIO := MMIO_Base;

      --  1. Mask all interrupts & reset controller
      Write_Reg (REG_IMC, 16#FFFF_FFFF#);
      Write_Reg (REG_CTRL, Read_Reg (REG_CTRL) or CTRL_RST);
      for Spin in 1 .. 50_000 loop
         pragma Unreferenced (Spin);
         exit when (Read_Reg (REG_CTRL) and CTRL_RST) = 0;
         CPU_Pause;
      end loop;

      --  2. Disable interrupts, configure Interrupt Throttling Moderation (ITR),
      --     and force Link Up (SLU | ASDE)
      Write_Reg (REG_IMC, 16#FFFF_FFFF#);
      Discard := Read_Reg (REG_ICR);
      pragma Unreferenced (Discard);
      Write_Reg (REG_ITR, 250);
      Write_Reg (REG_CTRL, (Read_Reg (REG_CTRL) or CTRL_SLU or CTRL_ASDE));

      --  3. Discover 6-byte hardware MAC address via RAL0/RAH0 or EEPROM EERD
      RAL_Val := Read_Reg (REG_RAL0);
      RAH_Val := Read_Reg (REG_RAH0);
      if RAL_Val /= 0 or else (RAH_Val and 16#FFFF#) /= 0 then
         MAC_Out (1) := Byte (RAL_Val and 16#FF#);
         MAC_Out (2) := Byte (Shift_Right (RAL_Val, 8) and 16#FF#);
         MAC_Out (3) := Byte (Shift_Right (RAL_Val, 16) and 16#FF#);
         MAC_Out (4) := Byte (Shift_Right (RAL_Val, 24) and 16#FF#);
         MAC_Out (5) := Byte (RAH_Val and 16#FF#);
         MAC_Out (6) := Byte (Shift_Right (RAH_Val, 8) and 16#FF#);
      else
         Read_EEPROM_Word (0, W0, Ok0);
         Read_EEPROM_Word (1, W1, Ok1);
         Read_EEPROM_Word (2, W2, Ok2);
         if Ok0 and then Ok1 and then Ok2 then
            MAC_Out (1) := Byte (W0 and 16#FF#);
            MAC_Out (2) := Byte (Shift_Right (W0, 8) and 16#FF#);
            MAC_Out (3) := Byte (W1 and 16#FF#);
            MAC_Out (4) := Byte (Shift_Right (W1, 8) and 16#FF#);
            MAC_Out (5) := Byte (W2 and 16#FF#);
            MAC_Out (6) := Byte (Shift_Right (W2, 8) and 16#FF#);
         else
            MAC_Out := (16#52#, 16#54#, 16#00#, 16#12#, 16#34#, 16#57#);
         end if;
      end if;

      --  Program Receive Address 0 (RAL0 / RAH0 with Address Valid bit 31)
      Write_Reg
        (REG_RAL0,
         Unsigned_32 (MAC_Out (1))
         or Shift_Left (Unsigned_32 (MAC_Out (2)), 8)
         or Shift_Left (Unsigned_32 (MAC_Out (3)), 16)
         or Shift_Left (Unsigned_32 (MAC_Out (4)), 24));
      Write_Reg
        (REG_RAH0,
         16#8000_0000#
         or Unsigned_32 (MAC_Out (5))
         or Shift_Left (Unsigned_32 (MAC_Out (6)), 8));

      --  Clear Multicast Table Array (128 dwords)
      for M in Unsigned_64 range 0 .. 127 loop
         Write_Reg (REG_MTA + M * 4, 0);
      end loop;

      --  4. Initialize 32-Descriptor RX DMA Ring
      for I in Desc_Index loop
         RX_Bufs (I) := (others => 0);
         RX_Ring (I) :=
           (Buffer_Addr => Phys_Of (RX_Bufs (I)(1)'Address),
            Length      => 0,
            Checksum    => 0,
            Status      => 0,
            Errors      => 0,
            Special     => 0);
      end loop;
      RX_Cur  := 0;
      RX_Phys := Phys_Of (RX_Ring (0)'Address);
      Write_Reg (REG_RDBAL, Unsigned_32 (RX_Phys and 16#FFFF_FFFF#));
      Write_Reg (REG_RDBAH, Unsigned_32 (Shift_Right (RX_Phys, 32)));
      Write_Reg (REG_RDLEN, Unsigned_32 (Num_Desc * 16));
      Write_Reg (REG_RDH, 0);
      Write_Reg (REG_RDT, 0);
      Memory_Fence;
      Write_Reg
        (REG_RCTL,
         RCTL_EN or RCTL_SBP or RCTL_UPE or RCTL_MPE or RCTL_BAM or RCTL_SECRC);
      Memory_Fence;
      --  Advance RDT after RCTL.EN=1 so hardware/QEMU wakes RX DMA ring
      Write_Reg (REG_RDT, Unsigned_32 (Num_Desc - 1));

      --  5. Initialize 32-Descriptor TX DMA Ring
      for I in Desc_Index loop
         TX_Bufs (I) := (others => 0);
         TX_Ring (I) :=
           (Buffer_Addr => Phys_Of (TX_Bufs (I)(1)'Address),
            Length      => 0,
            CSO         => 0,
            CMD         => 0,
            Status      => DESC_STAT_DD,
            CSS         => 0,
            Special     => 0);
      end loop;
      TX_Cur  := 0;
      TX_Phys := Phys_Of (TX_Ring (0)'Address);
      Write_Reg (REG_TDBAL, Unsigned_32 (TX_Phys and 16#FFFF_FFFF#));
      Write_Reg (REG_TDBAH, Unsigned_32 (Shift_Right (TX_Phys, 32)));
      Write_Reg (REG_TDLEN, Unsigned_32 (Num_Desc * 16));
      Write_Reg (REG_TDH, 0);
      Write_Reg (REG_TDT, 0);
      Write_Reg (REG_TIPG, 16#0060_200A#);
      Write_Reg (REG_TCTL, TCTL_EN or TCTL_PSP or TCTL_CT_15 or TCTL_COLD_FULL);

      Memory_Fence;
      Driver_Up := True;
      Success   := True;
   end Init_Intel_E1000;

   procedure E1000_Poll_Receive_Frame
     (Frame_Out : out Byte_Array;
      Frame_Len : out Natural;
      Received  : out Boolean)
   is
      St  : Unsigned_8;
      Len : Natural;
      Old : Desc_Index;
   begin
      Frame_Out := (others => 0);
      Frame_Len := 0;
      Received  := False;

      if not Driver_Up then
         return;
      end if;

      Memory_Fence;
      St := RX_Ring (RX_Cur).Status;
      if (St and DESC_STAT_DD) = 0 then
         return;
      end if;

      Len := Natural (RX_Ring (RX_Cur).Length);
      if Len > Frame_Out'Length then
         Len := Frame_Out'Length;
      end if;
      if Len > Max_Eth_Frame_Size then
         Len := Max_Eth_Frame_Size;
      end if;

      if Len > 0 and then RX_Ring (RX_Cur).Errors = 0 then
         for I in 0 .. Len - 1 loop
            Frame_Out (Frame_Out'First + I) := RX_Bufs (RX_Cur)(1 + I);
         end loop;
         Frame_Len := Len;
         Received  := True;
      end if;

      --  Zeroize recycled RX DMA buffer & return descriptor to NIC hardware
      for I in 1 .. Len loop
         RX_Bufs (RX_Cur)(I) := 0;
      end loop;
      RX_Ring (RX_Cur).Status := 0;
      RX_Ring (RX_Cur).Errors := 0;
      Old    := RX_Cur;
      RX_Cur := (RX_Cur + 1) mod Num_Desc;
      Memory_Fence;
      Write_Reg (REG_RDT, Unsigned_32 (Old));
   end E1000_Poll_Receive_Frame;

   procedure E1000_Transmit_Frame
     (Frame_In  : Byte_Array;
      Frame_Len : Positive;
      Sent_OK   : out Boolean)
   is
      Actual_Len : Natural;
      Wire_Len   : Natural;
   begin
      Sent_OK := False;
      if not Driver_Up or else Frame_Len > Frame_In'Length then
         return;
      end if;

      Memory_Fence;
      if (TX_Ring (TX_Cur).Status and DESC_STAT_DD) = 0 then
         return;
      end if;

      Actual_Len := (if Frame_Len > Max_Eth_Frame_Size then Max_Eth_Frame_Size else Frame_Len);
      Wire_Len   := (if Actual_Len < 60 then 60 else Actual_Len);

      for I in 1 .. Wire_Len loop
         TX_Bufs (TX_Cur)(I) := 0;
      end loop;
      for I in 0 .. Actual_Len - 1 loop
         TX_Bufs (TX_Cur)(1 + I) := Frame_In (Frame_In'First + I);
      end loop;

      TX_Ring (TX_Cur).Length := Unsigned_16 (Wire_Len);
      TX_Ring (TX_Cur).CMD    := TX_CMD_EOP or TX_CMD_IFCS or TX_CMD_RS;
      TX_Ring (TX_Cur).Status := 0;
      Memory_Fence;

      TX_Cur := (TX_Cur + 1) mod Num_Desc;
      Write_Reg (REG_TDT, Unsigned_32 (TX_Cur));
      Sent_OK := True;
   end E1000_Transmit_Frame;

end NakedKV_E1000;
