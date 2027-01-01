//! Makes what a PC needs to start from a USB stick (`zig build stick`):
//!
//! - `OSMASTER.SYS`: a sector with the sizes, and the kernel as it lies in
//!   memory from 1 MiB.
//! - The image of a stick: the loader `stickboot.S` for a BIOS, and a partition
//!   with FAT32 that has this file, and the loader for a UEFI as
//!   `\EFI\BOOT\BOOTX64.EFI`.
//!
//! - `BIOSBOOT.CMD` (Windows) and `biosboot.py` (Linux): they put the loader for a
//!   BIOS on a stick that has files already. The loader is filled in here.
//!
//! Usage: mkstick <loader.elf> <loader.efi> <kernel.elf> <biosboot.cmd> <biosboot.py>
//!                <out.sys> <out.img> <out.cmd> <out.py>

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
/// Of the partition. The whole image is 72 MB: FAT32 has at least 65525 clusters.
const SECTORS = 72 * 2048 - FIRST;
const CLUSTER_SECTORS = 2;
const CLUSTER = CLUSTER_SECTORS * SECTOR;
const RESERVED = 32;
const INFO_SECTOR = 1;
const BACKUP_SECTOR = 6;
/// Four bytes for each cluster, and for the two numbers that are never used.
const FAT_SECTORS = (SECTORS / CLUSTER_SECTORS + 2) * 4 / SECTOR + 1;
const DATA = RESERVED + 2 * FAT_SECTORS;
const CLUSTERS = (SECTORS - DATA) / CLUSTER_SECTORS;
const LAST = 0x0FFF_FFFF;

comptime {
    if (CLUSTERS < 65525) @compileError("that isn't FAT32");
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

/// The partition with its files. Each of them, and each directory, is in one piece.
const Volume = struct {
    bytes: []u8,
    next: u32 = 2,

    fn at(v: *Volume, cluster: u32) []u8 {
        return v.bytes[DATA * SECTOR + (cluster - 2) * CLUSTER ..];
    }

    /// Takes clusters for so many bytes, and returns the first.
    fn take(v: *Volume, len: usize) u32 {
        const first = v.next;
        const count: u32 = @intCast(@max(1, (len + CLUSTER - 1) / CLUSTER));
        v.next += count;
        for (first..v.next) |c| for (0..2) |i| {
            const fat = v.bytes[(RESERVED + i * FAT_SECTORS) * SECTOR ..];
            put(u32, fat, c * 4, if (c + 1 == v.next) LAST else @intCast(c + 1));
        };
        return first;
    }

    fn entry(v: *Volume, dir: u32, index: usize, name: *const [11]u8, attributes: u8, cluster: u32, len: usize) void {
        const e = v.at(dir)[index * 32 ..];
        e[0..11].* = name.*;
        e[11] = attributes;
        put(u16, e, 16, 0x21); // 1980-01-01
        put(u16, e, 18, 0x21);
        put(u16, e, 24, 0x21);
        put(u16, e, 20, @intCast(cluster >> 16));
        put(u16, e, 26, @truncate(cluster));
        put(u32, e, 28, @intCast(len));
    }

    /// Returns its cluster.
    fn directory(v: *Volume, parent: u32, index: usize, name: *const [11]u8) u32 {
        const c = v.take(CLUSTER);
        v.entry(parent, index, name, 0x10, c, 0);
        v.entry(c, 0, ".          ", 0x10, c, 0);
        v.entry(c, 1, "..         ", 0x10, if (parent == 2) 0 else parent, 0);
        return c;
    }

    fn file(v: *Volume, dir: u32, index: usize, name: *const [11]u8, data: []const u8) void {
        const c = v.take(data.len);
        v.entry(dir, index, name, 0x20, c, data.len);
        @memcpy(v.at(c)[0..data.len], data);
    }
};

fn makeImage(gpa: std.mem.Allocator, loader_elf: []const u8, uefi_loader: []const u8, system: []const u8) Error![]u8 {
    const loader = try flatten(std.elf.Elf32, gpa, loader_elf, LOADER_BASE);
    if (loader.mem != LOADER_SECTORS * SECTOR) return error.BadLoader;
    const image = try gpa.alloc(u8, (FIRST + SECTORS) * SECTOR);
    @memset(image, 0);
    @memcpy(image[0..loader.bytes.len], loader.bytes);

    // Active, and by sector number only (type 0C).
    image[PARTITION..][0..8].* = .{ 0x80, 0xFE, 0xFF, 0xFF, 0x0C, 0xFE, 0xFF, 0xFF };
    put(u32, image, PARTITION + 8, FIRST);
    put(u32, image, PARTITION + 12, SECTORS);
    // Some systems know a disk by this number.
    const serial = std.hash.Crc32.hash(system);
    put(u32, image, 0x1B8, serial);

    var volume: Volume = .{ .bytes = image[FIRST * SECTOR ..] };
    for (0..2) |i| {
        const fat = volume.bytes[(RESERVED + i * FAT_SECTORS) * SECTOR ..];
        put(u32, fat, 0, 0x0FFF_FFF8);
        put(u32, fat, 4, LAST);
    }
    const root = volume.take(CLUSTER);
    volume.entry(root, 0, "TURBODOS   ", 0x08, 0, 0);
    volume.file(root, 1, "OSMASTERSYS", system);
    const boot_dir = volume.directory(volume.directory(root, 2, "EFI        "), 2, "BOOT       ");
    volume.file(boot_dir, 2, "BOOTX64 EFI", uefi_loader);

    for ([_]usize{ 0, BACKUP_SECTOR }) |at| {
        const b = volume.bytes[at * SECTOR ..];
        b[0..11].* = .{ 0xEB, 0x58, 0x90, 'T', 'U', 'R', 'B', 'O', 'D', 'O', 'S' };
        put(u16, b, 11, SECTOR);
        b[13] = CLUSTER_SECTORS;
        put(u16, b, 14, RESERVED);
        b[16] = 2;
        b[21] = 0xF8;
        put(u16, b, 24, 63);
        put(u16, b, 26, 255);
        put(u32, b, 28, FIRST);
        put(u32, b, 32, SECTORS);
        put(u32, b, 36, FAT_SECTORS);
        put(u32, b, 44, root);
        put(u16, b, 48, INFO_SECTOR);
        put(u16, b, 50, BACKUP_SECTOR);
        b[64] = 0x80;
        b[66] = 0x29;
        put(u32, b, 67, serial);
        b[71..][0..19].* = "TURBODOS   FAT32   ".*;
        b[90..][0..2].* = .{ 0xEB, 0xFE }; // nobody starts this sector
        put(u16, b, 510, 0xAA55);

        const info = b[INFO_SECTOR * SECTOR ..];
        put(u32, info, 0, 0x4161_5252);
        put(u32, info, 484, 0x6141_7272);
        put(u32, info, 488, CLUSTERS + 2 - volume.next);
        put(u32, info, 492, volume.next);
        put(u32, info, 508, 0xAA55_0000);
    }
    return image;
}

/// The script with the loader in it. Windows wants CR LF at the end of a line.
fn fillIn(gpa: std.mem.Allocator, script: []const u8, loader: []const u8, crlf: bool) ![]u8 {
    const mark = "@LOADER@";
    const at = std.mem.indexOf(u8, script, mark) orelse return error.NoPlaceForLoader;
    const encoder = std.base64.standard.Encoder;
    const text = encoder.encode(try gpa.alloc(u8, encoder.calcSize(loader.len)), loader);
    const whole = try std.mem.concat(gpa, u8, &.{ script[0..at], text, script[at + mark.len ..] });
    return if (crlf) std.mem.replaceOwned(u8, gpa, whole, "\n", "\r\n") else whole;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 10) std.process.fatal("usage: see tools/mkstick.zig", .{});
    var files: [5][]u8 = undefined;
    for (&files, args[1..6]) |*f, name| {
        f.* = Io.Dir.cwd().readFileAlloc(init.io, name, arena, .limited(32 * 1024 * 1024)) catch |err|
            std.process.fatal("unable to read '{s}': {s}", .{ name, @errorName(err) });
    }
    const system = makeSystem(arena, files[2]) catch |err|
        std.process.fatal("no system from '{s}': {s}", .{ args[3], @errorName(err) });
    const image = makeImage(arena, files[0], files[1], system) catch |err|
        std.process.fatal("no stick image with '{s}': {s}", .{ args[1], @errorName(err) });
    // Without the partition table: the scripts keep the stick's own.
    const start = try arena.dupe(u8, image[0 .. LOADER_SECTORS * SECTOR]);
    @memset(start[0x1B8..0x1FE], 0);
    const loader = std.mem.trimEnd(u8, start, "\x00");
    const cmd = try fillIn(arena, files[3], loader, true);
    const py = try fillIn(arena, files[4], loader, false);
    for ([_][]const u8{ system, image, cmd, py }, args[6..10]) |data, name| {
        Io.Dir.cwd().writeFile(init.io, .{ .sub_path = name, .data = data }) catch |err|
            std.process.fatal("unable to write '{s}': {s}", .{ name, @errorName(err) });
    }
}
