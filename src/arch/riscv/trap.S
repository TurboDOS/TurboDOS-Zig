#include "asm.h"

.section .text.trap, "ax", @progbits
.balign 4
.global trap_entry
.type trap_entry, @function

/*
 * S-mode trap entry point (stvec direct mode).
 *
 * Invariant:
 *   - While executing in S-mode, sscratch == 0.
 *   - While executing in U-mode, sscratch == saved kernel sp (from enter_user_asm).
 *
 * Frame size = 36 * REGBYTES (288 bytes on RV64, 144 bytes on RV32) -> 16-byte aligned.
 * Layout matches csr.TrapFrame:
 *   [0..31]  x0..x31
 *   [32]     sepc
 *   [33]     sstatus
 *   [34]     scause
 *   [35]     stval
 */
trap_entry:
    csrrw   sp, sscratch, sp
    bnez    sp, .Ltrap_from_user

    /* Trapped from S-mode: restore sp and keep sscratch == 0. */
    csrrw   sp, sscratch, sp
    addi    sp, sp, -(36 * REGBYTES)

    REG_S   zero, (0 * REGBYTES)(sp)
    REG_S   x1,   (1 * REGBYTES)(sp)
    addi    x1,   sp, (36 * REGBYTES)
    REG_S   x1,   (2 * REGBYTES)(sp)
    j       .Lsave_rest

.Ltrap_from_user:
    /* Trapped from U-mode: sp == kernel sp, sscratch == user sp. */
    addi    sp, sp, -(36 * REGBYTES)

    REG_S   zero, (0 * REGBYTES)(sp)
    REG_S   x1,   (1 * REGBYTES)(sp)
    /* Atomically read user sp from sscratch and set sscratch = 0 (now in S-mode). */
    csrrw   x1, sscratch, zero
    REG_S   x1,   (2 * REGBYTES)(sp)

.Lsave_rest:
    REG_S   x3,   (3 * REGBYTES)(sp)
    REG_S   x4,   (4 * REGBYTES)(sp)
    REG_S   x5,   (5 * REGBYTES)(sp)
    REG_S   x6,   (6 * REGBYTES)(sp)
    REG_S   x7,   (7 * REGBYTES)(sp)
    REG_S   x8,   (8 * REGBYTES)(sp)
    REG_S   x9,   (9 * REGBYTES)(sp)
    REG_S   x10,  (10 * REGBYTES)(sp)
    REG_S   x11,  (11 * REGBYTES)(sp)
    REG_S   x12,  (12 * REGBYTES)(sp)
    REG_S   x13,  (13 * REGBYTES)(sp)
    REG_S   x14,  (14 * REGBYTES)(sp)
    REG_S   x15,  (15 * REGBYTES)(sp)
    REG_S   x16,  (16 * REGBYTES)(sp)
    REG_S   x17,  (17 * REGBYTES)(sp)
    REG_S   x18,  (18 * REGBYTES)(sp)
    REG_S   x19,  (19 * REGBYTES)(sp)
    REG_S   x20,  (20 * REGBYTES)(sp)
    REG_S   x21,  (21 * REGBYTES)(sp)
    REG_S   x22,  (22 * REGBYTES)(sp)
    REG_S   x23,  (23 * REGBYTES)(sp)
    REG_S   x24,  (24 * REGBYTES)(sp)
    REG_S   x25,  (25 * REGBYTES)(sp)
    REG_S   x26,  (26 * REGBYTES)(sp)
    REG_S   x27,  (27 * REGBYTES)(sp)
    REG_S   x28,  (28 * REGBYTES)(sp)
    REG_S   x29,  (29 * REGBYTES)(sp)
    REG_S   x30,  (30 * REGBYTES)(sp)
    REG_S   x31,  (31 * REGBYTES)(sp)

    csrr    t0, sepc
    csrr    t1, sstatus
    csrr    t2, scause
    csrr    t3, stval
    REG_S   t0,   (32 * REGBYTES)(sp)
    REG_S   t1,   (33 * REGBYTES)(sp)
    REG_S   t2,   (34 * REGBYTES)(sp)
    REG_S   t3,   (35 * REGBYTES)(sp)

    mv      a0, sp
    call    trapDispatch

    /* trapDispatch returns != 0 only when exiting U-mode back to enter_user_asm caller. */
    bnez    a0, .Lexit_user_mode

    REG_L   t0,   (32 * REGBYTES)(sp)
    REG_L   t1,   (33 * REGBYTES)(sp)
    csrw    sepc, t0
    csrw    sstatus, t1

    /* If returning to U-mode (SPP == 0), set sscratch = kernel sp before restoring user sp. */
    andi    t2, t1, (1 << 8)
    bnez    t2, .Lrestore_regs
    addi    t0, sp, (36 * REGBYTES)
    csrw    sscratch, t0

.Lrestore_regs:
    REG_L   x1,   (1 * REGBYTES)(sp)
    REG_L   x3,   (3 * REGBYTES)(sp)
    REG_L   x4,   (4 * REGBYTES)(sp)
    REG_L   x5,   (5 * REGBYTES)(sp)
    REG_L   x6,   (6 * REGBYTES)(sp)
    REG_L   x7,   (7 * REGBYTES)(sp)
    REG_L   x8,   (8 * REGBYTES)(sp)
    REG_L   x9,   (9 * REGBYTES)(sp)
    REG_L   x10,  (10 * REGBYTES)(sp)
    REG_L   x11,  (11 * REGBYTES)(sp)
    REG_L   x12,  (12 * REGBYTES)(sp)
    REG_L   x13,  (13 * REGBYTES)(sp)
    REG_L   x14,  (14 * REGBYTES)(sp)
    REG_L   x15,  (15 * REGBYTES)(sp)
    REG_L   x16,  (16 * REGBYTES)(sp)
    REG_L   x17,  (17 * REGBYTES)(sp)
    REG_L   x18,  (18 * REGBYTES)(sp)
    REG_L   x19,  (19 * REGBYTES)(sp)
    REG_L   x20,  (20 * REGBYTES)(sp)
    REG_L   x21,  (21 * REGBYTES)(sp)
    REG_L   x22,  (22 * REGBYTES)(sp)
    REG_L   x23,  (23 * REGBYTES)(sp)
    REG_L   x24,  (24 * REGBYTES)(sp)
    REG_L   x25,  (25 * REGBYTES)(sp)
    REG_L   x26,  (26 * REGBYTES)(sp)
    REG_L   x27,  (27 * REGBYTES)(sp)
    REG_L   x28,  (28 * REGBYTES)(sp)
    REG_L   x29,  (29 * REGBYTES)(sp)
    REG_L   x30,  (30 * REGBYTES)(sp)
    REG_L   x31,  (31 * REGBYTES)(sp)
    REG_L   x2,   (2 * REGBYTES)(sp)
    sret

.Lexit_user_mode:
    /* Discard TrapFrame -> sp now points to enter_user_asm's saved kernel frame. */
    addi    sp, sp, (36 * REGBYTES)
    tail    user_exit_return

.size trap_entry, . - trap_entry
