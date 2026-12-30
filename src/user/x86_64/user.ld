OUTPUT_ARCH(i386:x86-64)
ENTRY(_start)

SECTIONS
{
    . = 0x00400000;

    .text : ALIGN(4) {
        KEEP(*(.text.init))
        *(.text .text.*)
    }

    .rodata : ALIGN(8) {
        *(.rodata .rodata.*)
    }

    .data : ALIGN(8) {
        *(.data .data.*)
    }

    .bss (NOLOAD) : ALIGN(16) {
        __bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(16);
        __bss_end = .;
        PROVIDE(_end = __bss_end);
    }

    /DISCARD/ : {
        *(.eh_frame*)
        *(.note.GNU-stack)
    }
}
