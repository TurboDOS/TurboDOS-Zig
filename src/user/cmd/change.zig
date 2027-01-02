const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");

pub const CliOpts = struct {
    drive_mask: u16 = 0,
    wildcard: bool = false,
    opt_n: bool = false,
    needs_prompt: bool = false,
};

pub const CliError = error{
    Help,
    InvalidDrive,
    InvalidOption,
};

fn trimAscii(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

pub fn parseDriveList(text: []const u8, mask: *u16, wildcard: *bool) CliError!void {
    for (text) |c| {
        if (c == ' ' or c == '\t' or c == ':' or c == ',') continue;
        if (c == '*') {
            wildcard.* = true;
            continue;
        }
        const up = std.ascii.toUpper(c);
        if (up >= 'A' and up <= 'P') {
            mask.* |= @as(u16, 1) << @intCast(up - 'A');
            continue;
        }
        return error.InvalidDrive;
    }
}

pub fn parseCli(tail: []const u8) CliError!CliOpts {
    var opts: CliOpts = .{};
    const trimmed = trimAscii(tail);
    if (trimmed.len == 0) {
        opts.needs_prompt = true;
        return opts;
    }

    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "?") or std.mem.eql(u8, tok, ";?") or std.ascii.eqlIgnoreCase(tok, ";H")) {
            return error.Help;
        }
        if (tok[0] == ';') {
            if (tok.len < 2) return error.InvalidOption;
            for (tok[1..]) |c| {
                switch (std.ascii.toUpper(c)) {
                    'N' => opts.opt_n = true,
                    ';' => {},
                    else => return error.InvalidOption,
                }
            }
            continue;
        }
        if (std.mem.indexOfScalar(u8, tok, ';')) |semi| {
            const left = tok[0..semi];
            if (left.len > 0) try parseDriveList(left, &opts.drive_mask, &opts.wildcard);
            const right = tok[semi + 1 ..];
            if (right.len == 0) return error.InvalidOption;
            for (right) |c| {
                switch (std.ascii.toUpper(c)) {
                    'N' => opts.opt_n = true,
                    ';' => {},
                    else => return error.InvalidOption,
                }
            }
            continue;
        }
        try parseDriveList(tok, &opts.drive_mask, &opts.wildcard);
    }

    if (opts.drive_mask == 0 and !opts.wildcard) {
        opts.needs_prompt = true;
    }
    return opts;
}

pub fn formatDriveMask(mask: u16, out: *[16]u8) []const u8 {
    var n: usize = 0;
    for (0..16) |d| {
        if ((mask & (@as(u16, 1) << @intCast(d))) != 0) {
            out[n] = 'A' + @as(u8, @intCast(d));
            n += 1;
        }
    }
    return out[0..n];
}

fn readLine(out: []u8) []const u8 {
    var rbuf: [128]u8 = @splat(0);
    rbuf[0] = @intCast(@min(out.len, 125));
    _ = tdos.sys.cReadStr(&rbuf);
    const n: usize = @min(@as(usize, rbuf[1]), out.len);
    @memcpy(out[0..n], rbuf[2 .. 2 + n]);
    tdos.io.writeScreen("\r\n");
    return trimAscii(out[0..n]);
}

fn unlockMask(mask: u16) void {
    for (0..16) |d| {
        if ((mask & (@as(u16, 1) << @intCast(d))) != 0) {
            _ = tdos.tdos.tdosLockDrive(@intCast(d), false);
        }
    }
}

fn printUsage() void {
    tdos.io.screenLine("Usage: CHANGE {drivelist} {;N}");
    tdos.io.screenLine("  Flushes and releases drives before media removal or shutdown.");
    tdos.io.screenLine("  drivelist  Drive letters A..P (e.g. BCD) or * for all active drives");
    tdos.io.screenLine("  ;N         Bypass pause for <CR>");
}

fn runMain() usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    var opts = parseCli(tail) catch |err| {
        switch (err) {
            error.Help => {
                printUsage();
                return 0;
            },
            error.InvalidDrive => tdos.io.screenLine("Invalid drive(s) requested"),
            error.InvalidOption => tdos.io.screenLine("Invalid option"),
        }
        return 1;
    };

    if (opts.needs_prompt) {
        tdos.io.writeScreen("Change drive(s): ");
        var line_buf: [64]u8 = undefined;
        const line = readLine(&line_buf);
        if (line.len == 0) return 0;
        parseDriveList(line, &opts.drive_mask, &opts.wildcard) catch {
            tdos.io.screenLine("Invalid drive(s) requested");
            return 1;
        };
        if (opts.drive_mask == 0 and !opts.wildcard) return 0;
    }

    const login_vec = tdos.sys.drvLoginVec();
    var target_mask: u16 = opts.drive_mask;
    if (opts.wildcard) {
        target_mask |= login_vec;
    }
    if (target_mask == 0 or (target_mask & ~login_vec) != 0) {
        tdos.io.screenLine("Invalid drive(s) requested");
        return 1;
    }

    var list_buf: [16]u8 = undefined;
    tdos.io.writeFmt("Change drive(s) {s}\r\n", .{formatDriveMask(target_mask, &list_buf)});

    // Step 1: Lock every requested drive via T-25.
    var locked_mask: u16 = 0;
    var busy_mask: u16 = 0;
    for (0..16) |d| {
        const bit = @as(u16, 1) << @intCast(d);
        if ((target_mask & bit) == 0) continue;
        if (tdos.tdos.tdosLockDrive(@intCast(d), true) == 0) {
            locked_mask |= bit;
        } else {
            busy_mask |= bit;
        }
    }

    if (busy_mask != 0) {
        unlockMask(locked_mask);
        tdos.io.screenFmt("Following drive(s) in use: {s}\r\n", .{formatDriveMask(busy_mask, &list_buf)});
        return 1;
    }
    defer unlockMask(locked_mask);

    // Step 2: Flush and free buffers unconditionally via T-26 (DH = 0x80).
    var fail_mask: u16 = 0;
    for (0..16) |d| {
        const bit = @as(u16, 1) << @intCast(d);
        if ((locked_mask & bit) == 0) continue;
        if (tdos.tdos.tdosFlushBuffers(@intCast(d), 0x80) != 0) {
            fail_mask |= bit;
        }
    }

    if (fail_mask != 0) {
        tdos.io.screenFmt("Unable to free drive(s): {s}\r\n", .{formatDriveMask(fail_mask, &list_buf)});
        return 1;
    }

    // Step 3: Wait for operator unless ;N was specified.
    if (!opts.opt_n) {
        tdos.io.writeScreen("Enter <CR> when change complete ");
        var dummy: [32]u8 = undefined;
        _ = readLine(&dummy);

        // Re-invalidate cache/mounts after media change before unlocking.
        for (0..16) |d| {
            const bit = @as(u16, 1) << @intCast(d);
            if ((locked_mask & bit) == 0) continue;
            _ = tdos.tdos.tdosFlushBuffers(@intCast(d), 0x80);
        }
    }

    return 0;
}

const Entry = struct {
    export fn main() callconv(.c) usize {
        return runMain();
    }
};

comptime {
    if (!builtin.is_test) _ = Entry;
}

// --- Host Unit Tests ---

test "change parseCli and formatDriveMask" {
    const o0 = try parseCli("");
    try std.testing.expect(o0.needs_prompt);

    const o1 = try parseCli("BCD");
    try std.testing.expectEqual(@as(u16, 0b0000_1110), o1.drive_mask);
    try std.testing.expect(!o1.opt_n);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("BCD", formatDriveMask(o1.drive_mask, &buf));

    const o2 = try parseCli("* ;N");
    try std.testing.expect(o2.wildcard);
    try std.testing.expect(o2.opt_n);

    const o3 = try parseCli("b:;n");
    try std.testing.expectEqual(@as(u16, 0b0010), o3.drive_mask);
    try std.testing.expect(o3.opt_n);

    try std.testing.expectError(error.InvalidDrive, parseCli("Q"));
    try std.testing.expectError(error.InvalidOption, parseCli("B ;X"));
    try std.testing.expectError(error.Help, parseCli("?"));
}
