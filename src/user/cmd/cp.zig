const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const unix = @import("unix.zig");
const Folder = tdos.Folder;

const USAGE = "Usage: cp [-r] [-i] name ... name-or-directory";

var buffer: [32 * 1024]u8 = undefined;

const Job = struct {
    memory: *unix.Memory,
    line: unix.Line,
};

fn complain(folder: *const Folder, name: []const u8, text: []const u8) bool {
    return unix.complain("cp", folder, name, text);
}

fn copyItem(job: Job, from: *const Folder, item: *const Folder.Item, to: *const Folder, depth: usize) bool {
    const before = job.memory.end_index;
    defer job.memory.end_index = before;
    if (item.attr.fifo) return complain(from, item.name, "FIFO file, not copied");
    if (item.directory and !job.line.has('r')) return complain(from, item.name, "is a directory, not copied");
    if (item.directory and !to.hasDirectories()) return complain(from, item.name, "not copied, the other drive has no directories");
    const buf = job.memory.allocator().create([Folder.MAX_NAME]u8) catch return complain(from, item.name, "Insufficient memory");
    const wanted = to.targetName(item, buf) catch |err| return switch (err) {
        error.ShortNamesOnly => complain(from, item.name, "not copied, the other drive has only names of 8 and 3 characters"),
        error.InvalidFilename => complain(to, to.leaf, "Invalid filename"),
    };
    const there = to.find(job.memory.allocator(), wanted) catch |err| return complain(to, wanted, Folder.message(err));
    const name = if (there) |old| old.name else wanted;
    if (item.directory) {
        if (isIn(to, name, from, item.name)) return complain(from, item.name, "can't be copied into itself");
        return copyTree(job, from, item.name, to, if (there) |*old| old else null, name, depth);
    }
    if (from.same(to) and std.mem.eql(u8, item.name, name)) return complain(from, item.name, "is the same file");
    return copyFile(job, from, item, to, if (there) |*old| old else null, name);
}

/// Whether `name` in `folder` is the directory `of/of_name`, or below it.
fn isIn(folder: *const Folder, name: []const u8, of: *const Folder, of_name: []const u8) bool {
    if (folder.drive != of.drive or folder.user != of.user) return false;
    var a: Parts = .{ .dir = folder.dir, .name = name };
    var b: Parts = .{ .dir = of.dir, .name = of_name };
    while (b.next()) |wanted| {
        if (!std.ascii.eqlIgnoreCase(a.next() orelse return false, wanted)) return false;
    }
    return true;
}

/// The names in a path.
const Parts = struct {
    dir: []const u8,
    name: ?[]const u8,

    fn next(self: *Parts) ?[]const u8 {
        self.dir = std.mem.trimStart(u8, self.dir, "/");
        if (self.dir.len == 0) {
            defer self.name = null;
            return self.name;
        }
        const end = std.mem.indexOfScalar(u8, self.dir, '/') orelse self.dir.len;
        defer self.dir = self.dir[end..];
        return self.dir[0..end];
    }
};

fn copyTree(job: Job, from: *const Folder, from_name: []const u8, to: *const Folder, there: ?*const Folder.Item, name: []const u8, depth: usize) bool {
    if (depth == unix.MAX_DEPTH) return complain(from, from_name, "too many directories in each other");
    if (there) |old| if (!old.directory) return complain(to, name, "is a file and not a directory");
    defer Folder.goHome();
    const gpa = job.memory.allocator();
    const subs = gpa.create([2]Folder) catch return complain(from, from_name, "Insufficient memory");
    from.openSub(gpa, from_name, &subs[0]) catch |err| return complain(from, from_name, if (err == error.OutOfMemory) "Insufficient memory" else Folder.message(@errorCast(err)));
    // The list comes first: what is made now isn't copied too.
    const items = unix.list(gpa, &subs[0], true) catch |err| return complain(from, from_name, Folder.message(err));
    if (there == null) to.makeDirectory(name) catch return complain(to, name, "Unable to create the directory");
    to.openSub(gpa, name, &subs[1]) catch |err| return complain(to, name, if (err == error.OutOfMemory) "Insufficient memory" else Folder.message(@errorCast(err)));
    return copyAll(job, &subs[0], items, &subs[1], depth + 1);
}

fn copyAll(job: Job, from: *const Folder, items: []const Folder.Item, to: *const Folder, depth: usize) bool {
    var right = true;
    for (items) |*item| right = copyItem(job, from, item, to, depth) and right;
    return right;
}

fn copyFile(job: Job, from: *const Folder, item: *const Folder.Item, to: *const Folder, there: ?*const Folder.Item, name: []const u8) bool {
    if (there) |old| {
        if (old.directory) return complain(to, name, "is a directory and not a file");
        if (old.attr.read_only) return complain(to, name, "read-only, not replaced");
        if (job.line.has('i') and !unix.ask(to, name, "already exists, replace")) return true;
        if (from.maybeSameFile(item, to, old, &buffer)) return true;
    }
    // First the source: if it can't be opened, the old file stays.
    var file = from.openFile(item.name) catch return complain(from, item.name, "Unable to open the file");
    defer file.close() catch {};
    if (there != null) to.delete(name) catch return complain(to, name, "not replaced, it may be in use");
    to.copyFrom(&file, name, &buffer) catch |err| {
        // A part of a file could be taken for all of it.
        if (err != error.NotCreated) to.delete(name) catch {};
        return switch (err) {
            error.NotCreated => complain(to, name, "Unable to create the file"),
            error.ReadError => complain(from, item.name, "Unable to read the file"),
            error.WriteError, error.NotClosed => complain(to, name, "Unable to write the file, the disk may be full"),
        };
    };
    return true;
}

fn copyNamed(job: Job, typed: []const u8, to: *const Folder, target: []const u8) bool {
    const before = job.memory.end_index;
    defer job.memory.end_index = before;
    defer Folder.goHome();
    var from: Folder = undefined;
    unix.open(&from, typed, .files) catch |err| return unix.complainOf("cp", typed, Folder.message(err));
    const whole = from.leaf.len == 0;
    if (whole and !job.line.has('r')) return unix.complainOf("cp", typed, "is a directory, not copied");
    const items = unix.list(job.memory.allocator(), &from, whole) catch |err| return unix.complainOf("cp", typed, Folder.message(err));
    if (items.len == 0 and !whole) return unix.complainOf("cp", typed, "File not found");
    if (to.leaf.len != 0 and (whole or items.len > 1)) return unix.complainOf("cp", target, "Directory not found");
    // `cp -r . Backup`: what is in the directory, without `Backup`.
    var right = true;
    for (items) |*item| {
        if (whole and item.directory and isIn(to, "", &from, item.name)) continue;
        right = copyItem(job, &from, item, to, 0) and right;
    }
    return right;
}

fn run(memory: *unix.Memory, tail: []const u8) usize {
    const line = unix.parse(memory.allocator(), "cp", USAGE, "ri", tail) orelse return 1;
    if (line.names.len < 2) {
        tdos.io.writeLine(USAGE);
        return 1;
    }
    defer Folder.goHome();
    const sources = line.names[0 .. line.names.len - 1];
    const target = line.names[sources.len];
    var to: Folder = undefined;
    unix.open(&to, target, .target) catch |err| {
        _ = unix.complainOf("cp", target, Folder.message(err));
        return 1;
    };
    const text: ?[]const u8 = if (tdos.wildcard.isPattern(to.leaf))
        "Invalid filename"
    else if (to.leaf.len != 0 and (sources.len > 1 or target[target.len - 1] == '/' and !line.has('r')))
        "Directory not found"
    else if (tdos.sys.drvRoVec() >> @intCast(to.drive) & 1 != 0)
        "the drive is read-only"
    else
        null;
    if (text) |is_wrong| {
        _ = unix.complainOf("cp", target, is_wrong);
        return 1;
    }
    var right = true;
    for (sources) |name| right = copyNamed(.{ .memory = memory, .line = line }, name, &to, target) and right;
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

fn cp(tail: []const u8) usize {
    var memory: unix.Memory = .init(&space);
    return run(&memory, tail);
}

test "cp: files" {
    var fake: tdos.Fake = .{ .user = 2 };
    defer fake.deinit();
    fake.kinds[1] = .tdfsd;
    fake.start();
    _ = try fake.add(0, 2, "/", "ONE.TXT", "one");
    _ = try fake.add(0, 2, "/", "TWO.TXT", "two");
    _ = try fake.add(0, 2, "/", "THREE.DAT", "three");
    (try fake.add(1, 0, "/", "LOCK.TXT", "old")).high[8] = 0x80;

    try t.expectEqual(0, cp("*.txt three.dat 0B:SUB/"));
    try t.expectEqual(0, cp("one.txt 0b:new.txt"));
    try t.expectEqual(0, cp("one.txt 7A:"));
    try fake.expectOut("");
    try t.expectEqualStrings("three", fake.get(1, 0, "/SUB", "THREE.DAT").?.data.items);
    try t.expectEqualStrings("one", fake.get(1, 0, "/", "NEW.TXT").?.data.items);
    try t.expectEqualStrings("one", fake.get(0, 7, "/", "ONE.TXT").?.data.items);

    fake.answer = 'N';
    try t.expectEqual(0, cp("-i two.txt 0B:NEW.TXT"));
    try fake.expectOut("B:/NEW.TXT already exists, replace (y/n)? N\r\n");
    try t.expectEqualStrings("one", fake.get(1, 0, "/", "NEW.TXT").?.data.items);
    try t.expectEqual(0, cp("two.txt 0B:NEW.TXT"));
    try t.expectEqualStrings("two", fake.get(1, 0, "/", "NEW.TXT").?.data.items);

    for ([_][2][]const u8{
        .{ "ONE.TXT ONE.TXT", "cp: 2A:ONE.TXT: is the same file" }, .{ "ONE.TXT TWO.TXT NEW.DIR", "cp: NEW.DIR: Directory not found" },
        .{ "*.TXT NEW.TXT", "cp: NEW.TXT: Directory not found" },   .{ "ONE.TXT 0B:LOCK.TXT", "cp: B:/LOCK.TXT: read-only, not replaced" },
        .{ "0B:/SUB 0B:X", "cp: 0B:/SUB: File not found" },         .{ "0B:/ ONE.TXT", "cp: 0B:/: is a directory, not copied" },
        .{ "ONE.TXT *.BAK", "cp: *.BAK: Invalid filename" },        .{ "NONE.TXT X", "cp: NONE.TXT: File not found" },
        .{ "ONE.TXT", "Usage: cp" },                                .{ "ONE.TXT 0B:DEEP", "cp: 0B:DEEP: The path of the directory is too long" },
    }) |case| {
        try t.expectEqual(1, cp(case[0]));
        try t.expectStringStartsWith(fake.out.items, case[1]);
        fake.out.clearRetainingCapacity();
    }
    (fake.get(0, 2, "/", "TWO.TXT").?).fail_open = true;
    try t.expectEqual(1, cp("two.txt 7A:ONE.TXT"));
    try t.expectEqualStrings("one", fake.get(0, 7, "/", "ONE.TXT").?.data.items);
    (fake.get(0, 2, "/", "THREE.DAT").?).bad_record = 0;
    try t.expectEqual(1, cp("three.dat 7A:"));
    try t.expect(fake.get(0, 7, "/", "THREE.DAT") == null);
    try t.expectEqual(2, fake.user);
    try t.expectEqualStrings("/", fake.dirs[1]);
    try t.expect(fake.allClosed());
}

test "cp -r" {
    var fake: tdos.Fake = .{ .login = 0b111 };
    defer fake.deinit();
    fake.kinds[1] = .tdfsd;
    fake.kinds[2] = .tdfsd;
    fake.start();
    (try fake.add(1, 0, "/", "SUB", "")).dos = 0x10;
    _ = try fake.add(1, 0, "/SUB", "ONE.TXT", "one");
    (try fake.add(1, 0, "/SUB", "HIDDEN.TXT", "two")).dos = 2;
    try t.expectEqual(1, cp("B:SUB C:"));
    try fake.expectOut("cp: B:/SUB: is a directory, not copied\r\n");
    try t.expectEqual(0, cp("-r B:SUB C:"));
    try t.expectEqualStrings("one", fake.get(2, 0, "/SUB", "ONE.TXT").?.data.items);
    try t.expectEqualStrings("two", fake.get(2, 0, "/SUB", "HIDDEN.TXT").?.data.items);
    try t.expect(fake.get(2, 0, "/", "SUB").?.dos == 0x10);
    try t.expectEqual(1, cp("-r B:SUB B:/SUB/NEW"));
    try fake.expectOut("cp: B:/SUB: can't be copied into itself\r\n");
    try t.expectEqual(1, cp("-r B:SUB A:"));
    try fake.expectOut("cp: B:/SUB: not copied, the other drive has no directories\r\n");
    try t.expectEqualStrings("/", fake.dirs[2]);
}

test "cp: one file with two paths stays" {
    var fake: tdos.Fake = .{ .alias = 1 };
    defer fake.deinit();
    fake.start();
    _ = try fake.add(0, 0, "/", "ONE.TXT", "the only copy");
    try t.expectEqual(0, cp("A:ONE.TXT B:"));
    try t.expectEqualStrings("the only copy", fake.get(0, 0, "/", "ONE.TXT").?.data.items);
}

test "isIn" {
    var a: Folder = undefined;
    var b: Folder = undefined;
    for ([_]*Folder{ &a, &b }) |f| f.* = .{ .drive = 1, .user = 0, .kind = .long, .fat = true };
    a.dir = "/Letters/old";
    b.dir = "/";
    try t.expect(isIn(&a, "x", &b, "letters") and isIn(&a, "", &b, "Letters") and !isIn(&a, "x", &b, "Letter"));
    b.dir = "/Letters/old/x";
    try t.expect(!isIn(&a, "x", &b, "y"));
    b.dir = "/Letters/old";
    try t.expect(isIn(&a, "x", &b, "x") and !isIn(&a, "xy", &b, "x"));
}
