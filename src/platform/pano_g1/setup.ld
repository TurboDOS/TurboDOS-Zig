OUTPUT_ARCH(riscv)
ENTRY(setup_entry)
SECTIONS
{
    . = 0x40F00000;
    .text   : { KEEP(*(.text.entry)) *(.text .text.*) }
    .rodata : { *(.rodata .rodata.* .srodata .srodata.*) }
    .data   : { *(.data .data.* .sdata .sdata.*) }
    . = ALIGN(4);
    __bss_start = .;
    .bss (NOLOAD) : { *(.bss .bss.* .sbss .sbss.*) }
    . = ALIGN(4);
    __bss_end = .;
    /DISCARD/ : { *(.comment) *(.eh_frame*) *(.riscv.attributes) }
}
