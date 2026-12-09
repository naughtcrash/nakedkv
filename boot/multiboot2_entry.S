/*============================================================================
 * NakedKV Bare-Metal x86-64 Multiboot2 Entry, 4GiB Page Tables,
 * IDT Exception/IRQ Stubs, and SMP Application Processor (AP) Trampoline.
 *============================================================================*/

.set MB2_MAGIC,        0xE85250D6
.set MB2_ARCH_I386,    0
.set MB2_HDR_LEN,      (mb2_header_end - mb2_header_start)
.set MB2_CHECKSUM,     -(MB2_MAGIC + MB2_ARCH_I386 + MB2_HDR_LEN)

/* AP Trampoline physical relocation address (SIPI vector 0x08 -> 0x8000) */
.set AP_TRAMP_BASE,    0x8000
/* Shared BSP -> AP mailbox page just below 0x8000 */
.set AP_MBOX_CR3,      0x7F00
.set AP_MBOX_RSP,      0x7F08
.set AP_MBOX_CORE_ID,  0x7F10
.set AP_MBOX_READY,    0x7F18
.set AP_MBOX_ENTRY,    0x7F20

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
 * 2. 32-Bit Protected-Mode Entry from Multiboot2 Bootloader (GRUB2)
 *----------------------------------------------------------------------------*/
.section .boot.text, "ax"
.code32
.global _start
_start:
    cli
    cld

    /* Save Multiboot2 handoff registers (%eax = magic, %ebx = info phys addr) */
    movl %eax, mb2_boot_magic
    movl $0,   mb2_boot_magic + 4
    movl %ebx, mb2_boot_info_addr
    movl $0,   mb2_boot_info_addr + 4

    /* Set temporary 32-bit bootstrap stack */
    movl $bsp_stack_top, %esp

    /* Zero 6 x 4KiB page-table pages (boot_pml4 .. boot_pd3 = 24576 bytes) */
    movl $boot_pml4, %edi
    xorl %eax, %eax
    movl $6144, %ecx
    rep stosl

    /* PML4[0] -> boot_pdpt (Present | RW = 0x03) */
    movl $boot_pdpt, %eax
    orl  $0x03, %eax
    movl %eax, boot_pml4

    /* PDPT[0..3] -> boot_pd0..3 covering physical 0x0000_0000 .. 0xFFFF_FFFF */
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

    /* Fill 2048 x 2 MiB Huge-Page PDEs across boot_pd0..3 (4 GiB total):
     *   0 .. 1791 (0 .. 3.5 GiB): Write-Back RAM (0x83 = P | RW | PS)
     *   1792 .. 2047 (3.5 .. 4.0 GiB): Uncached MMIO for PCI/IOAPIC/LAPIC
     *                                  (0x9B = P | RW | PWT | PCD | PS)
     */
    movl $boot_pd0, %edi
    xorl %ebx, %ebx         /* Low 32 bits of physical address */
    xorl %edx, %edx         /* High 32 bits of physical address (0 for < 4GiB) */
    xorl %ecx, %ecx         /* PDE index 0 .. 2047 */
1:
    movl %ebx, %eax
    cmpl $1792, %ecx
    jb   2f
    orl  $0x9B, %eax        /* MMIO Uncached Huge Page */
    jmp  3f
2:
    orl  $0x83, %eax        /* Normal WB RAM Huge Page */
3:
    movl %eax, (%edi)
    movl %edx, 4(%edi)
    addl $0x00200000, %ebx  /* +2 MiB */
    adcl $0, %edx
    addl $8, %edi
    incl %ecx
    cmpl $2048, %ecx
    jb   1b

    /* Configure CR0 for FPU/SSE: clear EM (bit 2), set MP (bit 1) */
    movl %cr0, %eax
    andl $~(1 << 2), %eax
    orl  $(1 << 1), %eax
    movl %eax, %cr0

    /* Configure CR4: PAE (bit 5) | OSFXSR (bit 9) | OSXMMEXCPT (bit 10) */
    movl %cr4, %eax
    orl  $((1 << 5) | (1 << 9) | (1 << 10)), %eax
    movl %eax, %cr4

    /* Load CR3 with physical address of boot_pml4 */
    movl $boot_pml4, %eax
    movl %eax, %cr3

    /* Enable Long Mode (LME = bit 8) in IA32_EFER MSR (0xC0000080) */
    movl $0xC0000080, %ecx
    rdmsr
    orl  $(1 << 8), %eax
    wrmsr

    /* Enable Paging (PG = bit 31) and Ring-0 Write-Protect (WP = bit 16) in CR0 */
    movl %cr0, %eax
    orl  $((1 << 31) | (1 << 16)), %eax
    movl %eax, %cr0

    /* Load 64-bit Global Descriptor Table and far-jump into 64-bit Long Mode */
    lgdt gdt64_desc
    ljmp $0x08, $long_mode_entry_64

/*----------------------------------------------------------------------------
 * 3. 64-Bit Long Mode Entry (Bootstrap Processor / Core 0)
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

    /* Record PML4 address for SMP AP trampoline mailbox */
    leaq boot_pml4(%rip), %rax
    movq %rax, boot_pml4_phys_addr(%rip)

    /* Elaborate Ada packages via GNAT binder adainit, then enter NakedKV */
    call adainit
    call nakedkv_kernel_main

.Lhalt_bsp:
    cli
    hlt
    jmp .Lhalt_bsp

/*----------------------------------------------------------------------------
 * 4. SMP Application Processor (AP) Trampoline (16-bit -> 32-bit -> 64-bit)
 *    Copied to physical AP_TRAMP_BASE (0x8000) before SIPI vector 0x08.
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

    /* Load trampoline-local GDT using relocated physical address in 0x8000 page */
    lgdt (AP_TRAMP_BASE + (ap_gdt_desc - ap_trampoline_start))

    /* Enter 32-bit Protected Mode (CR0.PE = 1) */
    movl %cr0, %eax
    orl  $0x00000003, %eax  /* PE | MP */
    andl $~(1 << 2), %eax   /* Clear EM */
    movl %eax, %cr0

    /* Far jump to 32-bit code inside relocated trampoline */
    .byte 0x66, 0xEA
    .long (AP_TRAMP_BASE + (ap_pm32 - ap_trampoline_start))
    .word 0x08

.code32
ap_pm32:
    movw $0x10, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss

    /* Enable PAE + SSE in CR4 */
    movl %cr4, %eax
    orl  $((1 << 5) | (1 << 9) | (1 << 10)), %eax
    movl %eax, %cr4

    /* Load shared kernel PML4 from mailbox AP_MBOX_CR3 (0x7F00) */
    movl (AP_MBOX_CR3), %eax
    movl %eax, %cr3

    /* Set IA32_EFER.LME (bit 8) */
    movl $0xC0000080, %ecx
    rdmsr
    orl  $(1 << 8), %eax
    wrmsr

    /* Enable Paging + WP in CR0 */
    movl %cr0, %eax
    orl  $((1 << 31) | (1 << 16)), %eax
    movl %eax, %cr0

    /* Far jump to 64-bit code segment (selector 0x18 in ap_gdt) */
    ljmp $0x18, $(AP_TRAMP_BASE + (ap_lm64 - ap_trampoline_start))

.code64
ap_lm64:
    /* Switch to main kernel GDT and data segments */
    movabsq $gdt64_desc, %rax
    lgdt (%rax)

    movw $0x10, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    xorw %ax, %ax
    movw %ax, %fs
    movw %ax, %gs

    /* Load dedicated per-core 64-bit stack and logical Core_ID from mailbox */
    movq (AP_MBOX_RSP), %rsp
    andq $-16, %rsp
    movq (AP_MBOX_CORE_ID), %rdi
    movq (AP_MBOX_ENTRY), %rax

    /* Signal BSP that this AP is online in 64-bit Long Mode with its own stack */
    mfence
    movq $1, (AP_MBOX_READY)
    mfence

    /* Enter 64-bit Ada native per-core worker loop: nakedkv_ap_main(Core_ID) */
    call *%rax

1:
    cli
    hlt
    jmp 1b

.align 8
ap_gdt:
    .quad 0x0000000000000000 /* 0x00: Null */
    .quad 0x00CF9A000000FFFF /* 0x08: 32-bit Code */
    .quad 0x00CF92000000FFFF /* 0x10: 32-bit Data */
    .quad 0x00AF9A000000FFFF /* 0x18: 64-bit Code */
ap_gdt_end:

ap_gdt_desc:
    .word (ap_gdt_end - ap_gdt - 1)
    .long (AP_TRAMP_BASE + (ap_gdt - ap_trampoline_start))

ap_trampoline_end:

/*----------------------------------------------------------------------------
 * 5. 64-Bit CPU Exception & Spurious Interrupt Handlers for IDT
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
 * 6. Kernel 64-Bit GDT
 *----------------------------------------------------------------------------*/
.section .rodata
.align 16
gdt64:
    .quad 0x0000000000000000 /* 0x00: Null descriptor */
    .quad 0x00AF9A000000FFFF /* 0x08: 64-bit Ring-0 Code (L=1, D=0, P=1, DPL=0) */
    .quad 0x00CF92000000FFFF /* 0x10: 64-bit Ring-0 Data (P=1, RW=1, DPL=0) */
gdt64_end:

.align 8
gdt64_desc:
    .word (gdt64_end - gdt64 - 1)
    .quad gdt64

/*----------------------------------------------------------------------------
 * 7. Exported Boot Globals, 4KiB-Aligned Page Tables, and Per-Core Stacks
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

/* 256 KiB Bootstrap Processor Stack (Core 0), placed BEFORE page tables */
.section .bss
.align 4096
bsp_stack_bottom:
    .skip 262144
bsp_stack_top:

/* 16 x 32 KiB Dedicated Per-Core Application Processor Stacks */
.align 4096
.global ap_stacks_base
ap_stacks_base:
    .skip (16 * 32768)

/* 4KiB-Aligned Kernel Page Tables (safe above stacks) */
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
