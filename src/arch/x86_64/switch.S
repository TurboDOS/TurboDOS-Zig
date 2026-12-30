/* void context_switch(Context *from, const Context *to) */
.text
.balign 16
.global context_switch
.type context_switch, @function
context_switch:
    pushq   %rbx
    pushq   %rbp
    pushq   %r12
    pushq   %r13
    pushq   %r14
    pushq   %r15
    movq    %rsp, (%rdi)
    movq    (%rsi), %rsp
    popq    %r15
    popq    %r14
    popq    %r13
    popq    %r12
    popq    %rbp
    popq    %rbx
    ret
.size context_switch, . - context_switch

/* First run of a process: rbx = entry, r12 = arg (see context.zig). */
.balign 16
.global process_entry_trampoline
.type process_entry_trampoline, @function
process_entry_trampoline:
    sti
    movq    %r12, %rdi
    call    *%rbx
    call    dspchr_process_exit
1:
    hlt
    jmp     1b
.size process_entry_trampoline, . - process_entry_trampoline

.section .note.GNU-stack, "", @progbits
