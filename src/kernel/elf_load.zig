//! Static ELF64 / ELF32 Program Loader (`src/kernel/elf_load.zig`).
//!
//! Strictly CPU- and board-independent: reads `.R64`/`.R32` executables via
//! `osntry` (`C-20` sequential 128-byte records) and writes segments into the
//! active U-mode address space solely via `hal.copyToUser` + `hal.fenceI`.

const std = @import("std");
const hal = @import("hal");
const memmgr = @import("memmgr.zig");
const netreq = @import("netreq.zig");
const osntry = @import("osntry.zig");

pub const TPA_BASE: usize = 0x0040_0000;
pub const BASE_PAGE_ADDR: usize = 0x0000_1000;

pub const ELFCLASS32: u8 = 1;
pub const ELFCLASS64: u8 = 2;
pub const ELFDATA2LSB: u8 = 1;
pub const EV_CURRENT: u8 = 1;
pub const ET_EXEC: u16 = 2;
pub const EM_RISCV: u16 = 243;
pub const PT_LOAD: u32 = 1;

pub const Elf32Ehdr = extern struct {
    e_ident: [16]u8,
    e_type: u16,
    e_machine: u16,
    e_version: u32,
    e_entry: u32,
    e_phoff: u32,
    e_shoff: u32,
    e_flags: u32,
    e_ehsize: u16,
    e_phentsize: u16,
    e_phnum: u16,
    e_shentsize: u16,
    e_shnum: u16,
    e_shstrndx: u16,
};

pub const Elf64Ehdr = extern struct {
    e_ident: [16]u8,
    e_type: u16,
    e_machine: u16,
    e_version: u32,
    e_entry: u64,
    e_phoff: u64,
    e_shoff: u64,
    e_flags: u32,
    e_ehsize: u16,
    e_phentsize: u16,
    e_phnum: u16,
    e_shentsize: u16,
    e_shnum: u16,
    e_shstrndx: u16,
};

pub const Elf32Phdr = extern struct {
    p_type: u32,
    p_offset: u32,
    p_vaddr: u32,
    p_paddr: u32,
    p_filesz: u32,
    p_memsz: u32,
    p_flags: u32,
    p_align: u32,
};

pub const Elf64Phdr = extern struct {
    p_type: u32,
    p_flags: u32,
    p_offset: u64,
    p_vaddr: u64,
    p_paddr: u64,
    p_filesz: u64,
    p_memsz: u64,
    p_align: u64,
};

comptime {
    if (@sizeOf(Elf32Ehdr) != 52) @compileError("Elf32Ehdr must be 52 bytes");
    if (@sizeOf(Elf64Ehdr) != 64) @compileError("Elf64Ehdr must be 64 bytes");
    if (@sizeOf(Elf32Phdr) != 32) @compileError("Elf32Phdr must be 32 bytes");
    if (@sizeOf(Elf64Phdr) != 56) @compileError("Elf64Phdr must be 56 bytes");
}

pub const Ehdr = if (@sizeOf(usize) == 8) Elf64Ehdr else Elf32Ehdr;
pub const Phdr = if (@sizeOf(usize) == 8) Elf64Phdr else Elf32Phdr;
const EXPECTED_CLASS: u8 = if (@sizeOf(usize) == 8) ELFCLASS64 else ELFCLASS32;

pub const LoadError = error{
    OutOfMemory,
    InvalidElf,
    TruncatedElf,
    SegmentOutOfRange,
    UserCopyFailed,
};

fn closeFcbQuiet(fcb: *[36]u8) void {
    var regs: netreq.Regs = .{ .cl = 16 };
    netreq.callCFunction(&regs, fcb, null, null) catch {};
}

fn zeroUserRange(user_addr: usize, len: usize) LoadError!void {
    const zeros: [256]u8 = @splat(0);
    var off: usize = 0;
    while (off < len) {
        const chunk: usize = @min(zeros.len, len - off);
        if (!hal.copyToUser(user_addr + off, zeros[0..chunk])) {
            return error.UserCopyFailed;
        }
        off += chunk;
    }
}

/// Loads an already-opened static ELF executable FCB into the active user TPA,
/// closes the FCB (`C-16`), flushes instruction cache (`hal.fenceI()`), and
/// returns the validated entry point address.
pub fn loadFromOpenFcb(fcb: *[36]u8, tpa_size: usize) (LoadError || osntry.Error)!usize {
    defer closeFcbQuiet(fcb);

    const tpa_end = std.math.add(usize, TPA_BASE, tpa_size) catch return error.SegmentOutOfRange;

    const hdr_page = memmgr.allocPages(1) orelse return error.OutOfMemory;
    defer memmgr.freePages(hdr_page, 1);
    const hdr_buf = hdr_page[0..memmgr.PAGE_SIZE];

    var hdr_len: usize = 0;
    var stream_pos: u64 = 0;
    var cur_rec: [128]u8 = undefined;
    var cur_rec_start: u64 = 0;

    // Read up to 4 KB (32 sequential 128-byte records) for ELF header + program headers.
    const dma = osntry.dmaBuf();
    while (hdr_len < hdr_buf.len) {
        try osntry.checkAbort();
        const rc = try osntry.fReadSeq(fcb);
        if (rc != 0) break;
        @memcpy(cur_rec[0..128], dma);
        @memcpy(hdr_buf[hdr_len .. hdr_len + 128], dma);
        cur_rec_start = stream_pos;
        stream_pos += 128;
        hdr_len += 128;
    }

    if (hdr_len < @sizeOf(Ehdr)) return error.TruncatedElf;

    var ehdr: Ehdr = undefined;
    @memcpy(std.mem.asBytes(&ehdr), hdr_buf[0..@sizeOf(Ehdr)]);

    if (!std.mem.eql(u8, ehdr.e_ident[0..4], "\x7fELF")) return error.InvalidElf;
    if (ehdr.e_ident[4] != EXPECTED_CLASS) return error.InvalidElf;
    if (ehdr.e_ident[5] != ELFDATA2LSB or ehdr.e_ident[6] != EV_CURRENT) return error.InvalidElf;
    if (ehdr.e_type != ET_EXEC or ehdr.e_machine != EM_RISCV or ehdr.e_version != 1) return error.InvalidElf;
    if (ehdr.e_phentsize != @sizeOf(Phdr) or ehdr.e_phnum == 0) return error.InvalidElf;

    const ph_bytes = std.math.mul(u64, ehdr.e_phnum, @sizeOf(Phdr)) catch return error.InvalidElf;
    const ph_end = std.math.add(u64, ehdr.e_phoff, ph_bytes) catch return error.InvalidElf;
    if (ph_end > hdr_len) return error.InvalidElf;

    if (ehdr.e_entry < TPA_BASE or ehdr.e_entry >= tpa_end) return error.SegmentOutOfRange;

    var loaded_any = false;
    var pi: usize = 0;
    while (pi < ehdr.e_phnum) : (pi += 1) {
        try osntry.checkAbort();
        const ph_off: usize = @intCast(ehdr.e_phoff + @as(u64, pi) * @sizeOf(Phdr));
        var ph: Phdr = undefined;
        @memcpy(std.mem.asBytes(&ph), hdr_buf[ph_off .. ph_off + @sizeOf(Phdr)]);

        if (ph.p_type != PT_LOAD) continue;
        if (ph.p_filesz > ph.p_memsz) return error.InvalidElf;
        if (ph.p_memsz == 0) continue;

        if (ph.p_vaddr < TPA_BASE) return error.SegmentOutOfRange;
        if (ph.p_vaddr > std.math.maxInt(usize) or ph.p_memsz > std.math.maxInt(usize)) {
            return error.SegmentOutOfRange;
        }
        const vaddr: usize = @intCast(ph.p_vaddr);
        const memsz: usize = @intCast(ph.p_memsz);
        const filesz: usize = @intCast(ph.p_filesz);
        const seg_end = std.math.add(usize, vaddr, memsz) catch return error.SegmentOutOfRange;
        if (seg_end > tpa_end) return error.SegmentOutOfRange;

        loaded_any = true;
        const file_end = std.math.add(u64, ph.p_offset, ph.p_filesz) catch return error.InvalidElf;
        var cur_off: u64 = ph.p_offset;

        // Rewind if a segment starts before the currently buffered record.
        if (cur_off < file_end and cur_off < cur_rec_start and cur_off >= hdr_len) {
            fcb[12] = 0;
            fcb[32] = 0;
            stream_pos = 0;
            cur_rec_start = 0;
        }

        while (cur_off < file_end) {
            try osntry.checkAbort();
            const seg_rel: usize = @intCast(cur_off - ph.p_offset);
            const dst_addr = vaddr + seg_rel;

            if (cur_off < hdr_len) {
                const avail: usize = @intCast(@min(@as(u64, hdr_len), file_end) - cur_off);
                const src_start: usize = @intCast(cur_off);
                if (!hal.copyToUser(dst_addr, hdr_buf[src_start .. src_start + avail])) {
                    return error.UserCopyFailed;
                }
                cur_off += avail;
                continue;
            }

            if (cur_off >= cur_rec_start and cur_off < stream_pos) {
                const rec_off: usize = @intCast(cur_off - cur_rec_start);
                const avail: usize = @intCast(@min(stream_pos, file_end) - cur_off);
                if (!hal.copyToUser(dst_addr, cur_rec[rec_off .. rec_off + avail])) {
                    return error.UserCopyFailed;
                }
                cur_off += avail;
                continue;
            }

            // Advance sequential C-20 stream until cur_off falls inside [cur_rec_start, stream_pos).
            const rc = try osntry.fReadSeq(fcb);
            if (rc != 0) return error.TruncatedElf;
            @memcpy(cur_rec[0..128], dma);
            cur_rec_start = stream_pos;
            stream_pos += 128;
        }

        if (memsz > filesz) {
            try zeroUserRange(vaddr + filesz, memsz - filesz);
        }
    }

    if (!loaded_any) return error.InvalidElf;

    hal.fenceI();
    return @intCast(ehdr.e_entry);
}
