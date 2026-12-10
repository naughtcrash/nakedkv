------------------------------------------------------------------------------
--  NakedKV_RESP — Zero-Allocation Binary-Safe RESP2 Parser & Encoder       --
--  Implements Sections 3, 4, 12, 14, 27 (SPARK_Mode => On)                 --
--  Handles fragmented TCP streams, pipelined commands, and inline console. --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;    use Interfaces;
with NakedKV_Types; use NakedKV_Types;

package NakedKV_RESP is
   pragma Pure;

   Max_Args      : constant := 10;
   Max_Arg_Bytes : constant := Max_Val_Len; --  256 bytes per argument
   Max_Wire_Resp : constant := 1024;

   subtype Arg_Count_Type is Natural range 0 .. Max_Args;
   subtype Arg_Index_Type is Positive range 1 .. Max_Args;
   subtype Arg_Len_Type   is Natural range 0 .. Max_Arg_Bytes;
   subtype Arg_Buffer     is Byte_Array (1 .. Max_Arg_Bytes);

   subtype Resp_Len_Type  is Natural range 0 .. Max_Wire_Resp;
   subtype Resp_Buffer    is Byte_Array (1 .. Max_Wire_Resp);

   type Resp_Arg is record
      Bytes : Arg_Buffer   := (others => 0);
      Len   : Arg_Len_Type := 0;
   end record;

   type Resp_Arg_Array is array (Arg_Index_Type) of Resp_Arg;

   type Parsed_Command is record
      Argc : Arg_Count_Type := 0;
      Args : Resp_Arg_Array := (others => (others => <>));
   end record;

   type Parse_Status is
     (Parse_OK,
      Parse_Incomplete,
      Parse_Error_Syntax,
      Parse_Error_Too_Many_Args,
      Parse_Error_Arg_Too_Large);

   type Encoded_Response is record
      Bytes : Resp_Buffer   := (others => 0);
      Len   : Resp_Len_Type := 0;
   end record;

   --  Zeroize parsed command buffer (prevents credential/value residue in temp buffers!)
   procedure Zeroize_Command (Cmd : out Parsed_Command)
     with Post => Cmd.Argc = 0;

   --  Streaming RESP2 & Inline Command Parser:
   --    Buf'First .. Buf'Last is the currently buffered TCP/Serial input.
   --    On Parse_OK: Consumed in 1 .. Buf'Length (exact frame length consumed).
   --    On Parse_Incomplete: Consumed = 0 (wait for more bytes).
   procedure Parse_Next_Frame
     (Buf      : Byte_Array;
      Status   : out Parse_Status;
      Consumed : out Natural;
      Cmd      : out Parsed_Command)
     with Pre  => Buf'Length <= 16_384
                  and then (if Buf'Length > 0 then Buf'Last < Positive'Last - 16_384),
          Post => (if Status = Parse_OK then
                     Consumed in 1 .. Buf'Length
                     and then Cmd.Argc in 1 .. Max_Args
                   elsif Status = Parse_Incomplete then
                     Consumed = 0);

   --  Case-insensitive ASCII command verb comparison (e.g., "SET", "GET", "PING")
   function Arg_Equals_Upper
     (Arg  : Resp_Arg;
      Word : String) return Boolean
     with Pre => Word'Length in 1 .. 32;

   --  RESP2 Wire Encoders
   procedure Encode_Simple_String
     (Msg  : String;
      Resp : out Encoded_Response)
     with Pre  => Msg'Length <= 120,
          Post => Resp.Len = Msg'Length + 3;

   procedure Encode_Error
     (Err_Msg : String;
      Resp    : out Encoded_Response)
     with Pre  => Err_Msg'Length <= 120,
          Post => Resp.Len = Err_Msg'Length + 3;

   procedure Encode_Integer
     (Num  : Integer_64;
      Resp : out Encoded_Response)
     with Post => Resp.Len in 4 .. 23;

   procedure Encode_Null_Bulk (Resp : out Encoded_Response)
     with Post => Resp.Len = 5;

   --  Protocol-aware Null encoder: "$-1\r\n" (RESP2) vs "_\r\n" (RESP3)
   procedure Encode_Null
     (Proto : Resp_Proto_Ver;
      Resp  : out Encoded_Response)
     with Post => Resp.Len in 3 .. 5;

   --  Protocol-aware Boolean encoder: ":1\r\n"/":0\r\n" (RESP2) vs "#t\r\n"/"#f\r\n" (RESP3)
   procedure Encode_Boolean
     (Proto : Resp_Proto_Ver;
      Val   : Boolean;
      Resp  : out Encoded_Response)
     with Post => Resp.Len = 4;

   --  HELLO 2 (RESP2 Array) & HELLO 3 (RESP3 Typed Map "%4\r\n...") Handshake Replies
   procedure Encode_Hello_Handshake
     (Proto : Resp_Proto_Ver;
      Resp  : out Encoded_Response)
     with Post => Resp.Len in 10 .. Max_Wire_Resp;

   --  Multibulk / RESP Array Builders (*<Count>\r\n + element concatenation)
   procedure Begin_Array_Header
     (Count : Natural;
      Resp  : out Encoded_Response)
     with Pre  => Count <= 99,
          Post => Resp.Len in 4 .. 5;

   procedure Append_Response_Slice
     (Dest     : in out Encoded_Response;
      Item     : Encoded_Response;
      Overflow : out Boolean)
     with Pre  => Dest.Len in 1 .. Max_Wire_Resp
                  and then Item.Len in 1 .. Max_Wire_Resp,
          Post => Dest.Len in 1 .. Max_Wire_Resp;

   procedure Encode_Bulk_Value
     (Val  : Value_Type;
      Resp : out Encoded_Response)
     with Post => Resp.Len in 6 .. Max_Wire_Resp;

   procedure Encode_Bulk_Bytes
     (Data : Byte_Array;
      Resp : out Encoded_Response)
     with Pre  => Data'Length <= Max_Val_Len,
          Post => Resp.Len in 6 .. Max_Wire_Resp;

end NakedKV_RESP;
