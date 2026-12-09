pragma SPARK_Mode (On);

package body NakedKV_Memory is

   procedure Init_Frame_Allocator
     (Alloc          : out Physical_Frame_Allocator;
      Detected_Bytes : Unsigned_64)
   is
      Raw_Pages : constant Unsigned_64 := Detected_Bytes / Page_Size_Bytes;
      Cap_Pages : constant Natural :=
        (if Raw_Pages > Unsigned_64 (Max_Managed_Pages)
         then Max_Managed_Pages
         else Natural (Raw_Pages));
   begin
      Alloc.Frames             := (others => (State => Page_Reserved_Hardware, Owner => No_Tenant));
      Alloc.Total_Usable_Pages := 0;
      Alloc.Free_Pages         := 0;

      if Cap_Pages > Reserved_Boot_Pages then
         for P in Reserved_Boot_Pages + 1 .. Cap_Pages loop
            pragma Loop_Invariant
              (Alloc.Free_Pages = P - (Reserved_Boot_Pages + 1)
               and then Alloc.Total_Usable_Pages = Alloc.Free_Pages
               and then (for all J in 1 .. Reserved_Boot_Pages =>
                           Alloc.Frames (J).State = Page_Reserved_Hardware
                           and then Alloc.Frames (J).Owner = No_Tenant)
               and then (for all J in Page_Frame_ID =>
                           Alloc.Frames (J).Owner = No_Tenant
                           and then Alloc.Frames (J).State /= Page_Allocated_Tenant));
            Alloc.Frames (P)         := (State => Page_Free_Zeroized, Owner => No_Tenant);
            Alloc.Total_Usable_Pages := Alloc.Total_Usable_Pages + 1;
            Alloc.Free_Pages         := Alloc.Free_Pages + 1;
         end loop;
      end if;
   end Init_Frame_Allocator;

   procedure Allocate_DMA_Page
     (Alloc : in out Physical_Frame_Allocator;
      Page  : out Opt_Page_Frame)
   is
   begin
      Page := 0;
      if Alloc.Free_Pages = 0 then
         return;
      end if;

      for P in Page_Frame_ID loop
         if Alloc.Frames (P).State = Page_Free_Zeroized then
            Alloc.Frames (P) := (State => Page_Allocated_DMA, Owner => No_Tenant);
            Alloc.Free_Pages := Alloc.Free_Pages - 1;
            Page             := P;
            return;
         end if;
      end loop;
   end Allocate_DMA_Page;

   procedure Allocate_Tenant_Page
     (Alloc  : in out Physical_Frame_Allocator;
      Tenant : Tenant_ID;
      Page   : out Opt_Page_Frame)
   is
   begin
      Page := 0;
      if Alloc.Free_Pages = 0 then
         return;
      end if;

      for P in Page_Frame_ID loop
         if Alloc.Frames (P).State = Page_Free_Zeroized then
            Alloc.Frames (P) := (State => Page_Allocated_Tenant, Owner => Tenant);
            Alloc.Free_Pages := Alloc.Free_Pages - 1;
            Page             := P;
            return;
         end if;
      end loop;
   end Allocate_Tenant_Page;

   procedure Free_Tenant_Page_Zeroized
     (Alloc       : in out Physical_Frame_Allocator;
      Tenant      : Tenant_ID;
      Page        : Page_Frame_ID;
      Buffer_Zero : out Val_Buffer;
      Success     : out Boolean)
   is
   begin
      Buffer_Zero := (others => 0);

      if Alloc.Frames (Page).State /= Page_Allocated_Tenant
        or else Alloc.Frames (Page).Owner /= Tenant
        or else Alloc.Free_Pages >= Alloc.Total_Usable_Pages
      then
         Success := False;
         return;
      end if;

      Alloc.Frames (Page) := (State => Page_Free_Zeroized, Owner => No_Tenant);
      Alloc.Free_Pages    := Alloc.Free_Pages + 1;
      Success             := True;
   end Free_Tenant_Page_Zeroized;

end NakedKV_Memory;
