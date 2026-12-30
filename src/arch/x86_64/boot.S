/*
 * PC entry point: PVH direct boot (`qemu-system-x86_64 -kernel`).
 *
 * The loader finds `_start` through the Xen PHYS32_ENTRY note and calls it in
 * 32-bit protected mode, paging off, with %ebx = physical address of the
 * hvm_start_info block (memory map). This code clears .bss, builds the kernel
 * page tables, enters long mode and calls kmain(0, hvm_start_info).
 *
 * Kernel address space (PML4 entry 511, shared by every user address space):
 *   0xFFFFFFFF80000000 + phys   RAM, first 1 GiB, 2 MiB pages
 *   0xFFFFFFFFC0000000          physical 3..4 GiB (PCI BARs), uncached
 */
#define KOFF 0xFFFFFFFF80000000

.section .note.pvh, "a", @note
.balign 4
    .long   4               /* name size */
    .long   8               /* descriptor size */
    .long   18              /* XEN_ELFNOTE_PHYS32_ENTRY */
    .asciz  "Xen"
    .quad   _start - KOFF

.section .text.boot, "ax", @progbits
.code32
.global _start
.type _start, @function
_start:
    cli
    cld
    movl    %ebx, %ebp

    movl    $(__bss_start - KOFF), %edi
    movl    $(__bss_end - KOFF), %ecx
    subl    %edi, %ecx
    shrl    $2, %ecx
    xorl    %eax, %eax
    rep stosl

    /* PML4[0] (identity, only until the jump) and PML4[511] share one PDPT. */
    movl    $(boot_pdpt - KOFF + 3), %eax
    movl    %eax, (kernel_pml4 - KOFF)
    movl    %eax, (kernel_pml4 - KOFF + 511 * 8)
    movl    $(boot_pd_ram - KOFF + 3), %eax
    movl    %eax, (boot_pdpt - KOFF)
    movl    %eax, (boot_pdpt - KOFF + 510 * 8)
    movl    $(boot_pd_mmio - KOFF + 3), %eax
    movl    %eax, (boot_pdpt - KOFF + 511 * 8)

    xorl    %ecx, %ecx
    movl    $0x00000083, %eax       /* present, writable, 2 MiB */
    movl    $0xC000009B, %edx       /* the same, uncached (PCD, PWT) */
1:
    movl    %eax, (boot_pd_ram - KOFF)(,%ecx,8)
    movl    %edx, (boot_pd_mmio - KOFF)(,%ecx,8)
    addl    $0x200000, %eax
    addl    $0x200000, %edx
    incl    %ecx
    cmpl    $512, %ecx
    jne     1b

    movl    %cr4, %eax
    orl     $0x620, %eax            /* PAE, OSFXSR, OSXMMEXCPT */
    movl    %eax, %cr4
    movl    $(kernel_pml4 - KOFF), %eax
    movl    %eax, %cr3
    movl    $0xC0000080, %ecx       /* EFER */
    rdmsr
    orl     $0x900, %eax            /* LME, NXE */
    wrmsr
    movl    %cr0, %eax
    andl    $0xFFFFFFF3, %eax       /* EM, TS off: programs may use SSE2 */
    orl     $0x80010022, %eax       /* PG, WP, NE, MP */
    movl    %eax, %cr0

    lgdt    (boot_gdt_ptr - KOFF)
    ljmpl   $0x08, $(2f - KOFF)

.code64
2:
    movabsq $3f, %rax
    jmpq    *%rax
3:
    movl    $0x10, %eax
    movl    %eax, %ss
    xorl    %eax, %eax
    movl    %eax, %ds
    movl    %eax, %es
    movl    %eax, %fs
    movl    %eax, %gs
    movq    $__stack_top, %rsp
    movq    $0, kernel_pml4(%rip)   /* drop the identity map: NULL now faults */
    movq    $0, boot_pdpt(%rip)     /* and its alias at 0xFFFFFF8000000000 */
    movq    %cr3, %rax
    movq    %rax, %cr3

    xorl    %edi, %edi
    movl    %ebp, %esi
    xorl    %ebp, %ebp
    call    kmain
4:
    cli
    hlt
    jmp     4b
.size _start, . - _start

.balign 8
boot_gdt:
    .quad   0
    .quad   0x00AF9A000000FFFF      /* 0x08 kernel code, 64-bit */
    .quad   0x00CF92000000FFFF      /* 0x10 kernel data */
boot_gdt_ptr:
    .word   . - boot_gdt - 1
    .long   boot_gdt - KOFF

.section .bss.pagetables, "aw", @nobits
.balign 4096
.global kernel_pml4
kernel_pml4:    .skip 4096
boot_pdpt:      .skip 4096
boot_pd_ram:    .skip 4096
boot_pd_mmio:   .skip 4096

.section .note.GNU-stack, "", @progbits
