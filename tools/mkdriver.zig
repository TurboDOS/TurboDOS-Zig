//! Makes a driver file (`.DRV`, `src/drivers/driver_file.zig`) from a driver that is
//! linked as a position independent program, with its `driver_info` as the entry point.
//!
//! Usage: mkdriver <driver.elf> <out.drv>

const std = @import("std");
const driver_file = @import("driver_file");
const abi = driver_file.abi;
const elf = std.elf;
const Io = std.Io;

const R_X86_64_RELATIVE = 8;

fn read(comptime T: type, bytes: []const u8, at: u64) !T {
    if (at > bytes.len or @sizeOf(T) > bytes.len - at) return error.InvalidElf;
    return std.mem.bytesToValue(T, bytes[@intCast(at)..][0..@sizeOf(T)]);
}

fn convert(gpa: std.mem.Allocator, file: []const u8) ![]u8 {
    const Elf = elf.Elf64;
    const eh = try read(Elf.Ehdr, file, 0);
    if (!std.mem.eql(u8, file[0..4], elf.MAGIC) or @backingInt(eh.type) != 3) return error.NotPositionIndependent;

    // The memory from the page of the first segment on. Its first addresses are only the
    // ELF headers, which nobody needs.
    var first: u64 = std.math.maxInt(u64);
    var end: u64 = 0;
    var dynamic: ?Elf.Phdr = null;
    for (0..eh.phnum) |i| {
        const ph = try read(Elf.Phdr, file, eh.phoff + i * eh.phentsize);
        if (ph.type == .DYNAMIC) dynamic = ph;
        if (ph.type != .LOAD) continue;
        first = @min(first, ph.vaddr & ~@as(u64, 4095));
        end = @max(end, ph.vaddr + ph.memsz);
    }
    if (first >= end or end - first > driver_file.MAX_MEMORY) return error.InvalidElf;
    const memory = try gpa.alloc(u8, @intCast(end - first));
    @memset(memory, 0);
    for (0..eh.phnum) |i| {
        const ph = try read(Elf.Phdr, file, eh.phoff + i * eh.phentsize);
        if (ph.type != .LOAD) continue;
        if (ph.offset + ph.filesz > file.len or ph.filesz > ph.memsz) return error.InvalidElf;
        @memcpy(memory[@intCast(ph.vaddr - first)..][0..@intCast(ph.filesz)], file[@intCast(ph.offset)..][0..@intCast(ph.filesz)]);
    }

    // The addresses, which are all "so many bytes after the start of the driver".
    var table: u64 = 0;
    var table_size: u64 = 0;
    if (dynamic) |ph| for (0..@intCast(ph.filesz / 16)) |i| {
        const tag = try read(u64, file, ph.offset + i * 16);
        const val = try read(u64, file, ph.offset + i * 16 + 8);
        switch (tag) {
            1 => return error.NeedsLibrary,
            7 => table = val, // RELA
            8 => table_size = val,
            23, 35, 36 => return error.UnknownAddressTable, // JMPREL, RELRSZ, RELR
            else => {},
        }
    };
    var places: std.ArrayList(u32) = .empty;
    for (0..@intCast(table_size / 24)) |i| {
        const at = table - first + i * 24;
        const where = try read(u64, memory, at);
        if (try read(u64, memory, at + 8) != R_X86_64_RELATIVE) return error.UndefinedSymbol;
        const target = try read(u64, memory, at + 16);
        if (target < first or target > end) return error.InvalidElf;
        _ = try read(u64, memory, where - first);
        std.mem.writeInt(u64, memory[@intCast(where - first)..][0..8], target - first, .little);
        try places.append(gpa, @intCast(where - first));
    }

    const info = try read(abi.Info, memory, eh.entry - first);
    const entry = try read(u64, memory, eh.entry - first + @offsetOf(abi.Info, "entry"));
    const ids_at = try read(u64, memory, eh.entry - first + @offsetOf(abi.Info, "ids"));
    if (info.size != @sizeOf(abi.Info) or info.id_count == 0 or info.id_count > driver_file.MAX_IDS) return error.BadDriverInfo;
    const id_bytes = info.id_count * @sizeOf(abi.Id);
    _ = try read(u8, memory, ids_at + id_bytes);

    var image_size = std.mem.trimEnd(u8, memory, "\x00").len;
    for (places.items) |p| image_size = @max(image_size, p + 8); // an address ends in zeros
    const image = memory[0..@min(std.mem.alignForward(usize, image_size, 4), memory.len)];
    const header_size = std.mem.alignForward(usize, @sizeOf(driver_file.Header) + id_bytes, 16);
    const out = try gpa.alloc(u8, header_size + image.len + 4 * places.items.len);
    @memset(out, 0);
    out[0..@sizeOf(driver_file.Header)].* = std.mem.toBytes(driver_file.Header{
        .cpu = @backingInt(eh.machine),
        .kind = info.kind,
        .major = info.major,
        .minor = info.minor,
        .name = info.name,
        .version = info.version,
        .header_size = @intCast(header_size),
        .id_count = @intCast(info.id_count),
        .file_size = @intCast(out.len),
        .image_size = @intCast(image.len),
        .memory_size = @intCast(memory.len),
        .address_count = @intCast(places.items.len),
        .entry = @intCast(entry),
    });
    @memcpy(out[@sizeOf(driver_file.Header)..][0..id_bytes], memory[@intCast(ids_at)..][0..id_bytes]);
    @memcpy(out[header_size..][0..image.len], image);
    for (places.items, 0..) |p, i| std.mem.writeInt(u32, out[header_size + image.len + i * 4 ..][0..4], p, .little);
    std.mem.writeInt(u32, out[@offsetOf(driver_file.Header, "checksum")..][0..4], driver_file.checksum(out), .little);
    if (driver_file.check(out)) |_| {} else |err| if (err != error.OtherCpu) return err; // the CPU of this computer
    return out;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 3) std.process.fatal("usage: mkdriver <driver.elf> <out.drv>", .{});
    const cwd = Io.Dir.cwd();
    const file = try cwd.readFileAlloc(init.io, args[1], gpa, .limited(64 << 20));
    const out = convert(gpa, file) catch |err| std.process.fatal("{s}: {s}", .{ args[1], @errorName(err) });
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = out });
}
