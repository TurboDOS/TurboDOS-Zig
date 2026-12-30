/* User-mode entry point (ring 3, linked at 0x0040_0000). Uses no x87 or SSE
   register, so FPCHECK sees the state the kernel set. */
.section .text.init, "ax", @progbits
.global _start
.type _start, @function
_start:
    andq    $-16, %rsp
    movl    $__bss_start, %edi
    movl    $__bss_end, %ecx
    subl    %edi, %ecx
    xorl    %eax, %eax
    rep stosb
    call    main
    movq    %rax, %rdi
    xorl    %eax, %eax
    int     $0x30
1:
    jmp     1b
.size _start, . - _start

.section .note.GNU-stack, "", @progbits
