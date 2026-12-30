#include "asm.h"

.section .text
.balign 4

/*
 * int setjmp(jmp_buf env)
 * Saves ra, sp, s0..s11 and fs0..fs11 (D extension, lp64d / ilp32d).
 */
.global setjmp
.type setjmp, @function
setjmp:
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

    fsd     fs0,  (14 * REGBYTES + 0  * 8)(a0)
    fsd     fs1,  (14 * REGBYTES + 1  * 8)(a0)
    fsd     fs2,  (14 * REGBYTES + 2  * 8)(a0)
    fsd     fs3,  (14 * REGBYTES + 3  * 8)(a0)
    fsd     fs4,  (14 * REGBYTES + 4  * 8)(a0)
    fsd     fs5,  (14 * REGBYTES + 5  * 8)(a0)
    fsd     fs6,  (14 * REGBYTES + 6  * 8)(a0)
    fsd     fs7,  (14 * REGBYTES + 7  * 8)(a0)
    fsd     fs8,  (14 * REGBYTES + 8  * 8)(a0)
    fsd     fs9,  (14 * REGBYTES + 9  * 8)(a0)
    fsd     fs10, (14 * REGBYTES + 10 * 8)(a0)
    fsd     fs11, (14 * REGBYTES + 11 * 8)(a0)

    li      a0, 0
    ret
.size setjmp, . - setjmp

/*
 * void longjmp(jmp_buf env, int val)
 */
.global longjmp
.type longjmp, @function
longjmp:
    REG_L   ra,  (0  * REGBYTES)(a0)
    REG_L   sp,  (1  * REGBYTES)(a0)
    REG_L   s0,  (2  * REGBYTES)(a0)
    REG_L   s1,  (3  * REGBYTES)(a0)
    REG_L   s2,  (4  * REGBYTES)(a0)
    REG_L   s3,  (5  * REGBYTES)(a0)
    REG_L   s4,  (6  * REGBYTES)(a0)
    REG_L   s5,  (7  * REGBYTES)(a0)
    REG_L   s6,  (8  * REGBYTES)(a0)
    REG_L   s7,  (9  * REGBYTES)(a0)
    REG_L   s8,  (10 * REGBYTES)(a0)
    REG_L   s9,  (11 * REGBYTES)(a0)
    REG_L   s10, (12 * REGBYTES)(a0)
    REG_L   s11, (13 * REGBYTES)(a0)

    fld     fs0,  (14 * REGBYTES + 0  * 8)(a0)
    fld     fs1,  (14 * REGBYTES + 1  * 8)(a0)
    fld     fs2,  (14 * REGBYTES + 2  * 8)(a0)
    fld     fs3,  (14 * REGBYTES + 3  * 8)(a0)
    fld     fs4,  (14 * REGBYTES + 4  * 8)(a0)
    fld     fs5,  (14 * REGBYTES + 5  * 8)(a0)
    fld     fs6,  (14 * REGBYTES + 6  * 8)(a0)
    fld     fs7,  (14 * REGBYTES + 7  * 8)(a0)
    fld     fs8,  (14 * REGBYTES + 8  * 8)(a0)
    fld     fs9,  (14 * REGBYTES + 9  * 8)(a0)
    fld     fs10, (14 * REGBYTES + 10 * 8)(a0)
    fld     fs11, (14 * REGBYTES + 11 * 8)(a0)

    mv      a0, a1
    bnez    a0, 1f
    li      a0, 1
1:
    ret
.size longjmp, . - longjmp
