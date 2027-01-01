//! Makes the image of a USB stick that starts the PC kernel
//! (`zig build stick`): the loader `stickboot.S`, and the kernel as it lies in
//! memory from 1 MiB. Usage: mkstick <loader.elf> <kernel.elf> <out.img>

const std = @import("std");
const Io = std.Io;

const SECTOR = 512;
const LOADER_BASE = 0x7C00;
const LOADER_SECTORS = 7;
/// Also in stickboot.S.
const KERNEL_LBA = 2048;
const KERNEL_BASE = 0x10_0000;
/// The loader reads the kernel to 0x10000..0x90000 first.
const MAX_KERNEL = 512 * 1024;
const PARTITION_SECTORS = 0x1BE + 12;
const HEADER = SECTOR;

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

fn makeImage(gpa: std.mem.Allocator, loader_elf: []const u8, kernel_elf: []const u8) Error![]u8 {
    const loader = try flatten(std.elf.Elf32, gpa, loader_elf, LOADER_BASE);
    if (loader.mem != LOADER_SECTORS * SECTOR or !std.mem.eql(u8, loader.bytes[HEADER..][0..4], "TDZB")) return error.BadLoader;
    const kernel = try flatten(std.elf.Elf64, gpa, kernel_elf, KERNEL_BASE);
    if (kernel.bytes.len > MAX_KERNEL) return error.KernelTooLarge;

    // Whole megabytes: some tools and BIOSes don't like a stick of an odd size.
    const mb = 1 << 20;
    const image = try gpa.alloc(u8, std.mem.alignForward(usize, KERNEL_LBA * SECTOR + kernel.bytes.len, mb));
    @memset(image, 0);
    @memcpy(image[0..loader.bytes.len], loader.bytes);
    @memcpy(image[KERNEL_LBA * SECTOR ..][0..kernel.bytes.len], kernel.bytes);

    std.mem.writeInt(u32, image[PARTITION_SECTORS..][0..4], @intCast(image.len / SECTOR - KERNEL_LBA), .little);
    std.mem.writeInt(u32, image[HEADER + 4 ..][0..4], @intCast(kernel.bytes.len), .little);
    std.mem.writeInt(u32, image[HEADER + 8 ..][0..4], @intCast(kernel.mem), .little);
    // The entry is a kernel address, and the loader runs without paging.
    std.mem.writeInt(u32, image[HEADER + 12 ..][0..4], @truncate(kernel.entry & 0x7FFF_FFFF), .little);
    return image;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) std.process.fatal("usage: mkstick <loader.elf> <kernel.elf> <out.img>", .{});
    var files: [2][]u8 = undefined;
    for (&files, args[1..3]) |*f, name| {
        f.* = Io.Dir.cwd().readFileAlloc(init.io, name, arena, .limited(32 * 1024 * 1024)) catch |err|
            std.process.fatal("unable to read '{s}': {s}", .{ name, @errorName(err) });
    }
    const image = makeImage(arena, files[0], files[1]) catch |err|
        std.process.fatal("no stick image from '{s}': {s}", .{ args[2], @errorName(err) });
    Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[3], .data = image }) catch |err|
        std.process.fatal("unable to write '{s}': {s}", .{ args[3], @errorName(err) });
}
