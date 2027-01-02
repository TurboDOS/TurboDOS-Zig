const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const unix = @import("unix.zig");
const Folder = tdos.Folder;

const USAGE = "Usage: rm [-r] [-i] [-f] name ...";

const Job = struct {
    memory: *unix.Memory,
    line: unix.Line,
};

const Result = enum {
    gone,
    /// The user wants to keep it, or something in it.
    kept,
    failed,

    fn with(a: Result, b: Result) Result {
        return if (@backingInt(a) > @backingInt(b)) a else b;
    }
};

fn complain(folder: *const Folder, name: []const u8, text: []const u8) Result {
    _ = unix.complain("rm", folder, name, text);
    return .failed;
}

fn removeItem(job: Job, folder: *const Folder, item: *Folder.Item, depth: usize) Result {
    if (item.directory) return removeTree(job, folder, item, depth);
    if (item.attr.read_only and !job.line.has('f')) return complain(folder, item.name, "read-only, not deleted");
    if (job.line.has('i') and !unix.ask(folder, item.name, "delete")) return .kept;
    const attr = item.attr;
    if (attr.read_only) {
        var now = attr;
        now.read_only = false;
        folder.setAttributes(item, now) catch return complain(folder, item.name, "read-only, not deleted");
    }
    folder.delete(item.name) catch {
        if (attr.read_only) folder.setAttributes(item, attr) catch {};
        return complain(folder, item.name, "not deleted, it may be in use");
    };
    return .gone;
}

fn removeTree(job: Job, folder: *const Folder, item: *const Folder.Item, depth: usize) Result {
    if (!job.line.has('r')) return complain(folder, item.name, "is a directory, not deleted");
    if (depth == unix.MAX_DEPTH) return complain(folder, item.name, "too many directories in each other");
    if (job.line.has('i') and !unix.ask(folder, item.name, "is a directory, delete what is in it")) return .kept;

    const before = job.memory.end_index;
    defer job.memory.end_index = before;
    var result: Result = .gone;
    {
        defer Folder.goHome();
        const gpa = job.memory.allocator();
        const sub = gpa.create(Folder) catch return complain(folder, item.name, "Insufficient memory");
        folder.openSub(gpa, item.name, sub) catch |err| return complain(folder, item.name, if (err == error.OutOfMemory) "Insufficient memory" else Folder.message(@errorCast(err)));
        const items = unix.list(gpa, sub, true) catch |err| return complain(folder, item.name, Folder.message(err));
        for (items) |*in_it| result = result.with(removeItem(job, sub, in_it, depth + 1));
    }
    if (result != .gone) return result;
    folder.removeDirectory(item.name) catch return complain(folder, item.name, "directory not deleted, it may be in use");
    return .gone;
}

fn removeNamed(job: Job, typed: []const u8) bool {
    const before = job.memory.end_index;
    defer job.memory.end_index = before;
    defer Folder.goHome();
    const last = std.mem.trimEnd(u8, typed, "/");
    const name = last[if (std.mem.lastIndexOfAny(u8, last, "/:")) |at| at + 1 else 0..];
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return unix.complainOf("rm", typed, "not deleted, name what is in it");
    }
    var folder: Folder = undefined;
    unix.open(&folder, typed, .files) catch |err| return unix.complainOf("rm", typed, Folder.message(err));
    const items = unix.list(job.memory.allocator(), &folder, false) catch |err| return unix.complainOf("rm", typed, Folder.message(err));
    if (items.len == 0) return job.line.has('f') or unix.complainOf("rm", typed, "File not found");
    var result: Result = .gone;
    for (items) |*item| result = result.with(removeItem(job, &folder, item, 0));
    return result != .failed;
}

fn run(memory: *unix.Memory, tail: []const u8) usize {
    const line = unix.parse(memory.allocator(), "rm", USAGE, "rif", tail) orelse return 1;
    if (line.names.len == 0) {
        tdos.io.writeLine(USAGE);
        return 1;
    }
    var right = true;
    for (line.names) |name| right = removeNamed(.{ .memory = memory, .line = line }, name) and right;
    return @intFromBool(!right);
}

const Entry = struct {
    export fn main() callconv(.c) usize {
        var tail: tdos.args.TailBuffer = undefined;
        var memory: unix.Memory = .init(tdos.tdos.tpaHeapSlice());
        return run(&memory, tdos.args.readTail(&tail));
    }
};

comptime {
    if (!builtin.is_test) _ = Entry;
}

// --- Host unit tests ---

const t = std.testing;
var space: [256 * 1024]u8 align(16) = undefined;

fn rm(tail: []const u8) usize {
    var memory: unix.Memory = .init(&space);
    return run(&memory, tail);
}

test {
    _ = unix;
}

test "rm: files, patterns, options and errors" {
    var fake: tdos.Fake = .{ .user = 3 };
    defer fake.deinit();
    fake.kinds[1] = .tdfsd;
    fake.start();
    _ = try fake.add(0, 3, "/", "ONE.TMP", "");
    _ = try fake.add(0, 7, "/", "ONE.TMP", "");
    _ = try fake.add(0, 3, "/", "TWO.TMP", "");
    (try fake.add(0, 3, "/", "LOCK.TMP", "")).high[8] = 0x80;
    _ = try fake.add(0, 3, "/", "KEEP.TXT", "");
    (try fake.add(1, 0, "/", "HIDDEN.TMP", "")).dos = 2;

    fake.answer = 'N';
    try t.expectEqual(0, rm("-i one.tmp"));
    try fake.expectOut("3A:ONE.TMP delete (y/n)? N\r\n");
    try t.expectEqual(6, fake.files.items.len);
    fake.redirected = true;
    try t.expectEqual(0, rm("-i one.tmp"));
    fake.redirected = false;
    try fake.expectOut("");
    try t.expectEqualStrings("3A:ONE.TMP delete (y/n)? N\r\n", fake.screen.items);

    try t.expectEqual(1, rm("*.tmp 7A:ONE.TMP none.x"));
    try fake.expectOut("rm: 3A:LOCK.TMP: read-only, not deleted\r\nrm: none.x: File not found\r\n");
    try t.expectEqual(3, fake.files.items.len);
    try t.expectEqual(0, rm("-f lock.tmp none.x"));
    try t.expect(fake.get(0, 3, "/", "LOCK.TMP") == null);
    // A pattern leaves hidden files out.
    try t.expectEqual(1, rm("0B:*"));
    try t.expectEqual(0, rm("0B:HIDDEN.TMP"));
    fake.out.clearRetainingCapacity();
    try t.expectEqual(3, fake.user);

    for ([_][2][]const u8{
        .{ "-r B:", "rm: B:: not deleted" },                 .{ "-rf 0B:/", "rm: 0B:/: not deleted" },      .{ "-r ..", "rm: ..: not deleted" },
        .{ "-r 0B:/SUB/./", "rm: 0B:/SUB/./: not deleted" }, .{ "", "Usage: rm" },                          .{ "-q KEEP.TXT", "rm: Usage: rm" },
        .{ "KEEP.TXT ;N", "rm: options start" },             .{ "KEEP.TXT > X", "rm: this system has no" }, .{ "Q:X", "rm: Q:X: Invalid drive" },
    }) |case| {
        try t.expectEqual(1, rm(case[0]));
        try t.expectStringStartsWith(fake.out.items, case[1]);
        fake.out.clearRetainingCapacity();
    }
    try t.expectEqual(1, fake.files.items.len);
}

test "rm -r" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.kinds[1] = .tdfsd;
    fake.start();
    (try fake.add(1, 0, "/", "SUB", "")).dos = 0x10;
    (try fake.add(1, 0, "/", "7", "")).dos = 0x10;
    _ = try fake.add(1, 0, "/", "TOP.TXT", "");
    _ = try fake.add(1, 0, "/SUB", "ONE.TXT", "");
    (try fake.add(1, 0, "/SUB", "TWO.TXT", "")).high[8] = 0x80;
    try t.expectEqual(1, rm("B:SUB"));
    try fake.expectOut("rm: B:/SUB: is a directory, not deleted\r\n");
    try t.expectEqual(1, rm("-r B:SUB/"));
    try fake.expectOut("rm: B:/SUB/TWO.TXT: read-only, not deleted\r\n");
    try t.expect(fake.get(1, 0, "/", "SUB") != null and fake.get(1, 0, "/SUB", "ONE.TXT") == null);
    // The user areas of tdfsd aren't directories for us.
    try t.expectEqual(0, rm("-r -f B:*"));
    try fake.expectOut("");
    try t.expectEqual(1, fake.files.items.len);
    try t.expectEqualStrings("/", fake.dirs[1]);
}
