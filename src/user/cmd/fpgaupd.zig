//! `FPGAUPD {d:/path/file} {;N}`: writes a new FPGA design into the flash of a Pano Logic
//! G1, from a file on the server (`A:/PANOG1.FPG`) or on a stick. The Pano uses it from
//! the next time that it is switched on.
//!
//! The file is the content of the flash from 0 on, all but the blocks at the end with the
//! MAC address. `tools/mkimage.py` of the FPGA project makes it. Its last 256 bytes say
//! what it is and have a checksum, and so does the flash when it was written from one.
//! The file is read and checked as a whole first. The system writes it in one call
//! (`FLASHIO`, `src/kernel/flsmgr.zig`) that nothing interrupts but the power.

const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const io = tdos.io;
const sys = tdos.sys;

const DEFAULT_SOURCE = "A:/PANOG1.FPG";
const SIZE = 0xC0000;
const TRAILER = 256;

/// The start of the last 256 bytes. The checksum is over everything before it.
const Trailer = extern struct {
    magic: [8]u8,
    kind: [4]u8,
    board: [4]u8,
    size: u32 align(1),
    zero: u32 align(1),
    version: [40]u8,
    sum: [32]u8,

    fn of(image: []const u8) *const Trailer {
        return @ptrCast(image[image.len - TRAILER ..].ptr);
    }

    fn isDesign(t: *const Trailer) bool {
        return std.mem.eql(u8, &t.magic, "PanoRV1\x00") and std.mem.eql(u8, &t.kind, "FPGA") and
            std.mem.eql(u8, &t.board, "G1\x00\x00") and t.size == SIZE;
    }

    fn name(t: *const Trailer) []const u8 {
        const text = std.mem.sliceTo(&t.version, 0);
        for (text) |c| if (c < ' ' or c > '~') return "?";
        return text;
    }
};

/// Null, or what is wrong with the file.
fn check(image: []const u8) ?[]const u8 {
    if (image.len != SIZE) return "it isn't an FPGA design for the Pano G1";
    const t: *const Trailer = .of(image);
    if (!t.isDesign()) return "it isn't an FPGA design for the Pano G1";
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(image[0 .. SIZE - TRAILER + @offsetOf(Trailer, "sum")], &sum, .{});
    return if (std.mem.eql(u8, &sum, &t.sum)) null else "it is damaged";
}

/// The records of the T-41 module `"FLASHIO "`.
const Info = extern struct {
    size: u32 align(1) = 0,
    image: u32 align(1) = 0,
    block: u32 align(1) = 0,
    rsvd: [116]u8 = @splat(0),
};

const Request = extern struct {
    addr: u32 align(1) = 0,
    len: u32 align(1) = 0,
    data_ptr: usize align(1) = 0,
    rsvd: [120 - @sizeOf(usize)]u8 = @splat(0),
};

fn call(function: u8, record: *[128]u8) u8 {
    var req: sys.TdosUserFunc = .{ .route_ch = 0, .func_bl = function, .buf_ptr = @intFromPtr(record) };
    if (sys.tdosUserFunc(&req) >= 0xFFFF) return 0xFF;
    return @truncate(req.ax_out);
}

fn findModule() ?u8 {
    var name: [128]u8 = ("FLASHIO " ++ @as([120]u8, @splat(0))).*;
    const base = call(0, &name);
    if (base == 0 or base == 0xFF) return null;
    var info: Info = .{};
    return if (call(base, std.mem.asBytes(&info)) == 0 and info.image == SIZE) base else null;
}

/// The file's content in `buf`, or null.
fn readFile(drive: u8, name: *const [11]u8, buf: []u8) ?[]u8 {
    var fcb: [36]u8 = @splat(0);
    fcb[0] = drive + 1;
    fcb[1..12].* = name.*;
    fcb[32] = 1; // the length too
    if (sys.tdosOpenLen(&fcb) != 0) return null;
    defer _ = sys.fClose(&fcb);
    const size = std.mem.readInt(u32, fcb[32..36], .little);
    fcb[12] = 0;
    fcb[14] = 0;
    fcb[32..36].* = @splat(0);
    if (size != SIZE) return buf[0..0];
    io.screenLine("Reading the file ...");
    var at: usize = 0;
    while (at < SIZE) : (at += 128) {
        _ = sys.fDmaOff(buf[at..][0..128]);
        if (sys.fReadSeq(&fcb) != 0) return null;
    }
    return buf[0..SIZE];
}

fn usage() usize {
    io.screenLine("Usage: FPGAUPD {d:/path/file} {;N}    (;N writes without asking)");
    return 1;
}

fn run() usize {
    var tail: tdos.args.TailBuffer = undefined;
    const args = tdos.prompt.parseArgs(tdos.args.readTail(&tail), 1, .{ .n = true }) catch return usage();
    const source = if (args.count > 0) args.positional[0] else DEFAULT_SOURCE;
    const split = tdos.path.splitDrive(source) catch return usage();
    const drive = split.drive orelse sys.drvGet();
    const slash = std.mem.lastIndexOfAny(u8, split.rest, "/\\");
    const parsed = tdos.path.parseFcb(split.rest[if (slash) |i| i + 1 else 0..]) catch return usage();
    if (!parsed.has_name or parsed.has_wild) return usage();
    const name = parsed.fcb[1..12].*;

    const base = findModule() orelse {
        io.screenLine("This system has no flash with an FPGA design, or the design is too old to change it");
        return 1;
    };
    var node: tdos.tdos.TdosNodeInfo = .{};
    if (sys.tdosNodeInfo(&node) != 0 or node.priv & 0x80 == 0) {
        io.screenLine("FPGAUPD requires privileged logon");
        return 1;
    }
    const heap = tdos.tdos.tpaHeapSlice();
    if (heap.len < SIZE) {
        io.screenLine("Not enough memory");
        return 1;
    }

    const image = blk: {
        const dir = split.rest[0 .. slash orelse break :blk readFile(drive, &name, heap)];
        // Only user 0 has directories.
        const user = sys.fUserNum(0xFF);
        _ = sys.fUserNum(0);
        defer _ = sys.fUserNum(@truncate(user));
        var cwd: [124]u8 = @splat(0);
        const before = tdos.tdos.SavedCwd.capture(drive, &cwd);
        defer _ = tdos.tdos.fatdirChdir(drive, before);
        if (tdos.tdos.fatdirChdir(drive, if (dir.len == 0) "/" else dir) != 0) break :blk null;
        break :blk readFile(drive, &name, heap);
    } orelse {
        io.screenFmt("{s} can't be read\r\n", .{source});
        return 1;
    };
    if (check(image)) |why| {
        io.screenFmt("{s}: {s}\r\n", .{ source, why });
        return 1;
    }
    return update(base, image, args.flags.opt_n);
}

fn update(base: u8, image: []u8, no_question: bool) usize {
    var there: [TRAILER]u8 = undefined;
    var request: Request = .{ .addr = SIZE - TRAILER, .len = TRAILER, .data_ptr = @intFromPtr(&there) };
    if (call(base + 1, std.mem.asBytes(&request)) != 0) {
        io.screenLine("The flash can't be read");
        return 1;
    }
    const old: *const Trailer = .of(&there);
    io.screenFmt("In the flash: {s}\r\nNew:          {s}\r\n", .{ if (old.isDesign()) old.name() else "another design", Trailer.of(image).name() });
    if (!no_question and !io.promptYesNo("Ok to update the FPGA (y/n)? ")) return 1;

    io.writeScreen("Don't switch off: writing ");
    request = .{ .len = SIZE, .data_ptr = @intFromPtr(image.ptr) };
    const result = call(base + 2, std.mem.asBytes(&request));
    io.writeScreen("\r\n");
    switch (result) {
        0 => {
            io.writeLine("The flash has the new design, read back and the same. It counts from the next time that the Pano is switched off and on.");
            return 0;
        },
        5 => {
            io.screenLine("The flash did NOT take the new design. Leave the Pano switched on, and run FPGAUPD again: switched off, it may not start any more.");
            return 1;
        },
        else => {
            io.screenLine("The system refused it. The flash is as it was.");
            return 1;
        },
    }
}

const Entry = struct {
    export fn main() callconv(.c) usize {
        return run();
    }
};

comptime {
    if (!builtin.is_test) _ = Entry;
    std.debug.assert(@sizeOf(Trailer) == 96 and @sizeOf(Info) == 128 and @sizeOf(Request) == 128);
}

const testing = std.testing;

test "only a whole design for the Pano G1 is taken" {
    const image = try testing.allocator.alloc(u8, SIZE);
    defer testing.allocator.free(image);
    @memset(image, 0xFF);
    const t: *Trailer = @constCast(Trailer.of(image));
    t.* = .{ .magic = "PanoRV1\x00".*, .kind = "FPGA".*, .board = "G1\x00\x00".*, .size = SIZE, .zero = 0, .version = ("1.0" ++ @as([37]u8, @splat(0))).*, .sum = undefined };
    std.crypto.hash.sha2.Sha256.hash(image[0 .. SIZE - 192], &t.sum, .{});
    try testing.expectEqual(null, check(image));
    try testing.expectEqualStrings("1.0", Trailer.of(image).name());
    try testing.expect(check(image[0 .. SIZE - 128]) != null);
    image[5] ^= 1;
    try testing.expectEqualStrings("it is damaged", check(image).?);
    image[5] ^= 1;
    t.kind = "KERN".*;
    try testing.expect(check(image) != null);
}
