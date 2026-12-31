#include "asm.h"

.section .text, "ax", @progbits
#ifndef TDOS_NO_FPU
.balign 4
.global clear_user_fp
.type clear_user_fp, @function

/*
 * Zero f0..f31 and fcsr using D-extension instructions in a narrow .option block
 * so the rest of the kernel stays strictly -d-f.
 * Caller must ensure sstatus.FS != 0 before calling.
 */
clear_user_fp:
    .option push
    .option arch, +d
    fscsr   zero
    fcvt.d.w f0, zero
    fcvt.d.w f1, zero
    fcvt.d.w f2, zero
    fcvt.d.w f3, zero
    fcvt.d.w f4, zero
    fcvt.d.w f5, zero
    fcvt.d.w f6, zero
    fcvt.d.w f7, zero
    fcvt.d.w f8, zero
    fcvt.d.w f9, zero
    fcvt.d.w f10, zero
    fcvt.d.w f11, zero
    fcvt.d.w f12, zero
    fcvt.d.w f13, zero
    fcvt.d.w f14, zero
    fcvt.d.w f15, zero
    fcvt.d.w f16, zero
    fcvt.d.w f17, zero
    fcvt.d.w f18, zero
    fcvt.d.w f19, zero
    fcvt.d.w f20, zero
    fcvt.d.w f21, zero
    fcvt.d.w f22, zero
    fcvt.d.w f23, zero
    fcvt.d.w f24, zero
    fcvt.d.w f25, zero
    fcvt.d.w f26, zero
    fcvt.d.w f27, zero
    fcvt.d.w f28, zero
    fcvt.d.w f29, zero
    fcvt.d.w f30, zero
    fcvt.d.w f31, zero
    .option pop
    ret

.size clear_user_fp, . - clear_user_fp

.balign 4
.global save_user_fp
.type save_user_fp, @function
/*
 * void save_user_fp(UserFpState *state)
 *   a0 = pointer to UserFpState (f: [32]u64 at 0..248, fcsr: u32 at 256)
 */
save_user_fp:
    csrr    t0, sstatus
    li      t1, (3 << 13)
    and     t0, t0, t1
    bnez    t0, 1f
    li      t1, (1 << 13)
    csrs    sstatus, t1
1:
    .option push
    .option arch, +d
    fsd     f0,    0(a0)
    fsd     f1,    8(a0)
    fsd     f2,   16(a0)
    fsd     f3,   24(a0)
    fsd     f4,   32(a0)
    fsd     f5,   40(a0)
    fsd     f6,   48(a0)
    fsd     f7,   56(a0)
    fsd     f8,   64(a0)
    fsd     f9,   72(a0)
    fsd     f10,  80(a0)
    fsd     f11,  88(a0)
    fsd     f12,  96(a0)
    fsd     f13, 104(a0)
    fsd     f14, 112(a0)
    fsd     f15, 120(a0)
    fsd     f16, 128(a0)
    fsd     f17, 136(a0)
    fsd     f18, 144(a0)
    fsd     f19, 152(a0)
    fsd     f20, 160(a0)
    fsd     f21, 168(a0)
    fsd     f22, 176(a0)
    fsd     f23, 184(a0)
    fsd     f24, 192(a0)
    fsd     f25, 200(a0)
    fsd     f26, 208(a0)
    fsd     f27, 216(a0)
    fsd     f28, 224(a0)
    fsd     f29, 232(a0)
    fsd     f30, 240(a0)
    fsd     f31, 248(a0)
    frcsr   t2
    .option pop
    sw      t2, 256(a0)
    ret
.size save_user_fp, . - save_user_fp

.balign 4
.global restore_user_fp
.type restore_user_fp, @function
/*
 * void restore_user_fp(const UserFpState *state)
 *   a0 = pointer to UserFpState
 */
restore_user_fp:
    li      t1, (1 << 13)
    csrs    sstatus, t1
    .option push
    .option arch, +d
    fld     f0,    0(a0)
    fld     f1,    8(a0)
    fld     f2,   16(a0)
    fld     f3,   24(a0)
    fld     f4,   32(a0)
    fld     f5,   40(a0)
    fld     f6,   48(a0)
    fld     f7,   56(a0)
    fld     f8,   64(a0)
    fld     f9,   72(a0)
    fld     f10,  80(a0)
    fld     f11,  88(a0)
    fld     f12,  96(a0)
    fld     f13, 104(a0)
    fld     f14, 112(a0)
    fld     f15, 120(a0)
    fld     f16, 128(a0)
    fld     f17, 136(a0)
    fld     f18, 144(a0)
    fld     f19, 152(a0)
    fld     f20, 160(a0)
    fld     f21, 168(a0)
    fld     f22, 176(a0)
    fld     f23, 184(a0)
    fld     f24, 192(a0)
    fld     f25, 200(a0)
    fld     f26, 208(a0)
    fld     f27, 216(a0)
    fld     f28, 224(a0)
    fld     f29, 232(a0)
    fld     f30, 240(a0)
    fld     f31, 248(a0)
    lw      t2, 256(a0)
    fscsr   t2
    .option pop
    ret
.size restore_user_fp, . - restore_user_fp

.balign 4
.global clear_user_fp_safe
.type clear_user_fp_safe, @function
/*
 * Ensures sstatus.FS != 0 and clears f0..f31 and fcsr.
 */
clear_user_fp_safe:
    .option push
    .option arch, +d
    li      t1, (1 << 13)
    csrs    sstatus, t1
    tail    clear_user_fp
    .option pop
.size clear_user_fp_safe, . - clear_user_fp_safe

#else
/* A CPU without floating point registers: there is nothing to clear or save. */
.balign 4
.global clear_user_fp
.type clear_user_fp, @function
clear_user_fp:
    ret
.size clear_user_fp, . - clear_user_fp
#endif /* TDOS_NO_FPU */

.balign 4
.global enter_user_asm
.type enter_user_asm, @function

/*
 * void enter_user_asm(uintptr_t entry, uintptr_t user_sp)
 *   a0 = user entry PC
 *   a1 = initial user SP (16-byte aligned)
 *
 * Saves kernel callee-saved registers (ra, s0..s11) on the kernel stack,
 * clears FP registers, sets sscratch = kernel sp, and enters U-mode via sret.
 * Returned to via user_exit_return when trap_entry gets non-zero from trapDispatch.
 */
enter_user_asm:
    addi    sp, sp, -(16 * REGBYTES)
    REG_S   ra,  (0  * REGBYTES)(sp)
    REG_S   s0,  (1  * REGBYTES)(sp)
    REG_S   s1,  (2  * REGBYTES)(sp)
    REG_S   s2,  (3  * REGBYTES)(sp)
    REG_S   s3,  (4  * REGBYTES)(sp)
    REG_S   s4,  (5  * REGBYTES)(sp)
    REG_S   s5,  (6  * REGBYTES)(sp)
    REG_S   s6,  (7  * REGBYTES)(sp)
    REG_S   s7,  (8  * REGBYTES)(sp)
    REG_S   s8,  (9  * REGBYTES)(sp)
    REG_S   s9,  (10 * REGBYTES)(sp)
    REG_S   s10, (11 * REGBYTES)(sp)
    REG_S   s11, (12 * REGBYTES)(sp)

    /* Ensure interrupts are off while transitioning sscratch / sepc / sstatus. */
    csrci   sstatus, 0x2

    /* Set FS=Initial (1<<13), SPIE=1 (1<<5), SPP=0, SIE=0 so clear_user_fp can execute,
       preserving UXL and all other upper sstatus bits on RV64 hardware. */
    li      t0, (3 << 13) | (1 << 8) | (1 << 5) | (1 << 1)
    csrc    sstatus, t0
    li      t0, (1 << 13) | (1 << 5)
    csrs    sstatus, t0

    /* Preserve entry (a0) and user_sp (a1) in callee-saved s0/s1? No, clear_user_fp
       only touches FP registers and ra, so saving a0/a1 in s0/s1 is unnecessary,
       but doing so in s0/s1 is extra safe against any future changes. */
    mv      s0, a0
    mv      s1, a1
    call    clear_user_fp

    /* Reset sstatus to FS=Initial (clear_user_fp set FS=Dirty), SPIE=1, SPP=0, SIE=0,
       preserving UXL and all other upper sstatus bits on RV64 hardware. */
    li      t0, (3 << 13) | (1 << 8) | (1 << 5) | (1 << 1)
    csrc    sstatus, t0
    li      t0, (1 << 13) | (1 << 5)
    csrs    sstatus, t0
    csrw    sepc, s0

    /* Store kernel sp into sscratch and switch sp to user_sp. */
    csrw    sscratch, sp
    mv      sp, s1

    /* Clear all user GPRs except sp (x2). */
    li      x1,  0
    li      x3,  0
    li      x4,  0
    li      x5,  0
    li      x6,  0
    li      x7,  0
    li      x8,  0
    li      x9,  0
    li      x10, 0
    li      x11, 0
    li      x12, 0
    li      x13, 0
    li      x14, 0
    li      x15, 0
    li      x16, 0
    li      x17, 0
    li      x18, 0
    li      x19, 0
    li      x20, 0
    li      x21, 0
    li      x22, 0
    li      x23, 0
    li      x24, 0
    li      x25, 0
    li      x26, 0
    li      x27, 0
    li      x28, 0
    li      x29, 0
    li      x30, 0
    li      x31, 0

    sret

.size enter_user_asm, . - enter_user_asm

.balign 4
.global user_exit_return
.type user_exit_return, @function

/*
 * Entered from trap_entry when trapDispatch returns != 0.
 * sp points to the frame saved by enter_user_asm; sscratch == 0.
 */
user_exit_return:
    /* Turn off FS bits in sstatus so kernel stays -d-f with clean state. */
    li      t0, (3 << 13)
    csrc    sstatus, t0

    REG_L   ra,  (0  * REGBYTES)(sp)
    REG_L   s0,  (1  * REGBYTES)(sp)
    REG_L   s1,  (2  * REGBYTES)(sp)
    REG_L   s2,  (3  * REGBYTES)(sp)
    REG_L   s3,  (4  * REGBYTES)(sp)
    REG_L   s4,  (5  * REGBYTES)(sp)
    REG_L   s5,  (6  * REGBYTES)(sp)
    REG_L   s6,  (7  * REGBYTES)(sp)
    REG_L   s7,  (8  * REGBYTES)(sp)
    REG_L   s8,  (9  * REGBYTES)(sp)
    REG_L   s9,  (10 * REGBYTES)(sp)
    REG_L   s10, (11 * REGBYTES)(sp)
    REG_L   s11, (12 * REGBYTES)(sp)
    addi    sp, sp, (16 * REGBYTES)
    ret

.size user_exit_return, . - user_exit_return
