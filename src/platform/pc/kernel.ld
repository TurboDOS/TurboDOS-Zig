/* TurboDOS-Zig on a PC: loaded at physical 1 MiB, runs at KOFF + 1 MiB. */
OUTPUT_ARCH(i386:x86-64)
ENTRY(_start)

KOFF = 0xFFFFFFFF80000000;

PHDRS
{
    text PT_LOAD FLAGS(5);
    data PT_LOAD FLAGS(6);
    note PT_NOTE FLAGS(4);
}

SECTIONS
{
    . = KOFF + 0x100000;

    __kernel_start = .;

    .note.pvh : AT(ADDR(.note.pvh) - KOFF) {
        KEEP(*(.note.pvh))
    } :text :note

    .text : AT(ADDR(.text) - KOFF) {
        KEEP(*(.text.boot))
        *(.text .text.*)
    } :text

    .rodata : AT(ADDR(.rodata) - KOFF) {
        *(.rodata .rodata.*)
    } :text

    . = ALIGN(4096);

    .tdos_par : AT(ADDR(.tdos_par) - KOFF) {
        __tdos_par_start = .;
        KEEP(*(.tdos_par))
        __tdos_par_end = .;
    } :data

    .data : AT(ADDR(.data) - KOFF) {
        *(.data .data.*)
    } :data

    .bss (NOLOAD) : AT(ADDR(.bss) - KOFF) {
        . = ALIGN(16);
        __bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(16);
        __bss_end = .;
    } :data

    . = ALIGN(16);
    __stack_bottom = .;
    . += 0x4000;
    __stack_top = .;

    __kernel_end = .;

    /DISCARD/ : {
        *(.eh_frame*)
        *(.note.GNU-stack)
        *(.comment)
    }
}
