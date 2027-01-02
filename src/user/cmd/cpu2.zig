//! `CPU2 {START | STOP | STATUS}`: the second core of a Pano Logic G1, which runs a
//! TurboDOS of its own (`OSSLAVEI.SYS`). Without a word it starts the core, if it doesn't
//! run, and shows its console, as Alt-F5 does. Alt-F1 to Alt-F4 lead back to the sessions
//! of this one, and so does Ctrl-] D on a console without these keys.

const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const io = tdos.io;
const sys = tdos.sys;

const DOWN = 0x5555;

/// The record of the T-41 module `"SECCPU  "`.
const Info = extern struct {
    running: u8 = 0,
    channel: u8 = 0xFF,
    power: u16 align(1) = 0,
    rsvd: [124]u8 = @splat(0),
};

fn call(function: u8, record: *[128]u8) u8 {
    var req: sys.TdosUserFunc = .{ .route_ch = 0, .func_bl = function, .buf_ptr = @intFromPtr(record) };
    if (sys.tdosUserFunc(&req) >= 0xFFFF) return 0xFF;
    return @truncate(req.ax_out);
}

const Word = enum { show, start, stop, status };

/// Null: not one of them.
fn parse(tail: []const u8) ?Word {
    var rest = tail;
    const word = tdos.args.nextToken(&rest) orelse return .show;
    if (tdos.args.nextToken(&rest) != null) return null;
    inline for (.{ .{ "START", Word.start }, .{ "STOP", Word.stop }, .{ "STATUS", Word.status } }) |known| {
        if (std.ascii.eqlIgnoreCase(word, known[0])) return known[1];
    }
    return null;
}

fn describe(info: Info) []const u8 {
    if (info.running == 0) return "The second core is stopped";
    return switch (info.power) {
        0 => "The second core is running",
        DOWN => "The system of the second core has shut down",
        else => "The system of the second core has ended with a fault",
    };
}

fn run() usize {
    var tail: tdos.args.TailBuffer = undefined;
    const word = parse(tdos.args.readTail(&tail)) orelse {
        io.screenLine("Usage: CPU2 {START | STOP | STATUS}    (without a word: shows its console)");
        return 1;
    };
    var name: [128]u8 = ("SECCPU  " ++ @as([120]u8, @splat(0))).*;
    const base = call(0, &name);
    var info: Info = .{};
    if (base == 0 or base == 0xFF or call(base, std.mem.asBytes(&info)) != 0) {
        io.screenLine("This system has no second core, or the FPGA's design is too old for it");
        return 1;
    }
    if (word == .status) {
        io.writeLine(describe(info));
        return 0;
    }
    if (word != .show or info.running == 0 or info.power != 0) {
        var none: [128]u8 = @splat(0);
        if (call(base + @as(u8, if (word == .stop) 2 else 1), &none) != 0) {
            io.screenLine("CPU2 requires privileged logon");
            return 1;
        }
        io.writeLine(if (word == .stop) "The second core is stopped" else "The second core is starting");
    }
    if (word != .show) return 0;
    var none: [128]u8 = @splat(0);
    if (call(base + 3, &none) != 0) {
        io.screenLine("Only a session on the Pano's own console can show it");
        return 1;
    }
    return 0;
}

const Entry = struct {
    export fn main() callconv(.c) usize {
        return run();
    }
};

comptime {
    if (!builtin.is_test) _ = Entry;
    std.debug.assert(@sizeOf(Info) == 128);
}

const testing = std.testing;

test "words of the command" {
    try testing.expectEqual(Word.show, parse("").?);
    try testing.expectEqual(Word.stop, parse(" stop").?);
    try testing.expectEqual(null, parse("START NOW"));
    try testing.expectEqual(null, parse("GO"));
}
