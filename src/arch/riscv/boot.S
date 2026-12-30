#include "asm.h"

.section .text.boot, "ax", @progbits
.balign 4
.global _start
.type _start, @function

/*
 * OpenSBI S-mode entry:
 *   a0 = hartid
 *   a1 = physical address of FDT (Device Tree Blob)
 *
 * Preserves a0 and a1 across BSS zeroing and stack setup, then calls kmain(a0, a1).
 */
_start:
    /* Ensure supervisor interrupts are masked and sscratch == 0 during early boot */
    csrw    sie, zero
    csrci   sstatus, 0x2
    csrw    sscratch, zero

    .option push
    .option norelax
    la      gp, __global_pointer$
    .option pop

    /* Zero .bss (aligned to 16 bytes by linker script) */
    la      t0, __bss_start
    la      t1, __bss_end
1:
    bgeu    t0, t1, 2f
    REG_S   zero, 0(t0)
    addi    t0, t0, REGBYTES
    j       1b
2:

    /* Set up 16-byte aligned kernel boot stack */
    la      sp, __stack_top
    andi    sp, sp, -16

    /* Jump to Zig kernel entry kmain(hartid, dtb_phys) */
    call    kmain

    /* kmain is noreturn; halt if it ever returns */
3:
    wfi
    j       3b

.size _start, . - _start
