/* NakedKV Bare-Metal x86-64 Linker Script (Multiboot2 ELF64, W^X 4KiB Aligned) */
ENTRY(_start)
OUTPUT_FORMAT(elf64-x86-64)
OUTPUT_ARCH(i386:x86-64)

SECTIONS
{
    /* Load kernel at physical 1 MiB */
    . = 1M;
    __kernel_phys_start = .;
    __rx_start = .;

    /* Multiboot2 header + executable code (Read-Only + Executable: RW=0, NX=0) */
    .boot : ALIGN(16)
    {
        KEEP(*(.multiboot2))
        *(.boot.text)
    }

    .text : ALIGN(4096)
    {
        __text_start = .;
        *(.text .text.*)
        . = ALIGN(4096);
        __text_end = .;
    }
    __rx_end = .;

    /* Read-Only Constants (Read-Only + Non-Executable: RW=0, NX=1) */
    .rodata : ALIGN(4096)
    {
        __ro_start = .;
        *(.rodata .rodata.*)
        . = ALIGN(4096);
        __ro_end = .;
    }

    /* Mutable Data, Stacks, Guard Pages & BSS (Read-Write + Non-Executable: RW=1, NX=1) */
    .data : ALIGN(4096)
    {
        __rw_start = .;
        *(.data .data.*)
        . = ALIGN(4096);
    }

    .bss : ALIGN(4096)
    {
        __bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(4096);
        __bss_end = .;
    }

    . = ALIGN(4096);
    __rw_end = .;
    __kernel_phys_end = .;

    /DISCARD/ :
    {
        *(.comment)
        *(.note*)
        *(.eh_frame*)
    }
}
