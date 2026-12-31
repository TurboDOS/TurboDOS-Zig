//! Makes what a PC needs to start from a USB stick (`zig build stick`):
//!
//! - `OSMASTER.SYS`: a sector with the sizes, and the kernel as it lies in
//!   memory from 1 MiB.
//! - The image of a stick: the loader `stickboot.S`, and a partition with FAT16
//!   that has this file.
//!
//! Usage: mkstick <loader.elf> <kernel.elf> <out.sys> <out.img>

const std = @import("std");
const Io = std.Io;

const SECTOR = 512;
const LOADER_BASE = 0x7C00;
const LOADER_SECTORS = 16;
const KERNEL_BASE = 0x10_0000;
/// The loader reads the file to 0x10000..0x90000 first.
const MAX_FILE = 512 * 1024;

const PARTITION = 0x1BE;
const FIRST = 2048;
/// Of the partition. The whole image is 64 MB.
const SECTORS = 64 * 2048 - FIRST;
const CLUSTER_SECTORS = 4;
const RESERVED = 4;
const ROOT_ENTRIES = 512;
const ROOT_SECTORS = ROOT_ENTRIES * 32 / SECTOR;
/// Two bytes for each cluster, and for the two numbers that are never used.
const FAT_SECTORS = (SECTORS / CLUSTER_SECTORS + 2) * 2 / SECTOR + 1;
const DATA = RESERVED + 2 * FAT_SECTORS + ROOT_SECTORS;

comptime {
    const clusters = (SECTORS - DATA) / CLUSTER_SECTORS;
    if (clusters < 4085 or clusters >= 65525) @compileError("that isn't FAT16");
}

const Error = error{ InvalidElf, BadLoader, KernelNotAt1MiB, KernelTooLarge, OutOfMemory };

const Flat = struct { bytes: []u8, mem: usize, entry: u64 };

/// The memory from `base` that the program headers of an ELF file describe,
/// without the zeros at its end.
fn flatten(comptime Elf: type, gpa: std.mem.Allocator, elf: []const u8, base: u64) Error!Flat {
    const Ehdr = Elf.Ehdr;
    const Phdr = Elf.Phdr;
    if (elf.len < @sizeOf(Ehdr) or !std.mem.eql(u8, elf[0..4], std.elf.MAGIC)) return error.InvalidElf;
    const eh = std.mem.bytesToValue(Ehdr, elf[0..@sizeOf(Ehdr)]);
    if (eh.phentsize != @sizeOf(Phdr)) return error.InvalidElf;

    var end: u64 = base;
    for (0..2) |pass| {
        const out: []u8 = if (pass == 1) try gpa.alloc(u8, @intCast(end - base)) else &.{};
        if (pass == 1) @memset(out, 0);
        for (0..eh.phnum) |i| {
            const at = std.math.cast(usize, eh.phoff + i * @sizeOf(Phdr)) orelse return error.InvalidElf;
            if (at + @sizeOf(Phdr) > elf.len) return error.InvalidElf;
            const ph = std.mem.bytesToValue(Phdr, elf[at..][0..@sizeOf(Phdr)]);
            if (ph.type != std.elf.PT.LOAD) continue;
            if (ph.paddr < base or ph.filesz > ph.memsz or ph.memsz > 1 << 30) return error.KernelNotAt1MiB;
            if (pass == 0) {
                end = @max(end, ph.paddr + ph.memsz);
                continue;
            }
            const from = std.math.cast(usize, ph.offset) orelse return error.InvalidElf;
            const n: usize = @intCast(ph.filesz);
            if (from > elf.len or n > elf.len - from) return error.InvalidElf;
            @memcpy(out[@intCast(ph.paddr - base)..][0..n], elf[from..][0..n]);
        }
        if (pass == 1) return .{
            .bytes = out[0..std.mem.trimEnd(u8, out, "\x00").len],
            .mem = out.len,
            .entry = eh.entry,
        };
    }
    unreachable;
}

fn put(comptime T: type, to: []u8, at: usize, val: T) void {
    std.mem.writeInt(T, to[at..][0..@sizeOf(T)], val, .little);
}

fn makeSystem(gpa: std.mem.Allocator, kernel_elf: []const u8) Error![]u8 {
    const kernel = try flatten(std.elf.Elf64, gpa, kernel_elf, KERNEL_BASE);
    if (SECTOR + kernel.bytes.len > MAX_FILE) return error.KernelTooLarge;
    const file = try gpa.alloc(u8, SECTOR + kernel.bytes.len);
    @memset(file[0..SECTOR], 0);
    file[0..4].* = "TDZB".*;
    put(u32, file, 4, @intCast(kernel.bytes.len));
    put(u32, file, 8, @intCast(kernel.mem));
    // The entry is a kernel address, and the loader runs without paging.
    put(u32, file, 12, @truncate(kernel.entry & 0x7FFF_FFFF));
    @memcpy(file[SECTOR..], kernel.bytes);
    return file;
}

fn makeImage(gpa: std.mem.Allocator, loader_elf: []const u8, system: []const u8) Error![]u8 {
    const loader = try flatten(std.elf.Elf32, gpa, loader_elf, LOADER_BASE);
    if (loader.mem != LOADER_SECTORS * SECTOR) return error.BadLoader;
    const image = try gpa.alloc(u8, (FIRST + SECTORS) * SECTOR);
    @memset(image, 0);
    @memcpy(image[0..loader.bytes.len], loader.bytes);

    // Active, and by sector number only (type 0E).
    image[PARTITION..][0..8].* = .{ 0x80, 0xFE, 0xFF, 0xFF, 0x0E, 0xFE, 0xFF, 0xFF };
    put(u32, image, PARTITION + 8, FIRST);
    put(u32, image, PARTITION + 12, SECTORS);

    const volume = image[FIRST * SECTOR ..];
    volume[0..11].* = .{ 0xEB, 0x3C, 0x90, 'T', 'U', 'R', 'B', 'O', 'D', 'O', 'S' };
    put(u16, volume, 11, SECTOR);
    volume[13] = CLUSTER_SECTORS;
    put(u16, volume, 14, RESERVED);
    volume[16] = 2;
    put(u16, volume, 17, ROOT_ENTRIES);
    volume[21] = 0xF8;
    put(u16, volume, 22, FAT_SECTORS);
    put(u16, volume, 24, 63);
    put(u16, volume, 26, 255);
    put(u32, volume, 28, FIRST);
    put(u32, volume, 32, SECTORS);
    volume[36] = 0x80;
    volume[38] = 0x29;
    put(u32, volume, 39, std.hash.Crc32.hash(system));
    volume[43..][0..19].* = "TURBODOS   FAT16   ".*;
    volume[62..][0..2].* = .{ 0xEB, 0xFE }; // nobody starts this sector
    put(u16, volume, 510, 0xAA55);

    const clusters = (system.len + CLUSTER_SECTORS * SECTOR - 1) / (CLUSTER_SECTORS * SECTOR);
    for (0..2) |i| {
        const fat = volume[(RESERVED + i * FAT_SECTORS) * SECTOR ..];
        put(u32, fat, 0, 0xFFFF_FFF8);
        for (2..2 + clusters) |c| put(u16, fat, c * 2, if (c == 1 + clusters) 0xFFFF else @intCast(c + 1));
    }
    const root = volume[(RESERVED + 2 * FAT_SECTORS) * SECTOR ..];
    root[0..12].* = "TURBODOS   \x08".*;
    root[32..44].* = "OSMASTERSYS\x20".*;
    for ([_]usize{ 0, 32 }) |at| put(u16, root, at + 24, 0x21); // 1980-01-01
    put(u16, root, 32 + 26, 2);
    put(u32, root, 32 + 28, @intCast(system.len));
    @memcpy(volume[DATA * SECTOR ..][0..system.len], system);
    return image;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5) std.process.fatal("usage: mkstick <loader.elf> <kernel.elf> <out.sys> <out.img>", .{});
    var files: [2][]u8 = undefined;
    for (&files, args[1..3]) |*f, name| {
        f.* = Io.Dir.cwd().readFileAlloc(init.io, name, arena, .limited(32 * 1024 * 1024)) catch |err|
            std.process.fatal("unable to read '{s}': {s}", .{ name, @errorName(err) });
    }
    const system = makeSystem(arena, files[1]) catch |err|
        std.process.fatal("no system from '{s}': {s}", .{ args[2], @errorName(err) });
    const image = makeImage(arena, files[0], system) catch |err|
        std.process.fatal("no stick image with '{s}': {s}", .{ args[1], @errorName(err) });
    for ([_][]const u8{ system, image }, args[3..5]) |data, name| {
        Io.Dir.cwd().writeFile(init.io, .{ .sub_path = name, .data = data }) catch |err|
            std.process.fatal("unable to write '{s}': {s}", .{ name, @errorName(err) });
    }
}
