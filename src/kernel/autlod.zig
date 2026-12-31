//! Automatic loading (`AUTLOD`): `COLDSTRT.AUT` when the system has started, and
//! `WARMSTRT.AUT` each time a session would ask for a command.
//!
//! As `AUTLOD.A`, with the names in `COLDFN` and `WARMFN` and the switches `LDCOLD`
//! and `LDWARM`. The file is a program for this CPU, or a text with commands as
//! `AUTOLOAD` writes it, which every CPU can read. Any other file is as good as
//! none: machines of several kinds can share a drive.

const std = @import("std");
const builtin = @import("builtin");
const cmdint = @import("cmdint.zig");
const conmgr = if (builtin.is_test) struct {} else @import("conmgr.zig");
const dspchr = if (builtin.is_test) struct {} else @import("dspchr.zig");
const elf_load = @import("elf_load.zig");
const hal = if (builtin.is_test) struct {} else @import("hal");
const osntry = if (builtin.is_test) struct {} else @import("osntry.zig");
const session = if (builtin.is_test) struct {} else @import("session.zig");
const sysgen_par = @import("sysgen_par.zig");

/// What the warm start of a session does.
pub const Warm = enum(u8) {
    /// Look for `WARMSTRT.AUT`.
    on,
    /// It runs, or has run. The next warm start runs it again.
    running,
    /// It runs, and one of its commands has failed.
    failed,
    /// The file wasn't there, or T-function 17 has turned this off.
    off,
};

pub const Line = [cmdint.MAX_LINE_LEN]u8;

pub const Found = union(enum) {
    nothing,
    /// Commands, separated by `\`.
    commands: []const u8,
    /// The name of a program.
    program: []const u8,
    too_long,
};

const RECORD = 128;
/// Room for a line of the full length with an end of line after each character.
const MAX_TEXT = 4 * RECORD;

/// The commands of a text. Each line is a command, or several with `\` between.
pub fn commandsOf(data: []const u8, out: *Line) Found {
    const end = std.mem.indexOfAny(u8, data, "\x00\x1A") orelse data.len;
    // In a text only filling comes after the end.
    if (end < data.len and data[end] == 0 and std.mem.trimEnd(u8, data[end..], "\x00\x1A").len != 0) return .nothing;
    for (data[0..end]) |ch| switch (ch) {
        ' '...'~', '\t', '\r', '\n' => {},
        else => return .nothing,
    };
    var n: usize = 0;
    var lines = std.mem.tokenizeAny(u8, data[0..end], "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        const sep = @intFromBool(n != 0);
        if (n + sep + line.len > out.len) return .too_long;
        if (n != 0) out[n] = '\\';
        @memcpy(out[n + sep ..][0..line.len], line);
        n += sep + line.len;
    }
    return if (n == 0) .nothing else .{ .commands = out[0..n] };
}

/// `D:NAME.TYP` for a name in FCB format. Without a drive, it is the current one.
pub fn nameOf(file: *const [12]u8, out: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(out);
    if (file[0] != 0) w.print("{c}:", .{'A' + file[0] - 1}) catch {};
    w.print("{s}.{s}", .{ std.mem.trimEnd(u8, file[1..9], " "), std.mem.trimEnd(u8, file[9..12], " ") }) catch {};
    return w.buffered();
}

fn load(file: *const [12]u8, out: *Line) osntry.Error!Found {
    var fcb: [36]u8 = @splat(0);
    fcb[0..12].* = file.*;
    fcb[6] |= 0x80; // read only
    if (try osntry.fOpen(&fcb) > 3) return .nothing;
    defer _ = osntry.fClose(&fcb) catch {};

    var data: [MAX_TEXT]u8 = undefined;
    var n: usize = 0;
    while (n < data.len) : (n += RECORD) {
        switch (try osntry.fReadSeq(&fcb)) {
            0 => {},
            1 => break, // the end
            else => return error.Aborted, // half of the commands are worse than none
        }
        data[n..][0..RECORD].* = osntry.dmaBuf().*;
        if (n == 0) {
            if (elf_load.isForThisCpu(data[0..RECORD])) return .{ .program = nameOf(file, out) };
        }
    }
    return commandsOf(data[0..n], out);
}

fn sayAbout(file: *const [12]u8, text: []const u8) void {
    var buf: [16]u8 = undefined;
    conmgr.writeStr(nameOf(file, &buf));
    conmgr.writeStr(text);
}

/// Before `conmgr.init`: from the first key on, Esc skips the cold-start file.
pub fn watchForSkip() void {
    if (sysgen_par.readConfig().ldcold != 0) conmgr.watchEsc();
}

/// `COLDLD`: once, in the first session, before anybody logs on.
pub fn cold(out: *Line) Found {
    const cfg = sysgen_par.readConfig();
    if (cfg.ldcold == 0) return .nothing;
    const found = load(&cfg.coldfn, out) catch blk: {
        conmgr.clearAbort();
        sayAbout(&cfg.coldfn, " can't be read\r\n");
        break :blk .nothing;
    };
    if (found != .nothing) {
        const window_end = hal.ticks50Hz() + conmgr.ESC_WINDOW;
        while (hal.ticks50Hz() < window_end) dspchr.delay(1);
    }
    const skip = conmgr.endWatchEsc();
    switch (found) {
        .nothing => return .nothing,
        .too_long => {
            sayAbout(&cfg.coldfn, " is too long\r\n");
            return .nothing;
        },
        else => {},
    }
    if (!skip) return found;
    sayAbout(&cfg.coldfn, " skipped: Esc was pressed\r\n");
    return .nothing;
}

/// `WARMLD`: when there is no other command to run. Null: ask the user for one.
pub fn warm(s: *session.SessionCtx, out: *Line) osntry.Error!Found {
    const cfg = sysgen_par.readConfig();
    if (cfg.ldwarm == 0 or s.warm == .off) return .nothing;
    // If it can't be read now, the next warm start tries again.
    s.warm = .failed;
    const found = try load(&cfg.warmfn, out);
    s.warm = .running;
    switch (found) {
        .nothing => s.warm = .off,
        .too_long => {
            sayAbout(&cfg.warmfn, " is too long\r\n");
            s.warm = .off;
            return .nothing;
        },
        else => {},
    }
    return found;
}

test "the commands of an autoload file" {
    const t = std.testing;
    var out: Line = undefined;
    try t.expectEqualStrings("DATE SET\\MENU", commandsOf("DATE SET\\MENU\r\n" ++ @as([30]u8, @splat(0x1A)), &out).commands);
    try t.expectEqualStrings("VER\\USER\\DIR B:", commandsOf("\nVER\n  \n USER \r\nDIR B:", &out).commands);
    try t.expectEqualStrings("VER", commandsOf("VER\n\x00\x00\x00", &out).commands);
    try t.expectEqualStrings("VER", commandsOf("VER\x1aold text \x05", &out).commands);
    try t.expectEqual(Found.nothing, commandsOf("", &out));
    try t.expectEqual(Found.nothing, commandsOf(" \r\n\x1a", &out));
    // Programs of other machines: .CMD, .COM, and one that begins like a text.
    try t.expectEqual(Found.nothing, commandsOf("\x01\x20\x00\x00\x00\x20", &out));
    try t.expectEqual(Found.nothing, commandsOf("\xc3\x00\x01", &out));
    try t.expectEqual(Found.nothing, commandsOf("AB\x00\x00\x10", &out));

    const full: Line = @splat('X');
    try t.expectEqualStrings(&full, commandsOf(full ++ "\r\n", &out).commands);
    try t.expectEqual(Found.too_long, commandsOf(full ++ "X", &out));
    try t.expectEqual(Found.too_long, commandsOf(full[1..].* ++ "\r\nY", &out));
}

test "the name of an autoload file" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("COLDSTRT.AUT", nameOf("\x00COLDSTRTAUT", &buf));
    try std.testing.expectEqualStrings("B:RV.A", nameOf("\x02RV      A  ", &buf));
}
