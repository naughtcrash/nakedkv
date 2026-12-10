------------------------------------------------------------------------------
--  NakedKV_PubSub — Formally Verified Tenant-Isolated Publish / Subscribe  --
--  Implements Section 12 & Section 19 (SPARK_Mode => On)                   --
--    * Channel identity is strictly (Tenant_ID, Channel_Key).              --
--    * Formally proves Cross-Tenant Pub/Sub Non-Interference:              --
--      Publishing as Tenant A never delivers to or modifies Tenant B!      --
--    * Zeroizes queued payload mailboxes immediately on poll or purge.     --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with NakedKV_Types; use NakedKV_Types;

package NakedKV_PubSub is
   pragma Pure;

   Max_PubSub_Slots : constant := 32;
   subtype PubSub_Index is Positive range 1 .. Max_PubSub_Slots;

   type Subscription_Entry is record
      Active  : Boolean       := False;
      Tenant  : Opt_Tenant_ID := No_Tenant;
      Conn_ID : Natural       := 0;
      Channel : Key_Type      := Zero_Key_Record;
      Has_Msg : Boolean       := False;
      Msg     : Value_Type    := Empty_Value;
   end record;

   Zero_Subscription : constant Subscription_Entry :=
     (Active  => False,
      Tenant  => No_Tenant,
      Conn_ID => 0,
      Channel => (Bytes => (others => 0), Len => 1),
      Has_Msg => False,
      Msg     => (Bytes => (others => 0), Len => 0));

   type Subscription_Array is array (PubSub_Index) of Subscription_Entry;

   type PubSub_Bus is record
      Subs : Subscription_Array := (others => Zero_Subscription);
   end record;

   function Sub_Is_Zeroized_Free (S : Subscription_Entry) return Boolean is
     (not S.Active
      and then S.Tenant = No_Tenant
      and then S.Conn_ID = 0
      and then not S.Has_Msg
      and then Is_Zero_Key_Bytes (S.Channel.Bytes)
      and then Is_Zero_Val_Bytes (S.Msg.Bytes));

   function PubSub_Well_Formed (Bus : PubSub_Bus) return Boolean is
     (for all I in PubSub_Index =>
        (if Bus.Subs (I).Active then
           Bus.Subs (I).Tenant in Tenant_ID
           and then Is_Canonical_Key (Bus.Subs (I).Channel)
           and then Is_Canonical_Value (Bus.Subs (I).Msg)
         else
           Sub_Is_Zeroized_Free (Bus.Subs (I))));

   procedure Init_PubSub_Bus (Bus : in out PubSub_Bus)
     with Post => PubSub_Well_Formed (Bus);

   procedure PubSub_Subscribe
     (Bus        : in out PubSub_Bus;
      Tenant     : Tenant_ID;
      Conn_ID    : Natural;
      Channel    : Key_Type;
      Active_Cnt : out Natural;
      Success    : out Boolean)
     with Pre  => PubSub_Well_Formed (Bus)
                  and then Is_Canonical_Key (Channel),
          Post => PubSub_Well_Formed (Bus)
                  and then Active_Cnt <= Max_PubSub_Slots
                  and then (for all I in PubSub_Index =>
                              (if Bus'Old.Subs (I).Active
                                   and then Bus'Old.Subs (I).Tenant /= Tenant
                               then Bus.Subs (I) = Bus'Old.Subs (I)));

   procedure PubSub_Unsubscribe
     (Bus        : in out PubSub_Bus;
      Tenant     : Tenant_ID;
      Conn_ID    : Natural;
      Channel    : Key_Type;
      Active_Cnt : out Natural)
     with Pre  => PubSub_Well_Formed (Bus),
          Post => PubSub_Well_Formed (Bus)
                  and then Active_Cnt <= Max_PubSub_Slots
                  and then (for all I in PubSub_Index =>
                              (if Bus'Old.Subs (I).Tenant /= Tenant
                               then Bus.Subs (I) = Bus'Old.Subs (I)));

   --  Cross-Tenant Pub/Sub Non-Interference Theorem in Postcondition:
   --    Every subscription with Tenant /= Sender_Tenant is provably UNCHANGED!
   procedure PubSub_Publish
     (Bus           : in out PubSub_Bus;
      Sender_Tenant : Tenant_ID;
      Channel       : Key_Type;
      Payload       : Value_Type;
      Delivered_Cnt : out Natural)
     with Pre  => PubSub_Well_Formed (Bus)
                  and then Is_Canonical_Key (Channel)
                  and then Is_Canonical_Value (Payload),
          Post => PubSub_Well_Formed (Bus)
                  and then Delivered_Cnt <= Max_PubSub_Slots
                  and then (for all I in PubSub_Index =>
                              (if Bus'Old.Subs (I).Tenant /= Sender_Tenant
                               then Bus.Subs (I) = Bus'Old.Subs (I)));

   procedure PubSub_Poll_Message
     (Bus         : in out PubSub_Bus;
      Tenant      : Tenant_ID;
      Conn_ID     : Natural;
      Has_Msg     : out Boolean;
      Channel_Out : out Key_Type;
      Msg_Out     : out Value_Type)
     with Pre  => PubSub_Well_Formed (Bus),
          Post => PubSub_Well_Formed (Bus)
                  and then Is_Canonical_Key (Channel_Out)
                  and then Is_Canonical_Value (Msg_Out)
                  and then (for all I in PubSub_Index =>
                              (if Bus'Old.Subs (I).Tenant /= Tenant
                               then Bus.Subs (I) = Bus'Old.Subs (I)));

   procedure PubSub_Purge_Tenant
     (Bus    : in out PubSub_Bus;
      Tenant : Tenant_ID)
     with Pre  => PubSub_Well_Formed (Bus),
          Post => PubSub_Well_Formed (Bus)
                  and then (for all I in PubSub_Index =>
                              not (Bus.Subs (I).Active
                                   and then Bus.Subs (I).Tenant = Tenant))
                  and then (for all I in PubSub_Index =>
                              (if Bus'Old.Subs (I).Tenant /= Tenant
                               then Bus.Subs (I) = Bus'Old.Subs (I)));

end NakedKV_PubSub;
