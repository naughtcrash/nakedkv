/* NakedKV Bare-Metal x86-64 Linker Script (Multiboot2 ELF64, Physical 1 MiB) */
ENTRY(_start)
OUTPUT_FORMAT(elf64-x86-64)
OUTPUT_ARCH(i386:x86-64)

SECTIONS
{
    /* Load kernel at physical 1 MiB (above BIOS, VGA, EBDA, and 0x8000 AP trampoline) */
    . = 1M;
    __kernel_phys_start = .;

    /* Multiboot2 header MUST reside within the first 32768 bytes, 8-byte aligned */
    .boot : ALIGN(16)
    {
        KEEP(*(.multiboot2))
        *(.boot.text)
    }

    .text : ALIGN(4096)
    {
        __text_start = .;
        *(.text .text.*)
        __text_end = .;
    }

    .rodata : ALIGN(4096)
    {
        *(.rodata .rodata.*)
    }

    .data : ALIGN(4096)
    {
        *(.data .data.*)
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
    __kernel_phys_end = .;

    /DISCARD/ :
    {
        *(.comment)
        *(.note*)
        *(.eh_frame*)
    }
}
