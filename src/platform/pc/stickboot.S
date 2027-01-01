/*
 * Starts TurboDOS-Zig from a USB stick (or any disk) on a PC with a BIOS.
 *
 * Sector 0 is the boot sector with a partition table, and sectors 1 to 15 are the
 * rest of this loader, in front of the first partition: so it stays when that is
 * formatted. The system is the file OSMASTER.SYS in the root directory of the
 * active partition (or of the first one with FAT), which is FAT16 or FAT32.
 * tools/mkstick.zig makes that file and a stick with it. The loader only reads,
 * and only from the drive that the BIOS started. It hands the kernel what QEMU's
 * `-kernel` does: 32-bit protected mode, and a PVH start-info block in %ebx
 * with the BIOS's memory map (see boot.S and pvh.zig).
 *
 *   0x01000  start-info block, memory map       0x02000  a sector of the FAT
 *   0x02200  a sector of a directory            0x02400  the partition's boot sector
 *   0x07C00  this code
 *   0x10000  32 KB of the file, before they are copied to their place
 *
 * The BIOS reads only to memory below 1 MiB, and the kernel goes above it. So
 * after each 32 KB this goes to protected mode for a moment, and back.
 */
#define STACK           0x7C00
#define STAGE2          0x7E00
#define STAGE2_SECTORS  15
#define INFO            0x1000
#define MODULE          0x1040          /* the kernel's SYSDSK: pvh.zig, BOOT_SECTOR */
#define MEMMAP          0x1100
#define FATBUF          0x2000
#define DIRBUF          0x2200
#define BOOTSEC         0x2400
#define PARTITIONS      0x7DBE
#define MAX_REGIONS     64
#define LOAD_SEG        0x1000
#define LOAD_PHYS       (LOAD_SEG << 4)
#define LOAD_END_KB     96              /* 0x18000 */
#define KERNEL_PHYS     0x100000
#define CHUNK           64              /* sectors: 32 KB, never across 64 KB */
#define MAX_FILE        (16 << 20)      /* also in uefiboot.zig and tools/mkstick.zig */
/* In front of the kernel in the file, one sector: also in tools/mkstick.zig. */
#define HEADER          512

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

    /* The partition table. mkstick.zig fills it in. */
    .org    0x1BE
    .org    0x1FE
    .word   0xAA55

/* ---- sector 1 ---- */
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

    call    find_volume
    call    find_file
    call    read_file

    cli
    lgdtl   gdt_ptr                 /* the BIOS may have its own */
    movl    %cr0, %eax
    orl     $1, %eax
    movl    %eax, %cr0
    ljmpl   $0x08, $protected

/* One sector, number %eax, to %di. */
read_sector:
    movw    $1, dap_count
    movw    %di, dap_offset
    movw    $0, dap_segment
    movl    %eax, dap_lba
    jmp     read

/* The active partition, or the first one, with a type of FAT. */
find_volume:
    movw    $PARTITIONS, %si
    movw    $4, %cx
    xorw    %bx, %bx
1:
    movb    4(%si), %al
    movw    $fat_types, %di
2:
    cmpb    $0, (%di)
    je      4f
    cmpb    (%di), %al
    je      3f
    incw    %di
    jmp     2b
3:
    testb   $0x80, (%si)
    jnz     5f
    testw   %bx, %bx
    jnz     4f
    movw    %si, %bx
4:
    addw    $16, %si
    loop    1b
    movw    %bx, %si
    testw   %si, %si
    jnz     5f
    movw    $msg_volume, %si
    jmp     fail
5:
    movl    8(%si), %ebp            /* its first sector */
    movl    %ebp, %eax
    movw    $DIRBUF, %di
    call    read_sector

    movw    $msg_volume, %si
    cmpw    $0xAA55, DIRBUF + 510
    jne     fail
    cmpw    $512, DIRBUF + 11
    jne     fail
    movzbl  DIRBUF + 13, %eax
    testl   %eax, %eax
    jz      fail
    movl    %eax, cluster_sectors
    movzwl  DIRBUF + 14, %eax
    addl    %eax, %ebp
    movl    %ebp, fat_start
    movzwl  DIRBUF + 22, %eax       /* 0: FAT32 */
    testl   %eax, %eax
    jnz     6f
    incw    is_fat32
    movl    DIRBUF + 44, %eax
    movl    %eax, cluster
    movl    DIRBUF + 36, %eax
6:
    movzbl  DIRBUF + 16, %ecx
    mull    %ecx
    addl    %eax, %ebp
    movl    %ebp, root_start
    movzwl  DIRBUF + 17, %eax
    shrl    $4, %eax
    movl    %eax, root_sectors
    addl    %eax, %ebp
    movl    %ebp, data_start
    cmpw    $0, is_fat32
    jne     7f

    movzwl  DIRBUF + 19, %eax       /* FAT12 has less than 4085 clusters */
    testl   %eax, %eax
    jnz     8f
    movl    DIRBUF + 32, %eax
8:
    addl    DIRBUF + 28, %eax
    subl    %ebp, %eax
    xorl    %edx, %edx
    divl    cluster_sectors
    cmpl    $4085, %eax
    jb      fail
7:
    movw    $DIRBUF, %si            /* the kernel finds its drive by this */
    movw    $BOOTSEC, %di
    movw    $256, %cx
    rep movsw
    ret

/* Leaves the file's first cluster in `cluster`, and its size. */
find_file:
    cmpw    $0, is_fat32
    jne     2f
    movl    root_start, %ebx
    movl    root_sectors, %ebp
    call    search
    jmp     no_file
2:
    call    cluster_start           /* the root directory is a chain */
    movl    %eax, %ebx
    movl    cluster_sectors, %ebp
    call    search
    call    next_cluster
    jnc     2b
no_file:
    movw    $msg_file, %si
    jmp     fail

/* Looks in %ebp sectors from %ebx. Returns to find_file's caller if it is there. */
search:
    movl    %ebx, %eax
    movw    $DIRBUF, %di
    call    read_sector
    movw    $DIRBUF, entry
1:
    movw    entry, %di
    cmpb    $0, (%di)               /* the end of the directory */
    je      no_file
    testb   $0x18, 11(%di)          /* a label, a directory, part of a long name */
    jnz     2f
    movw    $file_name, %si
    movw    $11, %cx
    repe cmpsb
    je      3f
2:
    addw    $32, entry
    cmpw    $DIRBUF + 512, entry
    jb      1b
    incl    %ebx
    decl    %ebp
    jnz     search
    ret
3:
    popw    %ax
    movw    entry, %di
    movw    20(%di), %ax
    cmpw    $0, is_fat32
    jne     4f
    xorw    %ax, %ax
4:
    shll    $16, %eax
    movw    26(%di), %ax
    movl    %eax, cluster
    movl    28(%di), %eax
    movl    %eax, file_size
    ret

/* The first sector of `cluster` to %eax. */
cluster_start:
    movl    cluster, %eax
    subl    $2, %eax
    jb      bad_chain
    mull    cluster_sectors
    addl    data_start, %eax
    ret
bad_chain:
    movw    $msg_chain, %si
    jmp     fail

/* Follows the FAT. Carry: that was the last one. */
next_cluster:
    movl    cluster, %eax
    movw    $7, %cx
    cmpw    $0, is_fat32
    jne     1f
    incw    %cx
1:
    movl    %eax, %edx
    shrl    %cl, %eax
    addl    fat_start, %eax
    cmpl    fat_cached, %eax
    je      2f
    movl    %eax, fat_cached
    pushl   %edx
    movw    $FATBUF, %di
    call    read_sector
    popl    %edx
2:
    movw    %dx, %bx
    cmpw    $0, is_fat32
    jne     3f
    andw    $255, %bx
    addw    %bx, %bx
    movzwl  FATBUF(%bx), %eax
    cmpl    $0xFFF8, %eax
    jmp     4f
3:
    andw    $127, %bx
    shlw    $2, %bx
    movl    FATBUF(%bx), %eax
    andl    $0x0FFFFFFF, %eax
    cmpl    $0x0FFFFFF8, %eax
4:
    movl    %eax, cluster
    cmc
    ret

read_file:
    movl    file_size, %eax
    movw    $msg_system, %si
    cmpl    $MAX_FILE, %eax
    ja      fail
    addl    $511, %eax
    shrl    $9, %eax
    jz      fail
    movl    %eax, sectors_left
1:
    call    cluster_start
    movl    %eax, next_lba
    movl    cluster_sectors, %ebp
2:
    /* As much as is left of the cluster, of the file, and of 32 KB in memory. */
    movl    $CHUNK, %eax
    movl    sectors_done, %ecx
    andl    $CHUNK - 1, %ecx
    subl    %ecx, %eax
    cmpl    %ebp, %eax
    jbe     3f
    movl    %ebp, %eax
3:
    cmpl    sectors_left, %eax
    jbe     4f
    movl    sectors_left, %eax
4:
    movw    %ax, dap_count
    movl    next_lba, %ecx
    movl    %ecx, dap_lba
    movw    $0, dap_offset
    movl    sectors_done, %ecx
    andl    $CHUNK - 1, %ecx
    shll    $5, %ecx
    addw    $LOAD_SEG, %cx
    movw    %cx, dap_segment
    pushl   %eax
    call    read
    popl    %eax
    addl    %eax, next_lba
    addl    %eax, sectors_done
    subl    %eax, %ebp
    subl    %eax, sectors_left
    jz      move_up
    testl   $CHUNK - 1, sectors_done
    jnz     5f
    call    move_up
5:
    testl   %ebp, %ebp
    jnz     2b
    call    next_cluster
    jnc     1b
    jmp     bad_chain

/* Takes the 32 KB at LOAD_PHYS, or the less that the file ends with, to their
   place above 1 MiB. Keeps %ebp. */
move_up:
    cmpl    $CHUNK, sectors_done
    ja      1f
    call    check_header
1:
    call    a20_on                  /* each time: a BIOS may turn it off */
    movw    $msg_dot, %si
    call    puts
    movl    sectors_done, %eax
    decl    %eax
    movl    %eax, %ecx
    andl    $CHUNK - 1, %ecx
    subl    %ecx, %eax              /* the first sector of these in the file */
    incl    %ecx
    shll    $9, %eax
    shll    $9, %ecx
    movl    $LOAD_PHYS, %esi
    leal    KERNEL_PHYS - HEADER(%eax), %edi
    testl   %eax, %eax
    jnz     2f
    addl    $HEADER, %esi           /* that one doesn't belong to the kernel */
    addl    $HEADER, %edi
    subl    $HEADER, %ecx
2:
    shrl    $2, %ecx
    cli
    lgdtl   gdt_ptr
    movl    %cr0, %eax
    orl     $1, %eax
    movl    %eax, %cr0
    ljmpl   $0x08, $3f
.code32
3:
    movw    $0x10, %ax
    movw    %ax, %ds
    movw    %ax, %es
    rep movsl
    movw    $0x20, %ax              /* 64 KB segments, as real mode has them */
    movw    %ax, %ds
    movw    %ax, %es
    movw    %ax, %ss
    ljmpw   $0x18, $4f
.code16
4:
    movl    %cr0, %eax
    andl    $0xFFFFFFFE, %eax
    movl    %eax, %cr0
    ljmpw   $0, $5f
5:
    xorw    %ax, %ax
    movw    %ax, %ds
    movw    %ax, %es
    movw    %ax, %ss
    sti
    ret

/* All of a file that mkstick.zig has made, and room for it? Before anything is
   written above 1 MiB. */
check_header:
    movw    $LOAD_SEG, %ax
    movw    %ax, %fs
    movw    $msg_system, %si
    cmpl    $0x425A4454, %fs:0      /* "TDZB" */
    jne     fail
    movl    %fs:4, %eax
    movl    %eax, kernel_bytes
    testl   %eax, %eax
    jz      fail
    movl    %fs:8, %edx
    movl    %edx, kernel_mem
    cmpl    %eax, %edx
    jb      fail
    addl    $HEADER, %eax
    cmpl    file_size, %eax
    jne     fail
    movl    %fs:12, %eax
    movl    %eax, kernel_entry

    /* One region with RAM from 1 MiB to the kernel's end. */
    movw    $msg_room, %si
    addl    $KERNEL_PHYS, %edx
    jc      fail
    movw    $MEMMAP, %di
    movl    regions, %ecx
1:
    cmpl    $1, 16(%di)
    jne     2f
    cmpl    $0, 4(%di)
    jne     2f
    movl    (%di), %eax
    cmpl    $KERNEL_PHYS, %eax
    ja      2f
    addl    8(%di), %eax
    movl    12(%di), %ebx
    adcl    $0, %ebx
    jnz     3f                      /* beyond 4 GiB */
    cmpl    %edx, %eax
    jae     3f
2:
    addw    $24, %di
    decl    %ecx
    jnz     1b
    jmp     fail
3:
    ret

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
    movl    kernel_bytes, %edi      /* the rest of its memory is zero */
    movl    kernel_mem, %ecx
    subl    %edi, %ecx
    addl    $KERNEL_PHYS, %edi
    xorl    %eax, %eax
    rep stosb

    movl    $INFO, %edi             /* hvm_start_info, version 1 */
    movl    $(MODULE - INFO + 32) / 4, %ecx
    rep stosl
    movl    $0x336EC578, INFO
    movl    $1, INFO + 4
    movl    $1, INFO + 12           /* one module */
    movl    $MODULE, INFO + 16
    movl    $BOOTSEC, MODULE
    movl    $512, MODULE + 8
    movl    $0x44535953, MODULE + 24        /* "SYSDSK" */
    movl    $0x4B53, MODULE + 28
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
    .quad   0x00009A000000FFFF      /* 16 bits, for the way back */
    .quad   0x000092000000FFFF
gdt_ptr:
    .word   . - gdt - 1
    .long   gdt
regions:
    .long   0
sectors_left:
    .long   0
sectors_done:
    .long   0
next_lba:
    .long   0
cluster:
    .long   0
cluster_sectors:
    .long   0
fat_start:
    .long   0
fat_cached:
    .long   0
root_start:
    .long   0
root_sectors:
    .long   0
data_start:
    .long   0
file_size:
    .long   0
kernel_bytes:
    .long   0
kernel_mem:
    .long   0
kernel_entry:
    .long   0
is_fat32:
    .word   0
entry:
    .word   0

fat_types:
    .byte   0x04, 0x06, 0x0B, 0x0C, 0x0E, 0
file_name:
    .ascii  "OSMASTERSYS"

msg_dot:
    .asciz  "."
msg_volume:
    .asciz  "\r\nNo partition with FAT16 or FAT32 on the stick.\r\n"
msg_file:
    .asciz  "\r\nNo OSMASTER.SYS in the root directory.\r\n"
msg_chain:
    .asciz  "\r\nThe FAT of the stick is damaged.\r\n"
msg_system:
    .asciz  "\r\nOSMASTER.SYS is not a system for this loader, or not complete.\r\n"
msg_cpu:
    .asciz  "\r\nThis needs a 64-bit CPU.\r\n"
msg_nx:
    .asciz  "\r\nPlease turn on Execution Prevention (NX) in the BIOS setup.\r\n"
msg_low:
    .asciz  "\r\nNot enough memory below 640 KB.\r\n"
msg_room:
    .asciz  "\r\nNot enough memory from 1 MB on for OSMASTER.SYS.\r\n"
msg_map:
    .asciz  "\r\nThe BIOS gives no memory map.\r\n"
msg_a20:
    .asciz  "\r\nCan't turn on address line 20.\r\n"

    .org    512 * (1 + STAGE2_SECTORS)

.section .note.GNU-stack, "", @progbits
