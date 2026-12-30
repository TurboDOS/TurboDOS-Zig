#include "asm.h"

.section .text.trap, "ax", @progbits
.balign 4
.global trap_entry
.type trap_entry, @function

/*
 * S-mode trap entry point (stvec direct mode).
 * Frame size = 36 * REGBYTES (288 bytes on RV64, 144 bytes on RV32) -> 16-byte aligned.
 * Layout matches csr.TrapFrame:
 *   [0..31]  x0..x31
 *   [32]     sepc
 *   [33]     sstatus
 *   [34]     scause
 *   [35]     stval
 */
trap_entry:
    addi    sp, sp, -(36 * REGBYTES)

    REG_S   zero, (0 * REGBYTES)(sp)
    REG_S   x1,   (1 * REGBYTES)(sp)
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

    /* Save pre-trap sp */
    addi    t0, sp, (36 * REGBYTES)
    REG_S   t0,   (2 * REGBYTES)(sp)

    /* Save trap CSRs */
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

    /* Restore sepc and sstatus (SIE stays 0 until sret restores SPIE) */
    REG_L   t0,   (32 * REGBYTES)(sp)
    REG_L   t1,   (33 * REGBYTES)(sp)
    csrw    sepc, t0
    csrw    sstatus, t1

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

    addi    sp, sp, (36 * REGBYTES)
    sret

.size trap_entry, . - trap_entry
