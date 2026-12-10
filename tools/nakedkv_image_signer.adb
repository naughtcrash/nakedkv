------------------------------------------------------------------------------
--  NakedKV_Image_Signer — Ed25519 + SHA-256 Appliance Boot Image Signer    --
--  Implements Sections 5, 17, and 21 (Signed Appliance Images & Updates).  --
--  Usage:                                                                  --
--    nakedkv_image_signer <elf_path> <build_seq> <out_manifest_hex_path>   --
------------------------------------------------------------------------------
with Ada.Command_Line;       use Ada.Command_Line;
with Ada.Direct_IO;
with Ada.Directories;
with Ada.Text_IO;            use Ada.Text_IO;
with Interfaces;             use Interfaces;
with NakedKV_Types;          use NakedKV_Types;
with NakedKV_Crypto;         use NakedKV_Crypto;

procedure NakedKV_Image_Signer is

   Bootstrap_Provider_Seed : constant Bytes_32_Array :=
     (16#50#, 16#72#, 16#6F#, 16#76#, 16#69#, 16#64#, 16#65#, 16#72#,
      16#2D#, 16#45#, 16#64#, 16#32#, 16#35#, 16#35#, 16#31#, 16#39#,
      16#2D#, 16#52#, 16#6F#, 16#6F#, 16#74#, 16#2D#, 16#4B#, 16#65#,
      16#79#, 16#2D#, 16#32#, 16#30#, 16#32#, 16#36#, 16#21#, 16#01#);

   package Byte_IO is new Ada.Direct_IO (Byte);

   function To_Hex (Data : Byte_Array) return String is
      Hex : constant String (1 .. 16) := "0123456789abcdef";
      Res : String (1 .. Data'Length * 2);
   begin
      for I in 0 .. Data'Length - 1 loop
         declare
            B : constant Natural := Natural (Data (Data'First + I));
         begin
            Res (I * 2 + 1) := Hex (B / 16 + 1);
            Res (I * 2 + 2) := Hex ((B mod 16) + 1);
         end;
      end loop;
      return Res;
   end To_Hex;

begin
   if Argument_Count /= 3 then
      Put_Line (Standard_Error,
                "Usage: nakedkv_image_signer <elf_path> <build_seq> <out_manifest_hex_path>");
      Set_Exit_Status (Failure);
      return;
   end if;

   declare
      Elf_Path  : constant String      := Argument (1);
      Build_Seq : constant Unsigned_64 := Unsigned_64'Value (Argument (2));
      Out_Path  : constant String      := Argument (3);
      File_Size : constant Natural     := Natural (Ada.Directories.Size (Elf_Path));
   begin
      if File_Size not in 1 .. 1_048_576 then
         Put_Line (Standard_Error, "ERROR: ELF image size out of 1..1048576 byte bounds");
         Set_Exit_Status (Failure);
         return;
      end if;

      declare
         Img_Buf  : Byte_Array (1 .. File_Size) := (others => 0);
         F_In     : Byte_IO.File_Type;
         Digest   : Bytes_32_Array;
         Manifest : Bytes_104_Array;
         F_Out    : Ada.Text_IO.File_Type;
      begin
         Byte_IO.Open (F_In, Byte_IO.In_File, Elf_Path);
         for I in 1 .. File_Size loop
            Byte_IO.Read (F_In, Img_Buf (I));
         end loop;
         Byte_IO.Close (F_In);

         Compute_SHA256 (Img_Buf, Digest);
         Sign_Software_Update_Manifest
           (Provider_Seed => Bootstrap_Provider_Seed,
            Build_Seq     => Build_Seq,
            Image_SHA256  => Digest,
            Manifest_Out  => Manifest);

         Create (F_Out, Out_File, Out_Path);
         Put_Line (F_Out, To_Hex (Manifest));
         Close (F_Out);

         Put_Line ("[SIGN] Signed " & Elf_Path & " (" &
                   Natural'Image (File_Size) & " bytes, seq=" &
                   Unsigned_64'Image (Build_Seq) & ") -> SHA256=" &
                   To_Hex (Digest));
      end;
   end;
end NakedKV_Image_Signer;
