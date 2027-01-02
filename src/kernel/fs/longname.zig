//! Files and directories by path and handle on the drives of a server (`tdfsd`).
//!
//! Uses the module `LONGNAME` for `T-41`, which tdfsd's `docs/link-protocol.md` describes. A
//! server without it has only names of 8.3 for this machine: `error.NotSupported`.
//!
//! An open file is one of the server, with the same token as in an FCB. So whole records go
//! with `C-33` and `C-34`, which carry more than `READ` and `WRITE` of the module, and after
//! a restart the server finds the file again.

const std = @import("std");
const netdir = @import("../netdir.zig");
const netreq = @import("../netreq.zig");
const paths = @import("paths.zig");
const tdfsd_fs = @import("tdfsd_fs.zig");

pub const Error = error{NotSupported} || netreq.Error || paths.PathError;

/// The functions, from the base on.
const PUT = 0;
const OPEN = 1;
const DIROPEN = 2;
const NEXT = 3;
const DIRCLOSE = 4;
const STAT = 5;
const STATH = 6;
const NAME = 7;
const DELETE = 8;
const RENAME = 9;
const MKDIR = 10;
const RMDIR = 11;
const CHANGE = 12;
const CHDIR = 13;
const GETCWD = 14;
const READ = 15;
const WRITE = 16;
const SETLEN = 17;

const BASE = 0x10;
comptime {
    if (BASE + CHDIR != netreq.LONGNAME_CHDIR) @compileError("netreq treats CHDIR in a special way");
}

/// In the record of a request with a path: what of it is in the request itself.
const TAIL = 112;
/// What one `PUT` takes.
const PART = 124;
/// In an entry, and in `READ` and `WRITE`.
const HEAD = 96;

/// Flags of a request with a path.
const MAKE = 0x01;
const EXCLUSIVE = 0x02;
const TRUNCATE = 0x04;
const NO_GLOBAL = 0x08;

/// The name, user area and token of an open file, or what stands for a listing, as the server wants
/// them back.
const File = [25]u8;
const RECORD = 128;
/// What `C-33` and `C-34` can reach.
const MAX_RECORD = 0x10_0000;
/// Positions have 48 bits in a message.
const MAX_FILE: u64 = (1 << 47) - 1;

const Handle = struct {
    used: bool = false,
    is_dir: bool = false,
    drv: u8 = 0,
    /// The process of the session, as the server knows it.
    pid: u8 = 0,
    /// Whose drive `drv` was when the file was opened.
    unit: u8 = 0,
    did: u16 = 0,
    gen: u16 = 0,
    sharing: u8 = 0,
    file: File = undefined,
    /// In the file, or the index in a directory.
    pos: u64 = 0,
};

const MAX_HANDLES = 64;
/// In all handles of server drives, and in none of `fat_fs`.
const MARK = 1 << 30;

var handles: [MAX_HANDLES]Handle = @splat(.{});
var next_gen: u16 = 0;
var bases: tdfsd_fs.ModuleBases = @splat(.{});

pub fn isRemote(number: u32) bool {
    return number & MARK != 0;
}

fn handleOf(number: u32) Error!*Handle {
    const idx = number & 0xFF;
    if (idx >= MAX_HANDLES) return error.BadHandle;
    const h = &handles[idx];
    if (!h.used or h.pid != (try netreq.currentSession()).pid or numberOf(h) != number) return error.BadHandle;
    return h;
}

fn numberOf(h: *const Handle) u32 {
    return MARK | @as(u32, h.gen) << 8 | @as(u32, @intCast(h - &handles[0]));
}

/// The server has closed the files of this process.
pub fn forgetHandles(pid: u8) void {
    for (&handles) |*h| {
        if (h.pid == pid) h.used = false;
    }
}

/// A handle whose drive is still the one it was opened on.
fn ready(number: u32, directory: ?bool) Error!*Handle {
    const h = try handleOf(number);
    const entry = (try netreq.currentSession()).drives[h.drv];
    if (entry.flag != h.unit or entry.target != h.did) return error.InvalidDrive;
    if (directory) |d| if (h.is_dir != d) return if (d) error.NotDirectory else error.IsDirectory;
    return h;
}

pub fn handleDrive(number: u32) Error!u8 {
    return (try handleOf(number)).drv;
}

// --- Messages ---

const Record = [RECORD]u8;

fn get(comptime T: type, rec: *const Record, at: usize) T {
    return std.mem.readInt(T, rec[at..][0..@divExact(@bitSizeOf(T), 8)], .little);
}

fn put(comptime T: type, rec: *Record, at: usize, value: T) void {
    std.mem.writeInt(T, rec[at..][0..@divExact(@bitSizeOf(T), 8)], value, .little);
}

const Answer = enum(u8) { ok = 0, end = 1, again = 0xFE, _ };

/// Sends function `fun` with the record, and gets the one of the reply in it.
fn request(drv: u8, fun: u8, rec: *Record) Error!Answer {
    return (try requestEpoch(drv, fun, rec, 0))[0];
}

/// The same, and the link epoch in which it was done. `bh` is for this machine only.
fn requestEpoch(drv: u8, fun: u8, rec: *Record, bh: u8) Error!struct { Answer, u64 } {
    const base = try lookup(drv);
    var regs: netreq.Regs = .{
        .cl = 41,
        .ch = 0x10 | drv,
        .bl = base +% fun,
        .bh = bh,
        .dl = drv,
        .dh = if (fun == CHDIR) 1 else 0,
    };
    const epoch = netreq.callTFunctionEpoch(&regs, null, rec, rec) catch |err| {
        if (err == error.PeerRestarted) bases[drv] = .{};
        return err;
    };
    const al: Answer = @fromBackingInt(regs.al);
    return .{ switch (al) {
        .ok, .end, .again => al,
        else => return errorOf(regs.al),
    }, epoch };
}

fn lookup(drv: u8) (error{NotSupported} || netreq.Error)!u8 {
    return tdfsd_fs.lookupModule(&bases, "LONGNAME", drv) catch |err| switch (err) {
        error.NotRemoteFunction => error.NotSupported,
        else => err,
    };
}

/// Linux's numbers.
fn errorOf(al: u8) Error {
    return switch (al) {
        2 => error.NotFound,
        9 => error.BadHandle,
        13 => error.NoAccess,
        16 => error.InUse,
        17 => error.Exists,
        20 => error.NotDirectory,
        21 => error.IsDirectory,
        22 => error.BadName,
        23 => error.TooManyOpen,
        27 => error.TooBig,
        28 => error.DiskFull,
        30 => error.ReadOnlyDisk,
        36 => error.NameTooLong,
        39 => error.NotEmpty,
        76 => error.NotUnique,
        else => error.InvalidReply,
    };
}

/// What a request with a path says besides the path.
const Options = struct {
    user: u8 = 0,
    /// Of the new name.
    user2: u8 = 0,
    sharing: u8 = 0,
    flags: u8 = 0,
    args: [10]u8 = @splat(0),
};

/// One or two paths, one after the other with a 0 between them.
const Text = struct {
    first: []const u8,
    second: ?[]const u8 = null,

    fn length(self: *const Text) usize {
        return self.first.len + if (self.second) |s| 1 + s.len else 0;
    }

    fn copy(self: *const Text, from: usize, out: []u8) void {
        for (out, from..) |*c, i| {
            c.* = if (i < self.first.len) self.first[i] else if (i == self.first.len) 0 else self.second.?[i - self.first.len - 1];
        }
    }
};

/// Sends a request with paths. What doesn't fit in its record goes before it. The reply is
/// in `rec`.
fn pathRequest(drv: u8, fun: u8, text: Text, options: Options, rec: *Record) Error!u64 {
    const len = text.length();
    const before = len -| TAIL;
    // The server forgets the parts if it starts again in between.
    send: for (0..3) |_| {
        var at: usize = 0;
        while (at < before) {
            const n = @min(before - at, PART);
            rec.* = @splat(0);
            put(u16, rec, 0, @intCast(at));
            rec[2] = @intCast(n);
            text.copy(at, rec[4..][0..n]);
            if (try request(drv, PUT, rec) != .ok) continue :send;
            at += n;
        }
        rec.* = @splat(0);
        put(u16, rec, 0, @intCast(len));
        rec[2] = options.user;
        rec[3] = options.user2;
        rec[4] = options.sharing;
        rec[5] = options.flags;
        rec[6..16].* = options.args;
        text.copy(before, rec[16..][0 .. len - before]);
        const answer, const epoch = try requestEpoch(drv, fun, rec, @intFromBool(text.first[0] == '/'));
        if (answer == .ok) return epoch;
    }
    return error.InvalidReply;
}

fn simple(drv: u8, fun: u8, user: u8, path: []const u8) Error!void {
    var rec: Record = undefined;
    _ = try pathRequest(drv, fun, .{ .first = path }, .{ .user = user }, &rec);
}

/// The name or path in a reply, of which only the beginning is in it. Overwrites `rec`.
fn nameOf(drv: u8, rec: *Record, out: []u8) Error![]const u8 {
    const len = get(u16, rec, 26);
    if (len > out.len) return error.NameTooLong;
    var n: usize = @min(len, HEAD);
    @memcpy(out[0..n], rec[RECORD - HEAD ..][0..n]);
    while (n < len) {
        rec.* = @splat(0);
        put(u16, rec, 0, @intCast(n));
        if (try request(drv, NAME, rec) != .ok) return error.InvalidReply;
        const more = @min(len - n, RECORD);
        // The server has started again, and doesn't know the name any more.
        if (rec[0] == 0) return error.InvalidReply;
        @memcpy(out[n..][0..more], rec[0..more]);
        n += more;
    }
    return out[0..len];
}

/// Overwrites `rec`.
fn entryOf(drv: u8, rec: *Record, buf: paths.NameBuffer) Error!paths.PathEntry {
    var out: paths.PathEntry = .{
        .size = get(u64, rec, 0),
        .attr = rec[8],
        .write_date = get(u16, rec, 10),
        .write_time = get(u16, rec, 12),
    };
    const name = std.mem.trimEnd(u8, rec[14..22], " ");
    const ext = std.mem.trimEnd(u8, rec[22..25], " ");
    @memcpy(buf.short[0..name.len], name);
    out.short_len = name.len;
    if (ext.len > 0) {
        buf.short[name.len] = '.';
        @memcpy(buf.short[name.len + 1 ..][0..ext.len], ext);
        out.short_len += 1 + ext.len;
    }
    out.name_len = (try nameOf(drv, rec, buf.name)).len;
    return out;
}

// --- Paths ---

pub fn testDrive(drv: u8) (error{NotSupported} || netreq.Error)!void {
    _ = try lookup(drv);
}

pub const Asker = struct { user: u8, compat: u8 };

fn globalFlag(asker: Asker) u8 {
    return if (asker.compat & 0x04 != 0) NO_GLOBAL else 0;
}

pub fn openPath(drv: u8, asker: Asker, path: []const u8, sharing: u8, options: paths.OpenOptions) Error!u31 {
    const session = try netreq.currentSession();
    _ = for (&handles) |*h| {
        if (!h.used) break h;
    } else return error.TooManyOpen;
    var rec: Record = undefined;
    var flags = globalFlag(asker);
    if (options.create) flags |= MAKE;
    if (options.exclusive) flags |= EXCLUSIVE;
    if (options.truncate) flags |= TRUNCATE;
    _ = try pathRequest(drv, if (options.directory) DIROPEN else OPEN, .{ .first = path }, .{ .user = asker.user, .sharing = sharing, .flags = flags }, &rec);

    const entry = session.drives[drv];
    const new: Handle = .{
        .used = true,
        .is_dir = options.directory,
        .drv = drv,
        .pid = session.pid,
        .unit = entry.flag,
        .did = entry.target,
        .gen = blk: {
            next_gen +%= 1;
            break :blk next_gen;
        },
        .sharing = sharing,
        .file = rec[0..25].*,
    };
    // Another session can have taken the last one while this waited for the server.
    const h = for (&handles) |*h| {
        if (!h.used) break h;
    } else {
        closeOnServer(&new) catch {};
        return error.TooManyOpen;
    };
    h.* = new;
    return @intCast(numberOf(h));
}

pub fn stat(drv: u8, asker: Asker, path: []const u8, buf: paths.NameBuffer) Error!paths.PathEntry {
    var rec: Record = undefined;
    _ = try pathRequest(drv, STAT, .{ .first = path }, .{ .user = asker.user, .flags = globalFlag(asker) }, &rec);
    return entryOf(drv, &rec, buf);
}

pub fn deletePath(drv: u8, user: u8, path: []const u8) Error!void {
    return simple(drv, DELETE, user, path);
}

pub fn makeDirectory(drv: u8, user: u8, path: []const u8) Error!void {
    return simple(drv, MKDIR, user, path);
}

pub fn deleteDirectory(drv: u8, user: u8, path: []const u8) Error!void {
    return simple(drv, RMDIR, user, path);
}

pub fn renamePath(drv: u8, old_user: u8, old: []const u8, new_user: u8, new: []const u8) Error!void {
    var rec: Record = undefined;
    _ = try pathRequest(drv, RENAME, .{ .first = old, .second = new }, .{ .user = old_user, .user2 = new_user }, &rec);
}

/// The server has no date of creation, and leaves that one out.
pub fn changePath(drv: u8, user: u8, path: []const u8, change: paths.Change) Error!void {
    var rec: Record = undefined;
    var args: [10]u8 = @splat(0);
    if (change.attr) |attr| {
        args[0] |= 1;
        args[1] = attr;
    }
    if (change.written) |w| {
        args[0] |= 2;
        std.mem.writeInt(u16, args[2..4], w.date, .little);
        std.mem.writeInt(u16, args[4..6], w.time, .little);
    }
    if (change.accessed) |date| {
        args[0] |= 8;
        std.mem.writeInt(u16, args[6..8], date, .little);
    }
    _ = try pathRequest(drv, CHANGE, .{ .first = path }, .{ .user = user, .args = args }, &rec);
}

/// The server tells the short path, which `netdir` keeps, in case the server starts again.
pub fn changeDirectory(drv: u8, path: []const u8) Error!void {
    var rec: Record = undefined;
    const epoch = try pathRequest(drv, CHDIR, .{ .first = path }, .{}, &rec);
    const session = try netreq.currentSession();
    const len = @min(get(u16, &rec, 26), HEAD);
    netdir.note(session.pid, drv, session.drives[drv].target, rec[RECORD - HEAD ..][0..len], epoch);
}

pub fn currentDirectory(drv: u8, out: []u8) Error![]const u8 {
    var rec: Record = @splat(0);
    if (try request(drv, GETCWD, &rec) != .ok) return error.InvalidReply;
    return nameOf(drv, &rec, out);
}

// --- Handles ---

fn fcbOf(h: *const Handle) [36]u8 {
    var fcb: [36]u8 = @splat(0);
    fcb[0] = h.drv + 1;
    fcb[1..12].* = h.file[0..11].*;
    fcb[16..29].* = h.file[12..25].*;
    return fcb;
}

/// Sends a function for an open file. Its token can be another one in the reply.
fn fileRequest(number: u32, fun: u8, rec: *Record) Error!void {
    const h = try handleOf(number);
    rec[0..25].* = h.file;
    if (try request(h.drv, fun, rec) != .ok) return error.InvalidReply;
    (try handleOf(number)).file = rec[0..25].*;
}

/// Reads or writes the record at `pos`. Null: with `READ` and `WRITE` it can be done better.
fn recordRequest(number: u32, fun: u8, pos: u64, rec: *Record) Error!?void {
    const index = pos / RECORD;
    if (pos % RECORD != 0 or index >= MAX_RECORD) return null;
    var fcb = fcbOf(try handleOf(number));
    std.mem.writeInt(u24, fcb[33..36], @intCast(index), .little);
    var regs: netreq.Regs = .{ .cl = fun };
    if (fun == 33) try netreq.callCFunction(&regs, &fcb, null, rec) else try netreq.callCFunction(&regs, &fcb, rec, null);
    if (regs.al != 0) return null;
    (try handleOf(number)).file[12..25].* = fcb[16..29].*;
    // The last record is filled up. `RC` is the number of records from its extent on.
    if (fun == 33 and index % 128 + 1 >= fcb[15]) return null;
}

const WRITE_ACCESS = 0x04;
const READ_ACCESS = 0x0B;

/// Reads on from the position. 0: the end of the file.
pub fn readHandle(number: u32, out: []u8) Error!usize {
    const h = try ready(number, false);
    // The server opens a file to read if the vector says nothing.
    if (h.sharing & WRITE_ACCESS != 0 and h.sharing & READ_ACCESS == 0) return error.BadHandle;
    var pos = h.pos;
    var n: usize = 0;
    var rec: Record = undefined;
    while (n < out.len) {
        if (out.len - n >= RECORD) {
            if (try recordRequest(number, 33, pos, &rec)) |_| {
                @memcpy(out[n..][0..RECORD], &rec);
                n += RECORD;
                pos += RECORD;
                continue;
            }
        }
        if (pos > MAX_FILE) break;
        // Up to the next record, so that the one after it is a whole one again.
        const want = @min(out.len - n, HEAD, RECORD - pos % RECORD);
        rec[25] = @intCast(want);
        put(u48, &rec, 26, @intCast(pos));
        try fileRequest(number, READ, &rec);
        const got = @min(rec[25], want);
        @memcpy(out[n..][0..got], rec[32..][0..got]);
        n += got;
        pos += got;
        if (got < want) break;
    }
    (try handleOf(number)).pos = pos;
    return n;
}

pub fn writeHandle(number: u32, data: []const u8) Error!usize {
    const h = try ready(number, false);
    if (h.sharing & WRITE_ACCESS == 0) return error.BadHandle;
    var pos = h.pos;
    var n: usize = 0;
    var rec: Record = undefined;
    while (n < data.len) {
        if (data.len - n >= RECORD) {
            rec = data[n..][0..RECORD].*;
            if (try recordRequest(number, 34, pos, &rec)) |_| {
                n += RECORD;
                pos += RECORD;
                continue;
            }
        }
        const len = @min(data.len - n, HEAD, RECORD - pos % RECORD);
        const failed: ?Error = if (pos + len > MAX_FILE) error.TooBig else blk: {
            rec = @splat(0);
            rec[25] = @intCast(len);
            put(u48, &rec, 26, @intCast(pos));
            @memcpy(rec[32..][0..len], data[n..][0..len]);
            break :blk if (fileRequest(number, WRITE, &rec)) |_| null else |err| err;
        };
        if (failed) |err| {
            // What was written counts, and the next call finds the error.
            if (n == 0 or err == error.ServerAbort) return err;
            break;
        }
        n += len;
        pos += len;
    }
    (try handleOf(number)).pos = pos;
    return n;
}

pub fn setHandleLength(number: u32, length: u64) Error!void {
    const h = try ready(number, false);
    if (h.sharing & WRITE_ACCESS == 0) return error.BadHandle;
    if (length > MAX_FILE) return error.TooBig;
    var rec: Record = @splat(0);
    put(u48, &rec, 26, @intCast(length));
    return fileRequest(number, SETLEN, &rec);
}

/// Moves the position, also past the end. With a directory only back to the start.
pub fn seekHandle(number: u32, offset: i64, from: paths.SeekFrom) Error!?u63 {
    const h = try ready(number, null);
    const base: u64 = if (h.is_dir) 0 else switch (from) {
        .start => 0,
        .position => h.pos,
        .end => blk: {
            var rec: Record = @splat(0);
            try statRequest(number, &rec);
            break :blk get(u64, &rec, 0);
        },
    };
    const pos = std.math.add(i64, std.math.cast(i64, base) orelse return null, offset) catch return null;
    if (pos < 0 or (h.is_dir and (from != .start or pos != 0))) return null;
    (try handleOf(number)).pos = @intCast(pos);
    return @intCast(pos);
}

/// The reply is an entry, without a token.
fn statRequest(number: u32, rec: *Record) Error!void {
    const h = try handleOf(number);
    rec[0..25].* = h.file;
    if (try request(h.drv, STATH, rec) != .ok) return error.InvalidReply;
}

pub fn statHandle(number: u32, buf: paths.NameBuffer) Error!paths.PathEntry {
    const h = try ready(number, null);
    if (h.is_dir) return .{};
    var rec: Record = @splat(0);
    try statRequest(number, &rec);
    return entryOf(h.drv, &rec, buf);
}

/// The next entry of a directory. Null: there are no more.
pub fn readDirectory(number: u32, buf: paths.NameBuffer) Error!?paths.PathEntry {
    return nextEntry(number, buf) catch |err| {
        // The server started again in the middle of a name.
        return if (err == error.InvalidReply) nextEntry(number, buf) else err;
    };
}

fn nextEntry(number: u32, buf: paths.NameBuffer) Error!?paths.PathEntry {
    const h = try ready(number, true);
    const index = std.math.cast(u32, h.pos) orelse return null;
    var rec: Record = @splat(0);
    rec[0..25].* = h.file;
    put(u32, &rec, 28, index);
    if (try request(h.drv, NEXT, &rec) != .ok) return null;
    const next = get(u32, &rec, 28);
    const entry = try entryOf(h.drv, &rec, buf);
    (try handleOf(number)).pos = next;
    return entry;
}

/// The server has written everything before it answers.
pub fn flushHandle(number: u32) Error!void {
    _ = try handleOf(number);
}

pub fn closeHandle(number: u32) Error!void {
    const h = ready(number, null) catch |err| switch (err) {
        // The drive is another one now: there the file isn't open.
        error.InvalidDrive => {
            (try handleOf(number)).used = false;
            return;
        },
        else => return err,
    };
    const closing = h.*;
    h.used = false;
    return closeOnServer(&closing);
}

fn closeOnServer(h: *const Handle) Error!void {
    if (h.is_dir) {
        var rec: Record = @splat(0);
        rec[0..25].* = h.file;
        _ = try request(h.drv, DIRCLOSE, &rec);
        return;
    }
    // A server that has started again may not know the file any more, and has written it.
    var fcb = fcbOf(h);
    var regs: netreq.Regs = .{ .cl = 16 };
    try netreq.callCFunction(&regs, &fcb, null, null);
}

// --- Host unit tests ---

test "two paths in the parts of a request" {
    const text: Text = .{ .first = "/Old one", .second = "New one" };
    try std.testing.expectEqual(@as(usize, 16), text.length());
    var out: [7]u8 = undefined;
    text.copy(5, &out);
    try std.testing.expectEqualStrings("one\x00New", &out);
    const one: Text = .{ .first = "/Old one" };
    try std.testing.expectEqual(@as(usize, 8), one.length());
}

test "handles belong to a process, and a number isn't used again" {
    defer handles = @splat(.{});
    handles[3] = .{ .used = true, .pid = 7, .gen = 0xFFFF };
    const number = numberOf(&handles[3]);
    try std.testing.expect(isRemote(number));
    try std.testing.expect(std.math.cast(u31, number) != null);
    try std.testing.expectError(error.BadHandle, handleOf(number - 0x100));
    forgetHandles(8);
    try std.testing.expect(handles[3].used);
    forgetHandles(7);
    try std.testing.expect(!handles[3].used);
}
