------------------------------------------------------------------------------
--  NakedKV_Memory — Physical Page Frame & Verified Zeroized Buffer Pools   --
--  Implements Section 13 (No overlapping allocations, no double-free,      --
--  mandatory zeroization before cross-tenant reuse, bounded capacity).     --
------------------------------------------------------------------------------
pragma SPARK_Mode (On);

with Interfaces;    use Interfaces;
with NakedKV_Types; use NakedKV_Types;

package NakedKV_Memory is
   pragma Pure;

   Page_Size_Bytes : constant := 4096;

   --  Physical Page Frame Allocator Model (tracks up to 4096 x 4KiB = 16 MiB
   --  per arena block; extensible across NUMA arenas without dynamic heap).
   Max_Managed_Pages : constant := 4096;
   Reserved_Boot_Pages : constant := 512; --  First 2 MiB reserved for BIOS/DMA/Kernel

   subtype Page_Frame_ID is Natural range 1 .. Max_Managed_Pages;
   subtype Opt_Page_Frame is Natural range 0 .. Max_Managed_Pages;

   type Page_State is
     (Page_Reserved_Hardware,
      Page_Free_Zeroized,
      Page_Allocated_DMA,
      Page_Allocated_Tenant);

   type Page_Meta is record
      State : Page_State    := Page_Reserved_Hardware;
      Owner : Opt_Tenant_ID := No_Tenant;
   end record;

   type Page_Table_Meta is array (Page_Frame_ID) of Page_Meta;

   type Physical_Frame_Allocator is record
      Total_Usable_Pages : Natural         := 0;
      Free_Pages         : Natural         := 0;
      Frames             : Page_Table_Meta := (others => (others => <>));
   end record;

   function Allocator_Well_Formed (Alloc : Physical_Frame_Allocator) return Boolean is
     (Alloc.Free_Pages <= Max_Managed_Pages
      and then Alloc.Total_Usable_Pages <= Max_Managed_Pages
      and then Alloc.Free_Pages <= Alloc.Total_Usable_Pages
      and then (for all P in Page_Frame_ID =>
                  (if Alloc.Frames (P).State /= Page_Allocated_Tenant then
                     Alloc.Frames (P).Owner = No_Tenant)
                  and then (if Alloc.Frames (P).State = Page_Allocated_Tenant then
                              Alloc.Frames (P).Owner in Tenant_ID)));

   procedure Init_Frame_Allocator
     (Alloc          : out Physical_Frame_Allocator;
      Detected_Bytes : Unsigned_64)
     with Post => Allocator_Well_Formed (Alloc)
                  and then (for all P in 1 .. Reserved_Boot_Pages =>
                              Alloc.Frames (P).State = Page_Reserved_Hardware);

   procedure Allocate_DMA_Page
     (Alloc : in out Physical_Frame_Allocator;
      Page  : out Opt_Page_Frame)
     with Pre  => Allocator_Well_Formed (Alloc),
          Post => Allocator_Well_Formed (Alloc)
                  and then (if Page /= 0 then
                              Alloc'Old.Frames (Page).State = Page_Free_Zeroized
                              and then Alloc.Frames (Page).State = Page_Allocated_DMA
                              and then Alloc.Frames (Page).Owner = No_Tenant
                              and then (for all Other in Page_Frame_ID =>
                                          (if Other /= Page then
                                             Alloc.Frames (Other) = Alloc'Old.Frames (Other)))
                            else
                              Alloc = Alloc'Old);

   procedure Allocate_Tenant_Page
     (Alloc  : in out Physical_Frame_Allocator;
      Tenant : Tenant_ID;
      Page   : out Opt_Page_Frame)
     with Pre  => Allocator_Well_Formed (Alloc),
          Post => Allocator_Well_Formed (Alloc)
                  and then (if Page /= 0 then
                              Alloc'Old.Frames (Page).State = Page_Free_Zeroized
                              and then Alloc.Frames (Page).State = Page_Allocated_Tenant
                              and then Alloc.Frames (Page).Owner = Tenant
                              and then (for all Other in Page_Frame_ID =>
                                          (if Other /= Page then
                                             Alloc.Frames (Other) = Alloc'Old.Frames (Other)))
                            else
                              Alloc = Alloc'Old);

   --  Verified Free: rejects double-free and unauthorized cross-tenant free!
   procedure Free_Tenant_Page_Zeroized
     (Alloc       : in out Physical_Frame_Allocator;
      Tenant      : Tenant_ID;
      Page        : Page_Frame_ID;
      Buffer_Zero : out Val_Buffer;
      Success     : out Boolean)
     with Pre  => Allocator_Well_Formed (Alloc),
          Post => Allocator_Well_Formed (Alloc)
                  and then Is_Zero_Val_Bytes (Buffer_Zero)
                  and then (for all Other in Page_Frame_ID =>
                              (if Other /= Page then
                                 Alloc.Frames (Other) = Alloc'Old.Frames (Other)))
                  and then (if Success then
                              Alloc'Old.Frames (Page).State = Page_Allocated_Tenant
                              and then Alloc'Old.Frames (Page).Owner = Tenant
                              and then Alloc.Frames (Page).State = Page_Free_Zeroized
                              and then Alloc.Frames (Page).Owner = No_Tenant
                            else
                              Alloc = Alloc'Old);

end NakedKV_Memory;
