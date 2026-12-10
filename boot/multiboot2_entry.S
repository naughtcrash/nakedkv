/*============================================================================
 * NakedKV Bare-Metal x86-64 Multiboot2 Entry, W^X 4KiB + 2MiB Page Tables,
 * Stack Guard Pages, IDT Exception/IRQ Stubs, and SMP AP Trampoline (M2..M10)
 *============================================================================*/

.set MB2_MAGIC,        0xE85250D6
.set MB2_ARCH_I386,    0
.set MB2_HDR_LEN,      (mb2_header_end - mb2_header_start)
.set MB2_CHECKSUM,     -(MB2_MAGIC + MB2_ARCH_I386 + MB2_HDR_LEN)

.set AP_TRAMP_BASE,    0x8000
.set AP_MBOX_CR3,      0x7F00
.set AP_MBOX_RSP,      0x7F08
.set AP_MBOX_CORE_ID,  0x7F10
.set AP_MBOX_READY,    0x7F18
.set AP_MBOX_ENTRY,    0x7F20
.set AP_MBOX_EFER,     0x7F28

/*----------------------------------------------------------------------------
 * 1. Multiboot2 Header
 *----------------------------------------------------------------------------*/
.section .multiboot2, "a"
.align 8
mb2_header_start:
    .long MB2_MAGIC
    .long MB2_ARCH_I386
    .long MB2_HDR_LEN
    .long MB2_CHECKSUM

    /* End tag (type=0, flags=0, size=8) */
    .word 0
    .word 0
    .long 8
mb2_header_end:

/*----------------------------------------------------------------------------
 * 2. 32-Bit Protected-Mode Entry from Multiboot2 Bootloader
 *----------------------------------------------------------------------------*/
.section .boot.text, "ax"
.code32
.global _start
_start:
    cli
    cld

    movl %eax, mb2_boot_magic
    movl $0,   mb2_boot_magic + 4
    movl %ebx, mb2_boot_info_addr
    movl $0,   mb2_boot_info_addr + 4

    movl $bsp_stack_top, %esp

    /* Detect Hardware NX (Execute-Disable) Bit via CPUID 0x80000001 EDX[20] */
    movl $0x80000000, %eax
    cpuid
    xorl %esi, %esi                 /* %esi = NX high-dword PTE mask (0 or 0x80000000) */
    movl $0x00000100, %ebp          /* %ebp = EFER mask: LME (bit 8) */
    cmpl $0x80000001, %eax
    jb   .Lno_nx
    movl $0x80000001, %eax
    cpuid
    testl $(1 << 20), %edx
    jz   .Lno_nx
    movl $0x80000000, %esi          /* NX bit 63 in high 32-bit half of PTE/PDE */
    orl  $0x00000800, %ebp          /* EFER.NXE (bit 11) */
    movl $1, hw_nx_enabled
.Lno_nx:
    movl %ebp, ap_efer_mask_cached

    /* Zero 10 x 4KiB page-table pages (boot_pml4..boot_pd3 + boot_pt0..3 = 40960 B) */
    movl $boot_pml4, %edi
    xorl %eax, %eax
    movl $10240, %ecx
    rep stosl

    /* PML4[0] -> boot_pdpt (Present | RW = 0x03) */
    movl $boot_pdpt, %eax
    orl  $0x03, %eax
    movl %eax, boot_pml4

    /* PDPT[0..3] -> boot_pd0..3 (0 .. 4 GiB) */
    movl $boot_pd0, %eax
    orl  $0x03, %eax
    movl %eax, boot_pdpt + 0

    movl $boot_pd1, %eax
    orl  $0x03, %eax
    movl %eax, boot_pdpt + 8

    movl $boot_pd2, %eax
    orl  $0x03, %eax
    movl %eax, boot_pdpt + 16

    movl $boot_pd3, %eax
    orl  $0x03, %eax
    movl %eax, boot_pdpt + 24

    /* Fill 2048 x 2 MiB PDEs across boot_pd0..3 with NX enabled on data/MMIO */
    movl $boot_pd0, %edi
    xorl %ebx, %ebx
    xorl %ecx, %ecx
1:
    movl %ebx, %eax
    cmpl $1024, %ecx
    jb   2f
    orl  $0x9B, %eax                /* 2.0..4.0 GiB: Uncached PCI/APIC/IOMMU MMIO Huge Page */
    jmp  3f
2:
    orl  $0x83, %eax                /* 0..2.0 GiB: WB RAM Huge Page */
3:
    movl %eax, (%edi)
    movl %esi, 4(%edi)              /* Set NX bit 63 on all 2MiB data/MMIO regions! */
    addl $0x00200000, %ebx
    addl $8, %edi
    incl %ecx
    cmpl $2048, %ecx
    jb   1b

    /* Override PD0[0..3] (first 8 MiB: 0x0000_0000 .. 0x007F_FFFF) with
     * fine-grained 4 KiB Page Tables (boot_pt0..3) to enforce hardware W^X,
     * unmapped NULL page (0x0), and unmapped Stack Guard Pages!
     */
    movl $boot_pt0, %eax
    orl  $0x03, %eax
    movl %eax, boot_pd0 + 0
    movl $0,   boot_pd0 + 4

    movl $boot_pt1, %eax
    orl  $0x03, %eax
    movl %eax, boot_pd0 + 8
    movl $0,   boot_pd0 + 12

    movl $boot_pt2, %eax
    orl  $0x03, %eax
    movl %eax, boot_pd0 + 16
    movl $0,   boot_pd0 + 20

    movl $boot_pt3, %eax
    orl  $0x03, %eax
    movl %eax, boot_pd0 + 24
    movl $0,   boot_pd0 + 28

    /* Populate 2048 x 4 KiB PTEs in boot_pt0..3 (0 .. 8 MiB) */
    movl $boot_pt0, %edi
    xorl %ebx, %ebx                 /* Current physical page address */
    xorl %ecx, %ecx                 /* Page index 0 .. 2047 */
.Lpt_loop:
    /* 1. Page 0 (0x0000_0000): Unmapped NULL guard page! */
    testl %ebx, %ebx
    jz   .Lpte_unmapped

    /* 2. Hardware Stack Guard Pages: Unmapped! */
    cmpl $__bsp_guard_page, %ebx
    je   .Lpte_unmapped
    cmpl $__ap_guard_page, %ebx
    je   .Lpte_unmapped

    /* 3. AP Trampoline Page (0x0000_8000): RW=1, NX=0 during SMP boot */
    cmpl $0x00008000, %ebx
    je   .Lpte_rwx_tramp

    /* 4. Kernel Executable Text (__rx_start .. __rx_end): Read-Only + Exec (RW=0, NX=0)! */
    cmpl $__rx_start, %ebx
    jb   .Lpte_rw_nx
    cmpl $__rx_end, %ebx
    jb   .Lpte_ro_exec

    /* 5. Kernel Read-Only Data (__ro_start .. __ro_end): Read-Only + NX (RW=0, NX=1)! */
    cmpl $__ro_start, %ebx
    jb   .Lpte_rw_nx
    cmpl $__ro_end, %ebx
    jb   .Lpte_ro_nx

.Lpte_rw_nx:
    /* Data / BSS / Stacks / Low BIOS RAM: Present | RW=1 | NX=1 */
    movl %ebx, %eax
    orl  $0x03, %eax
    movl %eax, (%edi)
    movl %esi, 4(%edi)
    jmp  .Lpte_next

.Lpte_ro_exec:
    /* Code (.boot + .text): Present | RW=0 | NX=0 (Enforced by CR0.WP=1!) */
    movl %ebx, %eax
    orl  $0x01, %eax
    movl %eax, (%edi)
    movl $0,   4(%edi)
    jmp  .Lpte_next

.Lpte_ro_nx:
    /* Constants (.rodata): Present | RW=0 | NX=1 */
    movl %ebx, %eax
    orl  $0x01, %eax
    movl %eax, (%edi)
    movl %esi, 4(%edi)
    jmp  .Lpte_next

.Lpte_rwx_tramp:
    movl %ebx, %eax
    orl  $0x03, %eax
    movl %eax, (%edi)
    movl $0,   4(%edi)
    jmp  .Lpte_next

.Lpte_unmapped:
    movl $0, (%edi)
    movl $0, 4(%edi)

.Lpte_next:
    addl $4096, %ebx
    addl $8, %edi
    incl %ecx
    cmpl $2048, %ecx
    jb   .Lpt_loop

    /* Configure CR0 for FPU/SSE: clear EM (bit 2), set MP (bit 1) */
    movl %cr0, %eax
    andl $~(1 << 2), %eax
    orl  $(1 << 1), %eax
    movl %eax, %cr0

    /* Configure CR4: PAE (bit 5) | OSFXSR (bit 9) | OSXMMEXCPT (bit 10) */
    movl %cr4, %eax
    orl  $((1 << 5) | (1 << 9) | (1 << 10)), %eax
    movl %eax, %cr4

    /* Load CR3 */
    movl $boot_pml4, %eax
    movl %eax, %cr3

    /* Enable IA32_EFER.LME (bit 8) and IA32_EFER.NXE (bit 11 if supported) */
    movl $0xC0000080, %ecx
    rdmsr
    orl  %ebp, %eax
    wrmsr

    /* Enable Paging (PG = bit 31) and Ring-0 Write-Protect (WP = bit 16) in CR0 */
    movl %cr0, %eax
    orl  $((1 << 31) | (1 << 16)), %eax
    movl %eax, %cr0

    lgdt gdt64_desc
    ljmp $0x08, $long_mode_entry_64

/*----------------------------------------------------------------------------
 * 3. 64-Bit Long Mode Entry (BSP / Core 0)
 *----------------------------------------------------------------------------*/
.code64
long_mode_entry_64:
    movw $0x10, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    xorw %ax, %ax
    movw %ax, %fs
    movw %ax, %gs

    leaq bsp_stack_top(%rip), %rsp
    andq $-16, %rsp

    leaq boot_pml4(%rip), %rax
    movq %rax, boot_pml4_phys_addr(%rip)

    /* Store EFER mask into AP mailbox slot before AP bring-up */
    movl ap_efer_mask_cached(%rip), %eax
    movq %rax, (AP_MBOX_EFER)

    call adainit
    call nakedkv_kernel_main

.Lhalt_bsp:
    cli
    hlt
    jmp .Lhalt_bsp

/*----------------------------------------------------------------------------
 * 4. SMP Application Processor (AP) Trampoline (16-bit -> 32-bit -> 64-bit)
 *----------------------------------------------------------------------------*/
.align 16
.global ap_trampoline_start
.global ap_trampoline_end

.code16
ap_trampoline_start:
    cli
    cld
    xorw %ax, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss

    lgdt (AP_TRAMP_BASE + (ap_gdt_desc - ap_trampoline_start))

    movl %cr0, %eax
    orl  $0x00000003, %eax
    andl $~(1 << 2), %eax
    movl %eax, %cr0

    .byte 0x66, 0xEA
    .long (AP_TRAMP_BASE + (ap_pm32 - ap_trampoline_start))
    .word 0x08

.code32
ap_pm32:
    movw $0x10, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss

    movl %cr4, %eax
    orl  $((1 << 5) | (1 << 9) | (1 << 10)), %eax
    movl %eax, %cr4

    /* Enable EFER.LME | EFER.NXE BEFORE loading W^X page tables into CR3/PG */
    movl $0xC0000080, %ecx
    rdmsr
    orl  (AP_MBOX_EFER), %eax
    wrmsr

    movl (AP_MBOX_CR3), %eax
    movl %eax, %cr3

    movl %cr0, %eax
    orl  $((1 << 31) | (1 << 16)), %eax
    movl %eax, %cr0

    ljmp $0x18, $(AP_TRAMP_BASE + (ap_lm64 - ap_trampoline_start))

.code64
ap_lm64:
    movabsq $gdt64_desc, %rax
    lgdt (%rax)

    movw $0x10, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    xorw %ax, %ax
    movw %ax, %fs
    movw %ax, %gs

    movq (AP_MBOX_RSP), %rsp
    andq $-16, %rsp
    movq (AP_MBOX_CORE_ID), %rdi
    movq (AP_MBOX_ENTRY), %rax

    mfence
    movq $1, (AP_MBOX_READY)
    mfence

    call *%rax

1:
    cli
    hlt
    jmp 1b

.align 8
ap_gdt:
    .quad 0x0000000000000000
    .quad 0x00CF9A000000FFFF
    .quad 0x00CF92000000FFFF
    .quad 0x00AF9A000000FFFF
ap_gdt_end:

ap_gdt_desc:
    .word (ap_gdt_end - ap_gdt - 1)
    .long (AP_TRAMP_BASE + (ap_gdt - ap_trampoline_start))

ap_trampoline_end:

/*----------------------------------------------------------------------------
 * 5. 64-Bit CPU Exception & Spurious Interrupt Handlers
 *----------------------------------------------------------------------------*/
.code64
.global isr_default_exception
isr_default_exception:
    cli
    movq $0xFE, %rdi
    movq (%rsp), %rsi
    call nakedkv_x86_exception_report
1:
    cli
    hlt
    jmp 1b

.global isr_spurious_apic
isr_spurious_apic:
    iretq

/*----------------------------------------------------------------------------
 * 6. Kernel 64-Bit GDT (.data — Non-Executable NX=1; writable for CPU A-bit)
 *----------------------------------------------------------------------------*/
.section .data
.align 16
gdt64:
    .quad 0x0000000000000000
    .quad 0x00AF9B000000FFFF
    .quad 0x00CF93000000FFFF
gdt64_end:

.align 8
gdt64_desc:
    .word (gdt64_end - gdt64 - 1)
    .quad gdt64

/*----------------------------------------------------------------------------
 * 7. Exported Boot Globals, Guarded Stacks, and W^X Page Tables
 *----------------------------------------------------------------------------*/
.section .data
.align 8
.global mb2_boot_magic
mb2_boot_magic:
    .quad 0

.global mb2_boot_info_addr
mb2_boot_info_addr:
    .quad 0

.global boot_pml4_phys_addr
boot_pml4_phys_addr:
    .quad 0

.global hw_nx_enabled
hw_nx_enabled:
    .long 0

ap_efer_mask_cached:
    .long 0x00000100

.section .bss
/* Unmapped 4 KiB Hardware Guard Page below BSP Stack */
.align 4096
.global __bsp_guard_page
__bsp_guard_page:
    .skip 4096

/* 256 KiB Bootstrap Processor Stack (Core 0) */
.align 4096
bsp_stack_bottom:
    .skip 262144
bsp_stack_top:

/* Unmapped 4 KiB Hardware Guard Page below AP Stack Arena */
.align 4096
.global __ap_guard_page
__ap_guard_page:
    .skip 4096

/* 16 x 32 KiB Dedicated Per-Core Application Processor Stacks */
.align 4096
.global ap_stacks_base
ap_stacks_base:
    .skip (16 * 32768)

/* 10 x 4KiB Kernel Page Tables (PML4 + PDPT + PD0..3 + PT0..3) */
.align 4096
boot_pml4:
    .skip 4096
boot_pdpt:
    .skip 4096
boot_pd0:
    .skip 4096
boot_pd1:
    .skip 4096
boot_pd2:
    .skip 4096
boot_pd3:
    .skip 4096
boot_pt0:
    .skip 4096
boot_pt1:
    .skip 4096
boot_pt2:
    .skip 4096
boot_pt3:
    .skip 4096
