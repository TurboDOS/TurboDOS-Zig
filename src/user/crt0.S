#include "asm.h"

.section .text.init, "ax", @progbits
.balign 4
.global _start
.type _start, @function

/*
 * User-mode entry point (U-mode, linked at 0x0040_0000).
 * Never touches FP registers so FPCHECK observes the exact entry FP state.
 * .bss is zero already: clearing it here would only take real memory.
 */
_start:
    .option push
    .option norelax
    la      gp, __global_pointer$
    .option pop

    andi    sp, sp, -16

    call    main
    li      a7, 0
    ecall
3:
    j       3b

.size _start, . - _start
