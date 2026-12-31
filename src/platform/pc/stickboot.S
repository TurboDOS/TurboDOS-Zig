/*
 * Starts TurboDOS-Zig from a USB stick (or any disk) on a PC with a BIOS.
 *
 * Sector 0 is the boot sector with a partition table, sectors 1 to 6 the rest
 * of this loader, and from sector KERNEL_LBA the kernel as it lies in memory
 * from 1 MiB (tools/mkstick.zig puts them together). The loader only reads, and
 * only from the drive that the BIOS started. It hands the kernel what QEMU's
 * `-kernel` does: 32-bit protected mode, and a PVH start-info block in %ebx
 * with the BIOS's memory map (see boot.S and pvh.zig).
 *
 *   0x07C00  this code            0x09000  start-info block, memory map
 *   0x10000  the kernel, until it is copied to 1 MiB (at most 512 KB)
 */
#define STACK           0x7C00
#define STAGE2          0x7E00
#define STAGE2_SECTORS  6
#define INFO            0x9000
#define MEMMAP          0x9100
#define MAX_REGIONS     64
#define LOAD_SEG        0x1000
#define LOAD_END_KB     576             /* 0x90000 */
#define KERNEL_PHYS     0x100000
#define KERNEL_LBA      2048            /* also in tools/mkstick.zig */
#define CHUNK           64              /* sectors: 32 KB, never across 64 KB */

.section .text, "ax", @progbits
.code16
.global _start
_start:
    ljmpw   $0, $1f
1:
    cli
    xorw    %ax, %ax
    movw    %ax, %ds
    movw    %ax, %es
    movw    %ax, %ss
    movw    $STACK, %sp
    sti
    cld
    movb    %dl, drive

    movw    $0x0003, %ax            /* 80 x 25 text */
    int     $0x10
    movw    $msg_start, %si
    call    puts

    movb    $0x41, %ah              /* BIOS reads by sector number? */
    movw    $0x55AA, %bx
    movb    drive, %dl
    int     $0x13
    jc      no_lba
    cmpw    $0xAA55, %bx
    jne     no_lba
    testb   $1, %cl
    jz      no_lba

    movw    $STAGE2_SECTORS, dap_count
    movw    $STAGE2, dap_offset
    movl    $1, dap_lba
    call    read
    jmp     stage2

no_lba:
    movw    $msg_lba, %si
/* Prints %si and stops. */
fail:
    call    puts
1:
    hlt
    jmp     1b

puts:
    lodsb
    testb   %al, %al
    jz      1f
    movb    $0x0E, %ah
    movw    $7, %bx
    int     $0x10
    jmp     puts
1:
    ret

/* Reads what `dap` says. Tries five times, then gives up. */
read:
    movw    $5, tries
1:
    pushw   dap_count               /* the BIOS may change it */
    movb    $0x42, %ah
    movb    drive, %dl
    movw    $dap, %si
    int     $0x13
    popw    dap_count
    jnc     2f
    movb    %ah, disk_status
    decw    tries
    jz      3f
    xorw    %ax, %ax                /* reset the drive */
    movb    drive, %dl
    int     $0x13
    jmp     1b
2:
    ret
3:
    movb    disk_status, %al
    movw    $msg_disk + DISK_DIGITS, %di
    call    hex
    movw    $msg_disk, %si
    jmp     fail

/* %al as two hex digits to %di. */
hex:
    movb    %al, %ah
    shrb    $4, %al
    call    1f
    movb    %ah, %al
    andb    $15, %al
1:
    cmpb    $10, %al
    jb      2f
    addb    $7, %al
2:
    addb    $'0', %al
    stosb
    ret

.balign 4
dap:
    .byte   16, 0
dap_count:
    .word   0
dap_offset:
    .word   0
dap_segment:
    .word   0
dap_lba:
    .long   0, 0
tries:
    .word   0
drive:
    .byte   0
disk_status:
    .byte   0

msg_start:
    .asciz  "TurboDOS-Zig "
msg_lba:
    .asciz  "\r\nThis BIOS can't read the stick by sector number.\r\n"
msg_disk:
    .ascii  "\r\nRead error "
.set DISK_DIGITS, . - msg_disk
    .asciz  "xx from the stick.\r\n"

    /* The partition table: some BIOSes start a stick only if one is there.
       One active partition with the kernel, of a type that no system opens.
       mkstick.zig fills in its size. */
    .org    0x1BE
    .byte   0x80, 0xFE, 0xFF, 0xFF, 0xDA, 0xFE, 0xFF, 0xFF
    .long   KERNEL_LBA, 0
    .org    0x1FE
    .word   0xAA55

/* ---- sector 1 ---- */
    /* mkstick.zig fills these in. */
    .ascii  "TDZB"
kernel_bytes:
    .long   0                       /* in the image */
kernel_mem:
    .long   0                       /* in memory: the rest is zero */
kernel_entry:
    .long   0

stage2:
    /* A 64-bit CPU, with the execute-disable bit that the kernel uses? */
    movl    $0x80000000, %eax
    cpuid
    movw    $msg_cpu, %si
    cmpl    $0x80000001, %eax
    jb      fail
    movl    $0x80000001, %eax
    cpuid
    movw    $msg_cpu, %si
    btl     $29, %edx
    jnc     fail
    movw    $msg_nx, %si
    btl     $20, %edx
    jnc     fail

    int     $0x12                   /* KB of memory below 640 KB */
    movw    $msg_low, %si
    cmpw    $LOAD_END_KB, %ax
    jb      fail

    call    memory_map

    /* Read the kernel, 32 KB at a time. */
    movw    $0, dap_offset
    movw    $LOAD_SEG, dap_segment
    movl    $KERNEL_LBA, dap_lba
    movl    kernel_bytes, %eax
    addl    $511, %eax
    shrl    $9, %eax
    movl    %eax, sectors_left
1:
    movl    sectors_left, %eax
    testl   %eax, %eax
    jz      3f
    cmpl    $CHUNK, %eax
    jbe     2f
    movl    $CHUNK, %eax
2:
    movw    %ax, dap_count
    call    read
    movzwl  dap_count, %eax
    subl    %eax, sectors_left
    addl    %eax, dap_lba
    addw    $CHUNK * 32, dap_segment
    movw    $msg_dot, %si
    call    puts
    jmp     1b
3:
    call    a20_on

    cli
    lgdtl   gdt_ptr
    movl    %cr0, %eax
    orl     $1, %eax
    movl    %eax, %cr0
    ljmpl   $0x08, $protected

/* The BIOS's memory map, in the layout of PVH: 24 bytes for each region. */
memory_map:
    movw    $MEMMAP, %di
    xorl    %ebx, %ebx
1:
    movl    $0xE820, %eax
    movl    $0x534D4150, %edx       /* "SMAP" */
    movl    $20, %ecx
    int     $0x15
    jc      2f
    cmpl    $0x534D4150, %eax
    jne     2f
    movl    $0, 20(%di)
    addw    $24, %di
    incl    regions
    cmpl    $MAX_REGIONS, regions
    je      2f
    testl   %ebx, %ebx
    jnz     1b
2:
    cmpl    $0, regions
    movw    $msg_map, %si
    je      fail
    ret

/* Address line 20, off on some PCs for programs of 1981. */
a20_on:
    call    a20_test
    jne     1f
    movw    $0x2401, %ax
    int     $0x15
    call    a20_test
    jne     1f
    inb     $0x92, %al
    orb     $2, %al
    andb    $0xFE, %al
    outb    %al, $0x92
    call    a20_test
    movw    $msg_a20, %si
    je      fail
1:
    ret

/* Not equal: it is on, so 1 MiB + 0x500 is not the same place as 0x500. */
a20_test:
    pushw   %ds
    movw    $0xFFFF, %ax
    movw    %ax, %ds
    movw    %ds:0x0510, %ax
    notw    %ax
    movw    %ax, %es:0x0500
    cmpw    %ds:0x0510, %ax
    popw    %ds
    ret

.code32
protected:
    movw    $0x10, %ax
    movw    %ax, %ds
    movw    %ax, %es
    movw    %ax, %ss
    movw    %ax, %fs
    movw    %ax, %gs
    movl    $STACK, %esp
    cld
    movl    $(LOAD_SEG << 4), %esi
    movl    $KERNEL_PHYS, %edi
    movl    kernel_bytes, %ecx
    rep movsb
    movl    kernel_mem, %ecx
    subl    kernel_bytes, %ecx
    xorl    %eax, %eax
    rep stosb

    movl    $INFO, %edi             /* hvm_start_info, version 1 */
    movl    $14, %ecx
    rep stosl
    movl    $0x336EC578, INFO
    movl    $1, INFO + 4
    movl    $MEMMAP, INFO + 40
    movl    regions, %eax
    movl    %eax, INFO + 48
    movl    $INFO, %ebx
    jmpl    *kernel_entry

.balign 8
gdt:
    .quad   0
    .quad   0x00CF9A000000FFFF
    .quad   0x00CF92000000FFFF
gdt_ptr:
    .word   . - gdt - 1
    .long   gdt
regions:
    .long   0
sectors_left:
    .long   0

msg_dot:
    .asciz  "."
msg_cpu:
    .asciz  "\r\nThis needs a 64-bit CPU.\r\n"
msg_nx:
    .asciz  "\r\nPlease turn on Execution Prevention (NX) in the BIOS setup.\r\n"
msg_low:
    .asciz  "\r\nNot enough memory below 640 KB.\r\n"
msg_map:
    .asciz  "\r\nThe BIOS gives no memory map.\r\n"
msg_a20:
    .asciz  "\r\nCan't turn on address line 20.\r\n"

    .org    512 * (1 + STAGE2_SECTORS)

.section .note.GNU-stack, "", @progbits
