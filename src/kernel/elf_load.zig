//! Static ELF64 / ELF32 Program Loader (`src/kernel/elf_load.zig`).
//!
//! Strictly CPU- and board-independent: reads `.R64`/`.R32` executables via
//! `osntry` (`C-20` sequential 128-byte records) and writes segments into the
//! active U-mode address space solely via `hal.copyToUser` + `hal.fenceI`.

const std = @import("std");
const builtin = @import("builtin");

const hal = if (builtin.is_test) struct {} else @import("hal");
const memmgr = if (builtin.is_test) struct {} else @import("memmgr.zig");
const netreq = if (builtin.is_test) struct {} else @import("netreq.zig");
const osntry = if (builtin.is_test) struct {} else @import("osntry.zig");

pub const TPA_BASE: usize = 0x0040_0000;
pub const BASE_PAGE_ADDR: usize = 0x0000_1000;
/// After the base page: the length (16 bits) and the text of the whole command line
/// after the command, up to 1,023 characters.
pub const TAIL: usize = BASE_PAGE_ADDR + 0x100;

pub const Ehdr = if (@sizeOf(usize) == 8) std.elf.Elf64.Ehdr else std.elf.Elf32.Ehdr;
pub const Phdr = if (@sizeOf(usize) == 8) std.elf.Elf64.Phdr else std.elf.Elf32.Phdr;
const EXPECTED_CLASS: std.elf.CLASS = @enumFromInt(if (@sizeOf(usize) == 8) std.elf.ELFCLASS64 else std.elf.ELFCLASS32);
const EXPECTED_MACHINE: std.elf.EM = switch (builtin.cpu.arch) {
    .riscv32, .riscv64 => .RISCV,
    .x86_64 => .X86_64,
    .aarch64 => .AARCH64,
    else => @compileError("elf_load: unknown CPU"),
};
const EXPECTED_DATA: std.elf.DATA = @enumFromInt(std.elf.ELFDATA2LSB);

pub const LoadError = error{
    OutOfMemory,
    InvalidElf,
    TruncatedElf,
    SegmentOutOfRange,
    UserCopyFailed,
};

/// Rewinds an open FCB to byte 0 by resetting extent (`EX`), module (`S2`), and
/// current record (`CR`) so sequential `C-20` reads restart from record 0.
pub fn rewindFcb(fcb: *[36]u8) void {
    fcb[12] = 0; // EX
    fcb[14] = 0; // S2 (files >= 512 KB)
    fcb[32] = 0; // CR
}

/// Does this look like a program for this kernel? The loader checks the rest.
pub fn isForThisCpu(start: []const u8) bool {
    if (start.len < @sizeOf(Ehdr)) return false;
    const ehdr = std.mem.bytesToValue(Ehdr, start[0..@sizeOf(Ehdr)]);
    return std.mem.eql(u8, &ehdr.ident.magic, std.elf.MAGIC) and
        ehdr.ident.class == EXPECTED_CLASS and ehdr.machine == EXPECTED_MACHINE;
}

pub fn validateHeaderTyped(
    comptime HeaderT: type,
    comptime PhdrT: type,
    expected_class: std.elf.CLASS,
    hdr_buf: []const u8,
    tpa_size: usize,
) LoadError!HeaderT {
    if (hdr_buf.len < @sizeOf(HeaderT)) return error.TruncatedElf;

    var ehdr: HeaderT = undefined;
    @memcpy(std.mem.asBytes(&ehdr), hdr_buf[0..@sizeOf(HeaderT)]);

    if (!std.mem.eql(u8, &ehdr.ident.magic, std.elf.MAGIC)) return error.InvalidElf;
    if (ehdr.ident.class != expected_class) return error.InvalidElf;
    if (ehdr.ident.data != EXPECTED_DATA or ehdr.ident.version != 1) return error.InvalidElf;
    if (ehdr.type != std.elf.ET.EXEC or ehdr.machine != EXPECTED_MACHINE or ehdr.version != 1) return error.InvalidElf;
    if (ehdr.phentsize != @sizeOf(PhdrT) or ehdr.phnum == 0) return error.InvalidElf;

    const ph_bytes = std.math.mul(u64, ehdr.phnum, @sizeOf(PhdrT)) catch return error.InvalidElf;
    const ph_end = std.math.add(u64, ehdr.phoff, ph_bytes) catch return error.InvalidElf;
    if (ph_end > hdr_buf.len) return error.InvalidElf;

    const tpa_end = std.math.add(usize, TPA_BASE, tpa_size) catch return error.SegmentOutOfRange;
    if (ehdr.entry < TPA_BASE or ehdr.entry >= tpa_end) return error.SegmentOutOfRange;
    return ehdr;
}

pub fn validateHeader(hdr_buf: []const u8, tpa_size: usize) LoadError!Ehdr {
    return validateHeaderTyped(Ehdr, Phdr, EXPECTED_CLASS, hdr_buf, tpa_size);
}

fn closeFcbQuiet(fcb: *[36]u8) void {
    _ = osntry.fClose(fcb) catch {};
}

fn zeroUserRange(user_addr: usize, len: usize) LoadError!void {
    if (!hal.zeroUser(user_addr, len)) return error.UserCopyFailed;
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

    const ehdr = try validateHeader(hdr_buf[0..hdr_len], tpa_size);

    var loaded_any = false;
    var pi: usize = 0;
    while (pi < ehdr.phnum) : (pi += 1) {
        try osntry.checkAbort();
        const ph_off: usize = @intCast(ehdr.phoff + @as(u64, pi) * @sizeOf(Phdr));
        var ph: Phdr = undefined;
        @memcpy(std.mem.asBytes(&ph), hdr_buf[ph_off .. ph_off + @sizeOf(Phdr)]);

        if (ph.type != std.elf.PT.LOAD) continue;
        if (ph.filesz > ph.memsz) return error.InvalidElf;
        if (ph.memsz == 0) continue;

        if (ph.vaddr < TPA_BASE) return error.SegmentOutOfRange;
        if (ph.vaddr > std.math.maxInt(usize) or ph.memsz > std.math.maxInt(usize)) {
            return error.SegmentOutOfRange;
        }
        const vaddr: usize = @intCast(ph.vaddr);
        const memsz: usize = @intCast(ph.memsz);
        const filesz: usize = @intCast(ph.filesz);
        const seg_end = std.math.add(usize, vaddr, memsz) catch return error.SegmentOutOfRange;
        if (seg_end > tpa_end) return error.SegmentOutOfRange;

        loaded_any = true;
        const file_end = std.math.add(u64, ph.offset, ph.filesz) catch return error.InvalidElf;
        var cur_off: u64 = ph.offset;

        // Rewind if the file-backed portion needs records before cur_rec_start.
        if (cur_off < file_end and file_end > hdr_len and @max(cur_off, @as(u64, hdr_len)) < cur_rec_start) {
            rewindFcb(fcb);
            stream_pos = 0;
            cur_rec_start = 0;
        }

        while (cur_off < file_end) {
            try osntry.checkAbort();
            const seg_rel: usize = @intCast(cur_off - ph.offset);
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
    return @intCast(ehdr.entry);
}

// --- Host unit tests ---

test "rewindFcb resets EX (fcb[12]), S2 (fcb[14]), and CR (fcb[32]) to zero" {
    var fcb: [36]u8 = @splat(0xAA);
    fcb[0] = 1;
    @memcpy(fcb[1..9], "PROG    ");
    @memcpy(fcb[9..12], "R64");
    fcb[12] = 0x1F; // EX
    fcb[14] = 0x03; // S2 (> 512 KB offset)
    fcb[32] = 0x7F; // CR

    rewindFcb(&fcb);

    try std.testing.expectEqual(@as(u8, 0), fcb[12]);
    try std.testing.expectEqual(@as(u8, 0), fcb[14]);
    try std.testing.expectEqual(@as(u8, 0), fcb[32]);
    try std.testing.expectEqual(@as(u8, 1), fcb[0]);
    try std.testing.expectEqualSlices(u8, "PROG    R64", fcb[1..12]);
    try std.testing.expectEqual(@as(u8, 0xAA), fcb[13]);
    try std.testing.expectEqual(@as(u8, 0xAA), fcb[33]);
}

test "validateHeaderTyped validates std.elf ELF64 and ELF32 headers" {
    const tpa_size: usize = 8 * 1024 * 1024;

    var buf64: [256]u8 = @splat(0);
    var eh64: std.elf.Elf64.Ehdr = std.mem.zeroes(std.elf.Elf64.Ehdr);
    eh64.ident = .{
        .magic = std.elf.MAGIC.*,
        .class = @enumFromInt(std.elf.ELFCLASS64),
        .data = @enumFromInt(std.elf.ELFDATA2LSB),
        .version = 1,
        .osabi = .NONE,
        .abiversion = 0,
    };
    eh64.type = std.elf.ET.EXEC;
    eh64.machine = EXPECTED_MACHINE;
    eh64.version = 1;
    eh64.entry = TPA_BASE;
    eh64.phoff = @sizeOf(std.elf.Elf64.Ehdr);
    eh64.ehsize = @sizeOf(std.elf.Elf64.Ehdr);
    eh64.phentsize = @sizeOf(std.elf.Elf64.Phdr);
    eh64.phnum = 1;
    @memcpy(buf64[0..@sizeOf(std.elf.Elf64.Ehdr)], std.mem.asBytes(&eh64));

    const parsed64 = try validateHeaderTyped(
        std.elf.Elf64.Ehdr,
        std.elf.Elf64.Phdr,
        @enumFromInt(std.elf.ELFCLASS64),
        &buf64,
        tpa_size,
    );
    try std.testing.expectEqual(@as(u64, TPA_BASE), parsed64.entry);

    // Reject truncated, bad magic, wrong class, and out-of-range entry.
    try std.testing.expectError(error.TruncatedElf, validateHeaderTyped(
        std.elf.Elf64.Ehdr,
        std.elf.Elf64.Phdr,
        @enumFromInt(std.elf.ELFCLASS64),
        buf64[0..16],
        tpa_size,
    ));
    try std.testing.expectError(error.InvalidElf, validateHeaderTyped(
        std.elf.Elf64.Ehdr,
        std.elf.Elf64.Phdr,
        @enumFromInt(std.elf.ELFCLASS32),
        &buf64,
        tpa_size,
    ));

    var bad_magic = buf64;
    bad_magic[0] = 0;
    try std.testing.expectError(error.InvalidElf, validateHeaderTyped(
        std.elf.Elf64.Ehdr,
        std.elf.Elf64.Phdr,
        @enumFromInt(std.elf.ELFCLASS64),
        &bad_magic,
        tpa_size,
    ));

    var eh32: std.elf.Elf32.Ehdr = std.mem.zeroes(std.elf.Elf32.Ehdr);
    eh32.ident = .{
        .magic = std.elf.MAGIC.*,
        .class = @enumFromInt(std.elf.ELFCLASS32),
        .data = @enumFromInt(std.elf.ELFDATA2LSB),
        .version = 1,
        .osabi = .NONE,
        .abiversion = 0,
    };
    eh32.type = std.elf.ET.EXEC;
    eh32.machine = EXPECTED_MACHINE;
    eh32.version = 1;
    eh32.entry = TPA_BASE + 0x100;
    eh32.phoff = @sizeOf(std.elf.Elf32.Ehdr);
    eh32.ehsize = @sizeOf(std.elf.Elf32.Ehdr);
    eh32.phentsize = @sizeOf(std.elf.Elf32.Phdr);
    eh32.phnum = 1;
    var buf32: [128]u8 = @splat(0);
    @memcpy(buf32[0..@sizeOf(std.elf.Elf32.Ehdr)], std.mem.asBytes(&eh32));

    const parsed32 = try validateHeaderTyped(
        std.elf.Elf32.Ehdr,
        std.elf.Elf32.Phdr,
        @enumFromInt(std.elf.ELFCLASS32),
        &buf32,
        tpa_size,
    );
    try std.testing.expectEqual(@as(u32, TPA_BASE + 0x100), parsed32.entry);

    eh32.entry = TPA_BASE - 4;
    @memcpy(buf32[0..@sizeOf(std.elf.Elf32.Ehdr)], std.mem.asBytes(&eh32));
    try std.testing.expectError(error.SegmentOutOfRange, validateHeaderTyped(
        std.elf.Elf32.Ehdr,
        std.elf.Elf32.Phdr,
        @enumFromInt(std.elf.ELFCLASS32),
        &buf32,
        tpa_size,
    ));
}
