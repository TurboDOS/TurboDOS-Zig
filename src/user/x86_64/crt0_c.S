.section .text.init, "ax", @progbits
.global _start
.type _start, @function

/*
 * C user-mode entry point (ring 3, linked at 0x0040_0000).
 * Aligns stack, clears .bss, and transfers control to __libc_start().
 */
_start:
    andq    $-16, %rsp
    leaq    __bss_start(%rip), %rdi
    leaq    __bss_end(%rip), %rcx
    subq    %rdi, %rcx
    xorl    %eax, %eax
    rep stosb
    call    __libc_start
    xorl    %eax, %eax
    int     $0x30
1:
    jmp     1b

.size _start, . - _start

.section .note.GNU-stack, "", @progbits
