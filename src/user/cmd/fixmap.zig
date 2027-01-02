const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");

pub const CliError = error{
    Help,
    NoDrive,
    InvalidDrive,
};

fn trimAscii(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

pub fn parseDriveArg(tail: []const u8) CliError!u8 {
    const trimmed = trimAscii(tail);
    if (trimmed.len == 0) return error.NoDrive;
    if (std.mem.eql(u8, trimmed, "?") or std.mem.eql(u8, trimmed, ";?") or std.ascii.eqlIgnoreCase(trimmed, ";H")) {
        return error.Help;
    }
    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    const tok = it.next() orelse return error.NoDrive;
    if (it.next() != null) return error.InvalidDrive;
    if (tok.len == 1 or (tok.len == 2 and tok[1] == ':')) {
        const ch = std.ascii.toUpper(tok[0]);
        if (ch >= 'A' and ch <= 'P') return ch - 'A';
    }
    return error.InvalidDrive;
}

fn hasPrivilege() bool {
    var ni: tdos.sys.TdosNodeInfo = .{};
    return tdos.sys.tdosNodeInfo(&ni) == 0 and (ni.priv & 0x80) != 0;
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

fn isLocalDiskDrive(drv: u8) bool {
    if (tdos.tdos.diskioLookup() == null) return false;
    var dinfo: tdos.tdos.LocalDriveInfo = .{};
    return tdos.tdos.diskioDriveInfo(drv, &dinfo) == tdos.tdos.DISKIO_OK;
}

fn queryFreeBlocks(drv: u8) ?u16 {
    var ai: tdos.sys.TdosAllocInfo = .{ .drv = drv };
    if (tdos.sys.tdosAllocInfo(&ai) != 0) return null;
    return ai.free_blks;
}

fn printUsage() void {
    tdos.io.screenLine("Usage: FIXMAP d:");
    tdos.io.screenLine("  Regenerates a CP/M TurboDOS allocation map (T-11). Blocked on non-CP/M drives.");
}

fn runMain() usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const drv = parseDriveArg(tail) catch |err| {
        switch (err) {
            error.Help => {
                printUsage();
                return 0;
            },
            error.NoDrive => tdos.io.screenLine("No drive specified"),
            error.InvalidDrive => tdos.io.screenLine("Invalid drive"),
        }
        return 1;
    };

    if (!hasPrivilege()) {
        tdos.io.screenLine("Non-privileged user");
        return 1;
    }

    const login_vec = tdos.sys.drvLoginVec();
    if ((login_vec & (@as(u16, 1) << @intCast(drv))) == 0) {
        tdos.io.screenLine("Unable to regenerate disk map");
        return 1;
    }

    const drv_ch: u8 = 'A' + drv;

    // FIXMAP is a CP/M / TurboDOS allocation map utility: block on FAT, tdfsd, and VFS LFN drives.
    const caps = tdos.fs_cap.probeDrive(drv);
    if (caps.kind != .cpm or isLocalDiskDrive(drv)) {
        tdos.io.screenFmt("FIXMAP is only supported on CP/M drives (drive {c}: is not a CP/M drive)\r\n", .{drv_ch});
        tdos.io.screenLine("Unable to regenerate disk map");
        return 1;
    }

    tdos.io.screenFmt("OK to regenerate disk map on drive {c}? ", .{drv_ch});
    var conf_buf: [32]u8 = undefined;
    const conf = readLine(&conf_buf);
    if (conf.len == 0 or (conf[0] != 'Y' and conf[0] != 'y')) return 0;

    if (tdos.tdos.tdosLockDrive(drv, true) != 0) {
        tdos.io.screenLine("Unable to regenerate disk map");
        return 1;
    }
    defer _ = tdos.tdos.tdosLockDrive(drv, false);

    const before_free = queryFreeBlocks(drv);
    tdos.io.screenLine("Regenerating disk map");
    if (tdos.tdos.tdosRebuildMap(drv) != 0) {
        tdos.io.screenLine("Unable to regenerate disk map");
        return 1;
    }

    const after_free = queryFreeBlocks(drv);
    if (before_free != null and after_free != null and after_free.? > before_free.?) {
        tdos.io.writeFmt("Disk map regenerated, {d} blocks gained\r\n", .{after_free.? - before_free.?});
    } else {
        tdos.io.writeLine("Disk map regenerated");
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

test "fixmap parseDriveArg" {
    try std.testing.expectError(error.NoDrive, parseDriveArg(""));
    try std.testing.expectError(error.InvalidDrive, parseDriveArg("Q:"));
    try std.testing.expectError(error.InvalidDrive, parseDriveArg("A: B:"));
    try std.testing.expectError(error.Help, parseDriveArg(";?"));
    try std.testing.expectEqual(@as(u8, 2), try parseDriveArg("c:"));
    try std.testing.expectEqual(@as(u8, 1), try parseDriveArg("B"));
}
