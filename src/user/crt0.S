#include "asm.h"

.section .text.init, "ax", @progbits
.balign 4
.global _start
.type _start, @function

/*
 * User-mode entry point (U-mode, linked at 0x0040_0000).
 * Never touches FP registers so FPCHECK observes the exact entry FP state.
 */
_start:
    .option push
    .option norelax
    la      gp, __global_pointer$
    .option pop

    andi    sp, sp, -16

    la      t0, __bss_start
    la      t1, __bss_end
1:
    bgeu    t0, t1, 2f
    REG_S   zero, 0(t0)
    addi    t0, t0, REGBYTES
    j       1b
2:
    call    main
    li      a7, 0
    ecall
3:
    j       3b

.size _start, . - _start
