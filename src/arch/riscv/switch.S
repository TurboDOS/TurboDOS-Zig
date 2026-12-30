#include "asm.h"

.section .text, "ax", @progbits
.balign 4
.global context_switch
.type context_switch, @function

/*
 * void context_switch(Context *from, const Context *to)
 *   a0 = from
 *   a1 = to
 *
 * Context layout: 14 * REGBYTES (ra, sp, s0..s11).
 */
context_switch:
    REG_S   ra,  (0  * REGBYTES)(a0)
    REG_S   sp,  (1  * REGBYTES)(a0)
    REG_S   s0,  (2  * REGBYTES)(a0)
    REG_S   s1,  (3  * REGBYTES)(a0)
    REG_S   s2,  (4  * REGBYTES)(a0)
    REG_S   s3,  (5  * REGBYTES)(a0)
    REG_S   s4,  (6  * REGBYTES)(a0)
    REG_S   s5,  (7  * REGBYTES)(a0)
    REG_S   s6,  (8  * REGBYTES)(a0)
    REG_S   s7,  (9  * REGBYTES)(a0)
    REG_S   s8,  (10 * REGBYTES)(a0)
    REG_S   s9,  (11 * REGBYTES)(a0)
    REG_S   s10, (12 * REGBYTES)(a0)
    REG_S   s11, (13 * REGBYTES)(a0)

    REG_L   ra,  (0  * REGBYTES)(a1)
    REG_L   sp,  (1  * REGBYTES)(a1)
    REG_L   s0,  (2  * REGBYTES)(a1)
    REG_L   s1,  (3  * REGBYTES)(a1)
    REG_L   s2,  (4  * REGBYTES)(a1)
    REG_L   s3,  (5  * REGBYTES)(a1)
    REG_L   s4,  (6  * REGBYTES)(a1)
    REG_L   s5,  (7  * REGBYTES)(a1)
    REG_L   s6,  (8  * REGBYTES)(a1)
    REG_L   s7,  (9  * REGBYTES)(a1)
    REG_L   s8,  (10 * REGBYTES)(a1)
    REG_L   s9,  (11 * REGBYTES)(a1)
    REG_L   s10, (12 * REGBYTES)(a1)
    REG_L   s11, (13 * REGBYTES)(a1)

    ret

.size context_switch, . - context_switch

.balign 4
.global process_entry_trampoline
.type process_entry_trampoline, @function

/*
 * Trampoline for newly initialized process contexts:
 *   s0 = entry function pointer: fn (arg: usize) callconv(.c) void
 *   s1 = arg (usize)
 *
 * Enables S-mode interrupts (SSTATUS.SIE = 0x2), invokes entry(arg),
 * and calls dspchr_process_exit if entry ever returns.
 */
process_entry_trampoline:
    csrsi   sstatus, 0x2
    mv      a0, s1
    jalr    s0
    call    dspchr_process_exit
1:
    wfi
    j       1b

.size process_entry_trampoline, . - process_entry_trampoline
