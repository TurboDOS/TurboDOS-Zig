OUTPUT_ARCH(riscv)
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
        *(.srodata .srodata.*)
    }

    .data : ALIGN(8) {
        PROVIDE(__global_pointer$ = . + 0x800);
        *(.data .data.*)
        *(.sdata .sdata.*)
    }

    .bss (NOLOAD) : ALIGN(16) {
        __bss_start = .;
        *(.sbss .sbss.*)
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
