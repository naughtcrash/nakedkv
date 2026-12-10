pragma SPARK_Mode (On);

package body NakedKV_PubSub is

   procedure Init_PubSub_Bus (Bus : in out PubSub_Bus) is
   begin
      for I in PubSub_Index loop
         pragma Loop_Invariant
           (for all J in PubSub_Index'First .. I =>
              (if J < I then Sub_Is_Zeroized_Free (Bus.Subs (J))));
         Bus.Subs (I) := Zero_Subscription;
      end loop;
   end Init_PubSub_Bus;

   function Count_Conn_Subs
     (Bus     : PubSub_Bus;
      Tenant  : Tenant_ID;
      Conn_ID : Natural) return Natural
     with Post => Count_Conn_Subs'Result <= Max_PubSub_Slots
   is
      Cnt : Natural := 0;
   begin
      for I in PubSub_Index loop
         pragma Loop_Invariant (Cnt <= I - 1);
         if Bus.Subs (I).Active
           and then Bus.Subs (I).Tenant = Tenant
           and then Bus.Subs (I).Conn_ID = Conn_ID
         then
            Cnt := Cnt + 1;
         end if;
      end loop;
      return Cnt;
   end Count_Conn_Subs;

   procedure PubSub_Subscribe
     (Bus        : in out PubSub_Bus;
      Tenant     : Tenant_ID;
      Conn_ID    : Natural;
      Channel    : Key_Type;
      Active_Cnt : out Natural;
      Success    : out Boolean)
   is
      Free_Slot : Natural := 0;
   begin
      for I in PubSub_Index loop
         pragma Loop_Invariant
           (Free_Slot < I
            and then (if Free_Slot /= 0 then
                        Free_Slot in PubSub_Index
                        and then not Bus.Subs (Free_Slot).Active));
         if Bus.Subs (I).Active
           and then Bus.Subs (I).Tenant = Tenant
           and then Bus.Subs (I).Conn_ID = Conn_ID
           and then Keys_Equal (Bus.Subs (I).Channel, Channel)
         then
            Active_Cnt := Count_Conn_Subs (Bus, Tenant, Conn_ID);
            Success    := True;
            return;
         elsif not Bus.Subs (I).Active and then Free_Slot = 0 then
            Free_Slot := I;
         end if;
      end loop;

      if Free_Slot = 0 then
         Active_Cnt := Count_Conn_Subs (Bus, Tenant, Conn_ID);
         Success    := False;
         return;
      end if;

      Bus.Subs (Free_Slot) :=
        (Active  => True,
         Tenant  => Tenant,
         Conn_ID => Conn_ID,
         Channel => Channel,
         Has_Msg => False,
         Msg     => Empty_Value);
      Active_Cnt := Count_Conn_Subs (Bus, Tenant, Conn_ID);
      Success    := True;
   end PubSub_Subscribe;

   procedure PubSub_Unsubscribe
     (Bus        : in out PubSub_Bus;
      Tenant     : Tenant_ID;
      Conn_ID    : Natural;
      Channel    : Key_Type;
      Active_Cnt : out Natural)
   is
      Old_Subs : constant Subscription_Array := Bus.Subs with Ghost;
   begin
      for I in PubSub_Index loop
         pragma Loop_Invariant
           (PubSub_Well_Formed (Bus)
            and then (for all J in PubSub_Index =>
                        (if Old_Subs (J).Tenant /= Tenant
                         then Bus.Subs (J) = Old_Subs (J))));
         if Bus.Subs (I).Active
           and then Bus.Subs (I).Tenant = Tenant
           and then Bus.Subs (I).Conn_ID = Conn_ID
           and then Keys_Equal (Bus.Subs (I).Channel, Channel)
         then
            Bus.Subs (I) := Zero_Subscription;
         end if;
      end loop;
      Active_Cnt := Count_Conn_Subs (Bus, Tenant, Conn_ID);
   end PubSub_Unsubscribe;

   procedure PubSub_Publish
     (Bus           : in out PubSub_Bus;
      Sender_Tenant : Tenant_ID;
      Channel       : Key_Type;
      Payload       : Value_Type;
      Delivered_Cnt : out Natural)
   is
      Old_Subs : constant Subscription_Array := Bus.Subs with Ghost;
   begin
      Delivered_Cnt := 0;
      for I in PubSub_Index loop
         pragma Loop_Invariant
           (PubSub_Well_Formed (Bus)
            and then Delivered_Cnt <= I - 1
            and then (for all J in PubSub_Index =>
                        (if Old_Subs (J).Tenant /= Sender_Tenant
                         then Bus.Subs (J) = Old_Subs (J))));
         if Bus.Subs (I).Active
           and then Bus.Subs (I).Tenant = Sender_Tenant
           and then Keys_Equal (Bus.Subs (I).Channel, Channel)
         then
            Bus.Subs (I).Has_Msg := True;
            Bus.Subs (I).Msg     := Payload;
            Delivered_Cnt        := Delivered_Cnt + 1;
         end if;
      end loop;
   end PubSub_Publish;

   procedure PubSub_Poll_Message
     (Bus         : in out PubSub_Bus;
      Tenant      : Tenant_ID;
      Conn_ID     : Natural;
      Has_Msg     : out Boolean;
      Channel_Out : out Key_Type;
      Msg_Out     : out Value_Type)
   is
      Old_Subs : constant Subscription_Array := Bus.Subs with Ghost;
   begin
      Has_Msg     := False;
      Channel_Out := Zero_Key_Record;
      Msg_Out     := Empty_Value;

      for I in PubSub_Index loop
         pragma Loop_Invariant
           (PubSub_Well_Formed (Bus)
            and then Bus.Subs = Old_Subs);
         if Bus.Subs (I).Active
           and then Bus.Subs (I).Tenant = Tenant
           and then Bus.Subs (I).Conn_ID = Conn_ID
           and then Bus.Subs (I).Has_Msg
         then
            Has_Msg              := True;
            Channel_Out          := Bus.Subs (I).Channel;
            Msg_Out              := Bus.Subs (I).Msg;
            Bus.Subs (I).Has_Msg := False;
            Bus.Subs (I).Msg     := Empty_Value;
            return;
         end if;
      end loop;
   end PubSub_Poll_Message;

   procedure PubSub_Purge_Tenant
     (Bus    : in out PubSub_Bus;
      Tenant : Tenant_ID)
   is
      Old_Subs : constant Subscription_Array := Bus.Subs with Ghost;
   begin
      for I in PubSub_Index loop
         pragma Loop_Invariant
           (PubSub_Well_Formed (Bus)
            and then (for all J in PubSub_Index'First .. I =>
                        (if J < I then
                           not (Bus.Subs (J).Active
                                and then Bus.Subs (J).Tenant = Tenant)))
            and then (for all J in PubSub_Index =>
                        (if Old_Subs (J).Tenant /= Tenant
                         then Bus.Subs (J) = Old_Subs (J))));
         if Bus.Subs (I).Active and then Bus.Subs (I).Tenant = Tenant then
            Bus.Subs (I) := Zero_Subscription;
         end if;
      end loop;
   end PubSub_Purge_Tenant;

end NakedKV_PubSub;
