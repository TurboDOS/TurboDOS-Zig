//! The directories that processes of this machine are in on server drives.
//!
//! `tdfsd` keeps the current directory of a process (`T-41 FATDIR` `CHDIR`) with the
//! link, and forgets it when it restarts or gives this machine up. The process would
//! then be in the root without knowing: the next `DELETE` would delete there. So the
//! path is also kept here, and `netreq` sends it again before it uses the drive.

const std = @import("std");
const builtin = @import("builtin");

const hal = if (builtin.is_test) TestHal else @import("hal");

/// What `GETCWD` can return, with its NUL.
const MAX_PATH = 124;
const MAX_DIRS = 32;

const Dir = struct {
    used: bool = false,
    pid: u8 = 0,
    drv: u8 = 0,
    did: u16 = 0,
    /// `link_v3.crashEpoch()` when the server was told last.
    epoch: u64 = 0,
    lost: bool = false,
    len: u8 = 0,
    path: [MAX_PATH]u8 = undefined,
};

var dirs: [MAX_DIRS]Dir = @splat(.{});

/// The drives where a process, or an earlier one with its number, isn't in the root.
var away: [256]u16 = @splat(0);

pub const State = union(enum) {
    /// The server knows the directory, or it is the root.
    ok,
    /// The server has to be told this path again. It is in `buf`.
    lost: []const u8,
    /// It has forgotten the directory, and its path isn't known here.
    unknown,
};

fn bit(drv: u8) u16 {
    return @as(u16, 1) << @intCast(drv & 0x0F);
}

fn find(pid: u8, drv: u8) ?*Dir {
    for (&dirs) |*d| {
        if (d.used and d.pid == pid and d.drv == drv & 0x0F) return d;
    }
    return null;
}

pub fn isAway(pid: u8, drv: u8) bool {
    return away[pid] & bit(drv) != 0;
}

/// The server has done `CHDIR path` for process `pid`, in the link epoch `epoch`.
pub fn note(pid: u8, drv: u8, did: u16, path: []const u8, epoch: u64) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    const known = find(pid, drv);
    const at_root = away[pid] & bit(drv) == 0;
    var buf: [MAX_PATH]u8 = undefined;
    const old: ?[]const u8 = if (known) |d| d.path[0..d.len] else if (at_root) "/" else null;
    const new = join(&buf, old, path);

    if (new) |p| if (p.len == 1) {
        if (known) |d| d.used = false;
        away[pid] &= ~bit(drv);
        return;
    };
    away[pid] |= bit(drv);
    const d = known orelse for (&dirs) |*free| {
        if (!free.used) break free;
    } else return;
    const p = new orelse {
        d.used = false;
        return;
    };
    d.* = .{ .used = true, .pid = pid, .drv = drv & 0x0F, .did = did, .epoch = epoch, .len = @intCast(p.len) };
    @memcpy(d.path[0..p.len], p);
}

/// The process is in the root of the drive.
pub fn forget(pid: u8, drv: u8) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    if (find(pid, drv)) |d| d.used = false;
    away[pid] &= ~bit(drv);
}

/// `CHDIR path` was sent and not answered, so the server may have done it or not. Until
/// it has been told again, the process stays where it was, or is in the root if it
/// wanted to go there.
pub fn unsure(pid: u8, drv: u8, did: u16, path: []const u8) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    const known = find(pid, drv);
    const was_away = away[pid] & bit(drv) != 0;
    away[pid] |= bit(drv);
    const d = known orelse for (&dirs) |*free| {
        if (!free.used) break free;
    } else return;
    const to_root = std.mem.eql(u8, std.mem.sliceTo(path, 0), "/");
    if (known == null) {
        if (was_away and !to_root) return; // the path wasn't known before either
        d.* = .{ .used = true, .pid = pid, .drv = drv & 0x0F, .did = did };
    }
    if (known == null or to_root) {
        d.path[0] = '/';
        d.len = 1;
    }
    d.lost = true;
}

/// Server `did` has no longer anything of process `pid`.
pub fn serverLost(pid: u8, did: u16) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    for (&dirs) |*d| {
        if (d.used and d.pid == pid and d.did == did) d.lost = true;
    }
}

/// If process `pid` can use the drive in the link epoch `epoch`.
pub fn state(pid: u8, drv: u8, epoch: u64, buf: *[128]u8) State {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    if (away[pid] & bit(drv) == 0) return .ok;
    const d = find(pid, drv) orelse return .unknown;
    if (!d.lost and d.epoch == epoch) return .ok;
    @memset(buf, 0);
    @memcpy(buf[0..d.len], d.path[0..d.len]);
    return .{ .lost = buf[0..d.len] };
}

/// Where `path` leads from the directory `from`, as `tdfsd` reads it: with `/` or `\`,
/// perhaps a drive in front, and `.` and `..`. Null if that isn't known or too long.
fn join(buf: *[MAX_PATH]u8, from: ?[]const u8, path: []const u8) ?[]const u8 {
    var rest = path;
    if (rest.len >= 2 and rest[1] == ':') rest = rest[2..];
    var len: usize = 0; // without the `/` at the end
    if (!isAbsolute(rest)) {
        const start = std.mem.trimEnd(u8, from orelse return null, "/");
        @memcpy(buf[0..start.len], start);
        len = start.len;
    }
    var parts = std.mem.tokenizeAny(u8, rest, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            len = std.mem.lastIndexOfScalar(u8, buf[0..len], '/') orelse 0;
            continue;
        }
        if (len + 1 + part.len >= MAX_PATH) return null;
        buf[len] = '/';
        @memcpy(buf[len + 1 ..][0..part.len], part);
        len += 1 + part.len;
    }
    return if (len == 0) "/" else buf[0..len];
}

/// If `CHDIR path` doesn't depend on the directory the process is in.
pub fn isAbsolute(path: []const u8) bool {
    const rest = if (path.len >= 2 and path[1] == ':') path[2..] else path;
    return rest.len > 0 and (rest[0] == '/' or rest[0] == '\\');
}

// --- Host unit tests ---

const TestHal = struct {
    pub fn disableInterrupts() usize {
        return 0;
    }
    pub fn restoreInterrupts(_: usize) void {}
};

pub fn testReset() void {
    dirs = @splat(.{});
    away = @splat(0);
}

test "join follows a path as tdfsd does" {
    var buf: [MAX_PATH]u8 = undefined;
    const cases = [_]struct { ?[]const u8, []const u8, ?[]const u8 }{
        .{ "/", "SUB", "/SUB" },
        .{ "/SUB", "A\\B", "/SUB/A/B" },
        .{ "/SUB/A", "..", "/SUB" },
        .{ "/SUB", "../..", "/" },
        .{ "/SUB", "/", "/" },
        .{ "/SUB", "A:\\X/./Y", "/X/Y" },
        .{ "/SUB", "", "/SUB" },
        .{ null, "/X", "/X" },
        .{ null, "X", null },
        .{ "/", &@as([123]u8, @splat('N')), null },
    };
    for (cases) |c| {
        const got = join(&buf, c[0], c[1]);
        if (c[2]) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expect(got == null);
    }
}

test "a directory is lost with the link, and a full table is noticed" {
    testReset();
    defer testReset();
    var buf: [128]u8 = undefined;
    note(7, 1, 0x0101, "SUB", 3);
    try std.testing.expectEqual(State.ok, state(7, 1, 3, &buf));
    try std.testing.expectEqualStrings("/SUB", state(7, 1, 4, &buf).lost);
    try std.testing.expectEqual(State.ok, state(7, 2, 4, &buf));
    try std.testing.expectEqual(State.ok, state(8, 1, 4, &buf));
    note(7, 1, 0x0101, "/SUB", 4);
    try std.testing.expectEqual(State.ok, state(7, 1, 4, &buf));
    serverLost(7, 0x0101);
    try std.testing.expectEqualStrings("/SUB", state(7, 1, 4, &buf).lost);
    note(7, 1, 0x0101, "/", 4);
    try std.testing.expect(!isAway(7, 1));

    // No answer to CHDIR: back to where the process was, or to the root if it wanted that.
    unsure(7, 1, 0x0101, "SUB");
    try std.testing.expectEqualStrings("/", state(7, 1, 4, &buf).lost);
    note(7, 1, 0x0101, "/", 4);
    try std.testing.expect(!isAway(7, 1));
    note(7, 1, 0x0101, "SUB", 4);
    unsure(7, 1, 0x0101, "X");
    try std.testing.expectEqualStrings("/SUB", state(7, 1, 4, &buf).lost);
    unsure(7, 1, 0x0101, "/\x00\x00");
    try std.testing.expectEqualStrings("/", state(7, 1, 4, &buf).lost);
    note(7, 1, 0x0101, "/", 4);

    for (0..MAX_DIRS + 1) |i| note(@intCast(i), 0, 0x0101, "SUB", 4);
    try std.testing.expectEqual(State.ok, state(MAX_DIRS - 1, 0, 4, &buf));
    try std.testing.expectEqual(State.unknown, state(MAX_DIRS, 0, 4, &buf));
    forget(MAX_DIRS, 0);
    try std.testing.expectEqual(State.ok, state(MAX_DIRS, 0, 5, &buf));
}
