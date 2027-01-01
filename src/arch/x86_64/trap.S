/*
 * Interrupt, exception and system call entry, and entry to user mode.
 *
 * Vectors: 0..31 CPU exceptions, 32..47 the two 8259 PICs, 48 (INT 0x30)
 * system calls, 49 all others. The frame built here matches cpu.TrapFrame (24 quadwords).
 */
#define UCODE32     0x3B            /* cpu.SEL_UCODE32 */
#define FRAME_SIZE  (24 * 8)
#define FRAME_CS    (20 * 8)

.text

/* One 16-byte stub per vector. Some exceptions push an error code themselves. */
.global trap_stubs
.balign 16
trap_stubs:
.irp vec, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49
.balign 16
    .if (\vec != 8) && ((\vec < 10) || (\vec > 14)) && (\vec != 17) && (\vec != 21) && (\vec != 29) && (\vec != 30)
    pushq   $0
    .endif
    pushq   $\vec
    jmp     trap_common
.endr

.type trap_common, @function
trap_common:
    pushq   %rax
    pushq   %rbx
    pushq   %rcx
    pushq   %rdx
    pushq   %rsi
    pushq   %rdi
    pushq   %rbp
    pushq   %r8
    pushq   %r9
    pushq   %r10
    pushq   %r11
    pushq   %r12
    pushq   %r13
    pushq   %r14
    pushq   %r15
    subq    $16, %rsp
    cld
    /* 64-bit code ignores DS and ES, but a .386 program needs its own back:
       another session's program may run before this trap returns. */
    cmpw    $UCODE32, FRAME_CS(%rsp)
    jne     1f
    movw    %ds, 0(%rsp)
    movw    %es, 2(%rsp)
    movw    %fs, 4(%rsp)
    movw    %gs, 6(%rsp)
1:
    movq    %rsp, %rdi
    call    trapDispatch

    /* Non-zero only when a program ends: go back to enter_user_asm's caller. */
    testq   %rax, %rax
    jnz     user_exit_return

    cmpw    $UCODE32, FRAME_CS(%rsp)
    jne     2f
    movw    0(%rsp), %ds
    movw    2(%rsp), %es
    movw    4(%rsp), %fs
    movw    6(%rsp), %gs
2:
    addq    $16, %rsp
    popq    %r15
    popq    %r14
    popq    %r13
    popq    %r12
    popq    %r11
    popq    %r10
    popq    %r9
    popq    %r8
    popq    %rbp
    popq    %rdi
    popq    %rsi
    popq    %rdx
    popq    %rcx
    popq    %rbx
    popq    %rax
    addq    $16, %rsp
    iretq
.size trap_common, . - trap_common

/*
 * void enter_user_asm(entry, user_sp, *tss_rsp0, cs, ss, data_sel)
 * Saves the callee-saved registers, makes this stack the one that traps from
 * the program use, resets x87/SSE state and starts the program at `entry`.
 * DS, ES, FS and GS get data_sel. Called with interrupts off.
 */
.global enter_user_asm
.type enter_user_asm, @function
enter_user_asm:
    pushq   %rbx
    pushq   %rbp
    pushq   %r12
    pushq   %r13
    pushq   %r14
    pushq   %r15
    subq    $8, %rsp                /* 16-byte aligned: the CPU aligns rsp0 */
    movq    %rsp, (%rdx)

    fxrstor64 initial_fp_state(%rip)

    movl    %r9d, %ds
    movl    %r9d, %es
    movl    %r9d, %fs
    movl    %r9d, %gs

    pushq   %r8                     /* SS */
    pushq   %rsi
    pushq   $0x202                  /* interrupts on, IOPL 0 */
    pushq   %rcx                    /* CS */
    pushq   %rdi

    xorl    %eax, %eax
    xorl    %ebx, %ebx
    xorl    %ecx, %ecx
    xorl    %edx, %edx
    xorl    %esi, %esi
    xorl    %edi, %edi
    xorl    %ebp, %ebp
    xorl    %r8d, %r8d
    xorl    %r9d, %r9d
    xorl    %r10d, %r10d
    xorl    %r11d, %r11d
    xorl    %r12d, %r12d
    xorl    %r13d, %r13d
    xorl    %r14d, %r14d
    xorl    %r15d, %r15d
    iretq
.size enter_user_asm, . - enter_user_asm

/* %rsp = the program's trap frame, right below what enter_user_asm saved. */
.type user_exit_return, @function
user_exit_return:
    addq    $(FRAME_SIZE + 8), %rsp
    popq    %r15
    popq    %r14
    popq    %r13
    popq    %r12
    popq    %rbp
    popq    %rbx
    ret
.size user_exit_return, . - user_exit_return

.global save_user_fp
.type save_user_fp, @function
save_user_fp:
    fxsave64 (%rdi)
    ret
.size save_user_fp, . - save_user_fp

.global restore_user_fp
.type restore_user_fp, @function
restore_user_fp:
    fxrstor64 (%rdi)
    ret
.size restore_user_fp, . - restore_user_fp

.global clear_user_fp
.type clear_user_fp, @function
clear_user_fp:
    fxrstor64 initial_fp_state(%rip)
    ret
.size clear_user_fp, . - clear_user_fp

.section .rodata
.balign 16
initial_fp_state:
    .word   0x037F                  /* FCW: all x87 exceptions masked */
    .skip   22
    .long   0x1F80                  /* MXCSR: all SSE exceptions masked */
    .skip   484

.section .note.GNU-stack, "", @progbits
