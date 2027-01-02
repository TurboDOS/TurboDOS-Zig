//! `CPU2 {START | STOP | STATUS}`: the second core of a Pano Logic G1, which runs a
//! TurboDOS of its own (`OSSLAVEI.SYS`). Without a word it starts the core, if it doesn't
//! run, and shows its console until Ctrl-] D. The core goes on then.
//!
//! The console is a comm channel. What the core prints while nobody shows it waits there,
//! and when a kilobyte waits, so does the core.

const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const comm = tdos.comm;
const io = tdos.io;
const sys = tdos.sys;
const wait = tdos.wait;

const ESCAPE = 0x1D; // Ctrl-]
const ATTENTION = 0x13;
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

const Key = union(enum) { none, send: u8, leave, help };

/// What a key means. `escaped`: Ctrl-] came before it.
fn keyOf(key: u8, escaped: *bool) Key {
    if (!escaped.*) {
        if (key != ESCAPE) return .{ .send = key };
        escaped.* = true;
        return .none;
    }
    escaped.* = false;
    return switch (key) {
        ESCAPE => .{ .send = ESCAPE },
        'A', 'a' => .{ .send = ATTENTION },
        'D', 'd' => .leave,
        else => .help,
    };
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
        io.writeLine("Usage: CPU2 {START | STOP | STATUS}    (without a word: shows its console)");
        return 1;
    };
    var name: [128]u8 = ("SECCPU  " ++ @as([120]u8, @splat(0))).*;
    const base = call(0, &name);
    var info: Info = .{};
    if (base == 0 or base == 0xFF or call(base, std.mem.asBytes(&info)) != 0) {
        io.writeLine("This system has no second core, or the FPGA's design is too old for it");
        return 1;
    }
    if (word == .status) {
        io.writeLine(describe(info));
        return 0;
    }
    if (word != .show or info.running == 0 or info.power != 0) {
        var none: [128]u8 = @splat(0);
        if (call(base + @as(u8, if (word == .stop) 2 else 1), &none) != 0) {
            io.writeLine("CPU2 requires privileged logon");
            return 1;
        }
        io.writeLine(if (word == .stop) "The second core is stopped" else "The second core is starting");
    }
    if (word != .show) return 0;
    if (info.channel == 0xFF) {
        io.writeLine("No comm channel is its console (COMAST in the .PAR file)");
        return 1;
    }
    return show(base, info.channel);
}

fn show(base: u8, channel: u8) usize {
    comm.claim(channel) catch |err| {
        io.writeFmt("Its console: {s}\r\n", .{comm.describe(err)});
        return 1;
    };
    defer comm.release(channel);
    // The handshake, so that nothing gets lost
    comm.setRate(channel, comm.CTS_HANDSHAKE | 2);
    io.writeLine("[Console of the second core. Ctrl-] D goes back, Ctrl-] A is its attention key]");
    var escaped = false;
    while (true) {
        var items = [_]wait.Item{.ofChannels(@as(u32, 1) << @intCast(channel), .{ .readable = true })};
        // Keys are looked for with each tick
        _ = wait.wait(&items, 1) catch {};
        var buf: [256]u8 = undefined;
        const n = comm.readBlock(channel, &buf) catch 0;
        for (buf[0..n]) |c| sys.cRawWrite(c);
        while (sys.cStat() != 0) switch (keyOf(sys.cRawIo(0xFF), &escaped)) {
            .none => {},
            .send => |key| {
                const at = comm.writeBlock(channel, &.{key}) catch 0;
                if (at == 0) sys.cRawWrite(0x07);
            },
            .leave => {
                io.writeLine("\r\n[The second core goes on]");
                return 0;
            },
            .help => io.writeStr("\r\n[Ctrl-] D: back. A: attention key. Ctrl-] again: sends it]\r\n"),
        };
        if (n > 0) continue;
        var info: Info = .{};
        if (call(base, std.mem.asBytes(&info)) != 0 or info.running == 0 or info.power != 0) {
            io.writeFmt("\r\n[{s}]\r\n", .{describe(info)});
            return 0;
        }
    }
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

test "Ctrl-] begins a command, and sends itself" {
    var escaped = false;
    try testing.expectEqual(Key{ .send = 'd' }, keyOf('d', &escaped));
    try testing.expectEqual(Key.none, keyOf(ESCAPE, &escaped));
    try testing.expectEqual(Key.leave, keyOf('d', &escaped));
    for ([_]u8{ ESCAPE, 'a' }, [_]u8{ ESCAPE, ATTENTION }) |key, sent| {
        _ = keyOf(ESCAPE, &escaped);
        try testing.expectEqual(Key{ .send = sent }, keyOf(key, &escaped));
    }
    _ = keyOf(ESCAPE, &escaped);
    try testing.expectEqual(Key.help, keyOf('x', &escaped));
    try testing.expect(!escaped);
}
