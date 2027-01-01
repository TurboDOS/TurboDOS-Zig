//! A driver in a file (`.DRV`, made by `tools/mkdriver.zig`):
//!
//! - a header, and right after it the numbers of the devices that the driver knows
//! - the driver's memory, without the zeros at its end
//! - a list of the places in it that hold an address: 32 bits each
//!
//! The driver can lie anywhere in memory, at the start of a page. Its addresses count
//! from there. All numbers are little-endian.

const std = @import("std");
const builtin = @import("builtin");
pub const abi = @import("driver_abi.zig");

pub const MAX_HEADER = 1024;
pub const MAX_IDS = (MAX_HEADER - @sizeOf(Header)) / @sizeOf(abi.Id);
/// Far more than any driver here needs.
pub const MAX_MEMORY = 16 << 20;

pub const Header = extern struct {
    magic: [4]u8 = MAGIC,
    format: u16 = FORMAT,
    /// With the device numbers.
    header_size: u16 = @sizeOf(Header),
    /// As in an ELF file.
    cpu: u16,
    kind: u16,
    major: u8,
    minor: u8,
    id_count: u16 = 0,
    name: [8]u8,
    version: [8]u8,
    /// CRC-32 of the file, with zeros here.
    checksum: u32 = 0,
    file_size: u32 = 0,
    image_size: u32,
    /// With the zeros after the image.
    memory_size: u32,
    /// The places of addresses.
    address_count: u32 = 0,
    /// Of the entry point in the image.
    entry: u32,
    reserved: [2]u32 = @splat(0),
};

const MAGIC = "TDRV".*;
const FORMAT = 1;

comptime {
    // These never change either.
    if (@sizeOf(Header) != 64 or @offsetOf(Header, "checksum") != 32 or @offsetOf(Header, "entry") != 52) @compileError("the header of a driver file has changed");
}

pub const CPU: u16 = switch (builtin.cpu.arch) {
    .x86_64 => 62,
    else => 0,
};

pub const Error = error{ NotADriver, OtherCpu, Incomplete, Damaged, OtherKind, OtherInterface, NewerInterface };

/// The header, from the first bytes of the file. Nothing else has been checked then.
pub fn header(file: []const u8) Error!Header {
    if (file.len < @sizeOf(Header)) return error.NotADriver;
    const h = std.mem.bytesToValue(Header, file[0..@sizeOf(Header)]);
    if (!std.mem.eql(u8, &h.magic, &MAGIC) or h.format != FORMAT) return error.NotADriver;
    if (h.cpu != CPU) return error.OtherCpu;
    const size = @as(u64, h.header_size) + h.image_size + @as(u64, h.address_count) * 4;
    if (h.header_size > MAX_HEADER or h.header_size % 16 != 0 or
        h.header_size < @sizeOf(Header) + @as(usize, h.id_count) * @sizeOf(abi.Id) or
        h.memory_size > MAX_MEMORY or h.image_size > h.memory_size or h.entry >= h.image_size or
        h.file_size != size) return error.Damaged;
    return h;
}

pub fn id(file: []const u8, i: usize) ?abi.Id {
    const at = @sizeOf(Header) + i * @sizeOf(abi.Id);
    if (at + @sizeOf(abi.Id) > file.len) return null;
    return std.mem.bytesToValue(abi.Id, file[at..][0..@sizeOf(abi.Id)]);
}

/// Can this kernel give the driver all that it uses?
pub fn checkInterface(kind: u16, major: u8, minor: u8) Error!void {
    if (kind != abi.KIND_NETWORK) return error.OtherKind;
    if (major != abi.NETWORK_MAJOR) return if (major > abi.NETWORK_MAJOR) error.NewerInterface else error.OtherInterface;
    if (minor > abi.NETWORK_MINOR) return error.NewerInterface;
}

/// Checks a whole file. What follows the driver in `file` doesn't count: a file may
/// have been read in records.
pub fn check(file: []const u8) Error!Header {
    const h = try header(file);
    if (file.len < h.file_size) return error.Incomplete;
    if (checksum(file[0..h.file_size]) != h.checksum) return error.Damaged;
    var i: usize = 0;
    while (i < h.address_count) : (i += 1) {
        if (@as(u64, addressPlace(file, &h, i)) + @sizeOf(usize) > h.image_size) return error.Damaged;
    }
    return h;
}

fn addressPlace(file: []const u8, h: *const Header, i: usize) u32 {
    return std.mem.readInt(u32, file[@as(usize, h.header_size) + h.image_size + i * 4 ..][0..4], .little);
}

/// Puts the driver of a checked file into `memory`, of `memory_size` bytes, where it
/// will run. Returns the address of its entry point.
pub fn place(file: []const u8, h: *const Header, memory: []align(4096) u8) usize {
    @memcpy(memory[0..h.image_size], file[h.header_size..][0..h.image_size]);
    @memset(memory[h.image_size..], 0);
    const base = @intFromPtr(memory.ptr);
    for (0..h.address_count) |i| {
        const word = memory[addressPlace(file, h, i)..][0..@sizeOf(usize)];
        std.mem.writeInt(usize, word, std.mem.readInt(usize, word, .little) +% base, .little);
    }
    return base + h.entry;
}

/// Without a table: a driver has only some KB.
fn crc32(start: u32, bytes: []const u8) u32 {
    var crc = start;
    for (bytes) |byte| {
        crc ^= byte;
        for (0..8) |_| crc = (crc >> 1) ^ (if (crc & 1 != 0) @as(u32, 0xEDB8_8320) else 0);
    }
    return crc;
}

pub fn checksum(file: []const u8) u32 {
    const field = @offsetOf(Header, "checksum");
    return ~crc32(crc32(crc32(0xFFFF_FFFF, file[0..field]), &.{ 0, 0, 0, 0 }), file[field + 4 ..]);
}

pub const Match = enum(u2) { none, class, device };

pub const Bus = enum { pci, usb };

/// How well a driver's `id` fits a device.
pub fn match(wanted: abi.Id, bus: Bus, vendor: u16, device: u16, class: u32) Match {
    const same = wanted.first == vendor and wanted.second == device;
    return switch (wanted.kind) {
        abi.Id.PCI_DEVICE => if (bus == .pci and same) .device else .none,
        abi.Id.PCI_CLASS => if (bus == .pci and wanted.first == class >> 8) .class else .none,
        abi.Id.USB_DEVICE => if (bus == .usb and same) .device else .none,
        else => .none, // of a later version
    };
}

pub fn bestMatch(file: []const u8, h: *const Header, bus: Bus, vendor: u16, device: u16, class: u32) Match {
    var best: Match = .none;
    for (0..h.id_count) |i| {
        const m = match(id(file, i) orelse break, bus, vendor, device, class);
        if (@backingInt(m) > @backingInt(best)) best = m;
    }
    return best;
}

/// What to tell the user about a file that can't be used.
pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.NotADriver => "this is not a driver",
        error.OtherCpu => "it is for another CPU",
        error.Incomplete => "the file is not complete",
        error.Damaged => "the file is damaged",
        error.OtherKind => "this system has no use for its kind",
        error.OtherInterface => "it is for an older system",
        error.NewerInterface => "it needs a newer system",
    };
}

const TestFile = struct {
    const image = "\x20\x00\x00\x00\x00\x00\x00\x00 and its code...";
    const SIZE = 80 + image.len + 4;
    bytes: [SIZE]u8,

    fn make(change: ?*const fn (*Header) void) TestFile {
        var f: TestFile = .{ .bytes = undefined };
        var h: Header = .{
            .cpu = CPU,
            .kind = abi.KIND_NETWORK,
            .major = abi.NETWORK_MAJOR,
            .minor = 0,
            .name = "CKTTST  ".*,
            .version = "1.0\x00\x00\x00\x00\x00".*,
            .header_size = 80,
            .id_count = 2,
            .image_size = image.len,
            .memory_size = image.len + 9,
            .address_count = 1,
            .entry = 9,
            .file_size = SIZE,
        };
        if (change) |c| c(&h);
        f.bytes[0..64].* = std.mem.toBytes(h);
        f.bytes[64..72].* = std.mem.toBytes(abi.Id{ .kind = abi.Id.PCI_CLASS, .first = 0x0200 });
        f.bytes[72..80].* = std.mem.toBytes(abi.Id.pci(0x8086, 0x1502));
        f.bytes[80..][0..image.len].* = image.*;
        f.bytes[SIZE - 4 ..].* = @splat(0);
        f.seal();
        return f;
    }

    fn seal(f: *TestFile) void {
        std.mem.writeInt(u32, f.bytes[32..36], checksum(&f.bytes), .little);
    }
};

test "a driver file is checked, and its addresses count from where it lies" {
    const f = TestFile.make(null);
    // As it is read: in records, with something after it.
    const read = f.bytes ++ @as([30]u8, @splat(0x1A));
    const h = try check(&read);
    try checkInterface(h.kind, h.major, h.minor);
    var memory: [TestFile.image.len + 9]u8 align(4096) = @splat(0xEE);
    const at = @intFromPtr(&memory);
    try std.testing.expectEqual(at + 9, place(&read, &h, &memory));
    try std.testing.expectEqual(at + 0x20, std.mem.readInt(usize, memory[0..8], .little));
    try std.testing.expectEqualStrings(TestFile.image[8..], memory[8..TestFile.image.len]);
    try std.testing.expect(std.mem.allEqual(u8, memory[TestFile.image.len..], 0));
    try std.testing.expectEqual(@as(u32, 0xCBF4_3926), ~crc32(0xFFFF_FFFF, "123456789"));
}

test "a driver file that is no driver, damaged, cut off or for another system" {
    const good = TestFile.make(null);
    try std.testing.expectError(error.NotADriver, check(good.bytes[0..63]));
    try std.testing.expectError(error.NotADriver, check(&@as([200]u8, @splat('A'))));
    try std.testing.expectError(error.Incomplete, check(good.bytes[0 .. good.bytes.len - 1]));
    // One wrong bit anywhere.
    for (0..good.bytes.len * 8) |bit| {
        var bad = good;
        bad.bytes[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        if (check(&bad.bytes)) |_| return error.NotNoticed else |_| {}
    }
    // A wrong header with the right checksum must not reach outside the file.
    const S = struct {
        fn cpu(h: *Header) void {
            h.cpu = 243;
        }
        fn entry(h: *Header) void {
            h.entry = h.image_size;
        }
        fn memory(h: *Header) void {
            h.memory_size = h.image_size - 1;
        }
        fn much(h: *Header) void {
            h.memory_size = MAX_MEMORY + 1;
        }
        fn ids(h: *Header) void {
            h.id_count = 3;
        }
        fn count(h: *Header) void {
            h.address_count = 0xFFFF_FFFF;
        }
    };
    try std.testing.expectError(error.OtherCpu, check(&TestFile.make(S.cpu).bytes));
    for ([_]*const fn (*Header) void{ S.entry, S.memory, S.much, S.ids, S.count }) |c| {
        try std.testing.expectError(error.Damaged, check(&TestFile.make(c).bytes));
    }
    var outside = good;
    std.mem.writeInt(u32, outside.bytes[TestFile.SIZE - 4 ..], TestFile.image.len - 7, .little);
    outside.seal();
    try std.testing.expectError(error.Damaged, check(&outside.bytes));
}

test "the interface: older drivers run, newer ones and other kinds don't" {
    try checkInterface(abi.KIND_NETWORK, abi.NETWORK_MAJOR, 0);
    try checkInterface(abi.KIND_NETWORK, abi.NETWORK_MAJOR, abi.NETWORK_MINOR);
    try std.testing.expectError(error.NewerInterface, checkInterface(abi.KIND_NETWORK, abi.NETWORK_MAJOR, abi.NETWORK_MINOR + 1));
    try std.testing.expectError(error.NewerInterface, checkInterface(abi.KIND_NETWORK, abi.NETWORK_MAJOR + 1, 0));
    try std.testing.expectError(error.OtherInterface, checkInterface(abi.KIND_NETWORK, abi.NETWORK_MAJOR - 1, 9));
    try std.testing.expectError(error.OtherKind, checkInterface(99, 1, 0));
}

test "a device's own numbers are a better match than its class" {
    const f = TestFile.make(null);
    const h = try check(&f.bytes);
    try std.testing.expectEqual(Match.device, bestMatch(&f.bytes, &h, .pci, 0x8086, 0x1502, 0x020000));
    try std.testing.expectEqual(Match.class, bestMatch(&f.bytes, &h, .pci, 0x10EC, 0x8168, 0x020000));
    try std.testing.expectEqual(Match.none, bestMatch(&f.bytes, &h, .pci, 0x10EC, 0x8168, 0x028000));
    // Numbers on USB are others.
    try std.testing.expectEqual(Match.none, bestMatch(&f.bytes, &h, .usb, 0x8086, 0x1502, 0x020000));
    try std.testing.expectEqual(Match.device, match(abi.Id.usb(0x0B95, 0x1790), .usb, 0x0B95, 0x1790, 0));
    try std.testing.expectEqual(Match.none, match(abi.Id.usb(0x0B95, 0x1790), .pci, 0x0B95, 0x1790, 0));
}
