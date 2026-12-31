/* The loader of the stick: the BIOS puts it at 0x7C00. */
OUTPUT_ARCH(i386)
ENTRY(_start)
PHDRS { all PT_LOAD FLAGS(7); }
SECTIONS
{
    . = 0x7C00;
    .text : { *(.text) } :all
    /DISCARD/ : { *(.note*) *(.comment*) *(.eh_frame*) }
}
