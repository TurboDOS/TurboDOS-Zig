OUTPUT_ARCH(riscv)
ENTRY(_start)

SECTIONS
{
    /* The machine-mode monitor has the first 64 KB of SDRAM. */
    . = 0x40010000;

    __kernel_start = .;

    .text : ALIGN(4) {
        KEEP(*(.text.boot))
        *(.text.trap)
        *(.text .text.*)
    }

    .rodata : ALIGN(4) {
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
    }

    .tdos_par : ALIGN(8) {
        __tdos_par_start = .;
        KEEP(*(.tdos_par))
        __tdos_par_end = .;
    }

    .data : ALIGN(4) {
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
    }

    . = ALIGN(16);
    __stack_bottom = .;
    . += 0x4000;
    . = ALIGN(16);
    __stack_top = .;

    __kernel_end = .;

    /DISCARD/ : {
        *(.eh_frame*)
        *(.note.GNU-stack)
    }
}
