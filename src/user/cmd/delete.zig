const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const Folder = tdos.Folder;
const io = tdos.io;

fn askOkToDelete(name: []const u8) bool {
    Folder.goHome();
    return io.askYesNo("{s} Ok to delete (y/n)? ", .{name});
}

fn runDeleteCore(gpa: std.mem.Allocator, spec: []const u8, opt_n: bool, opt_y: bool) usize {
    var folder: Folder = undefined;
    folder.open(spec, .files) catch |err| {
        io.screenLine(Folder.message(err));
        return 1;
    };
    if (folder.leaf.len == 0) {
        io.screenLine("Invalid filename");
        return 1;
    }
    const items = folder.list(gpa, .files) catch |err| {
        io.screenLine(Folder.message(err));
        return 1;
    };
    if (items.len == 0) {
        io.screenLine("File not found");
        return 1;
    }
    Folder.goHome();
    const mode = tdos.prompt.confirmWildcardMode(folder.isPattern(), opt_n, opt_y);
    var failed = false;
    for (items) |*item| {
        if (item.attr.read_only) {
            io.screenFmt("{s} read-only, not deleted\r\n", .{item.name});
            failed = true;
            continue;
        }
        if (mode == .ask_each and !askOkToDelete(item.name)) continue;
        if (folder.delete(item.name)) |_| {
            io.writeLine(item.name);
        } else |_| {
            io.screenFmt("{s} not deleted\r\n", .{item.name});
            failed = true;
        }
    }
    return @intFromBool(failed and !folder.isPattern());
}

fn runDelete(spec: []const u8, opt_n: bool, opt_y: bool) usize {
    defer Folder.goHome();
    var fba = std.heap.FixedBufferAllocator.init(tdos.tdos.tpaHeapSlice());
    return runDeleteCore(fba.allocator(), spec, opt_n, opt_y);
}

fn runMain() usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed_args = tdos.prompt.parseConfirmArgs(tail, 1) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.screenLine("Usage: DELETE {[u][d:][path/]filespec} {;N|;Y}"),
            error.InvalidOption => tdos.io.screenLine("Invalid option"),
            error.ConflictingOptions => tdos.io.screenLine("Conflicting options"),
        }
        return 1;
    };

    if (parsed_args.count == 1) {
        return runDelete(parsed_args.positional[0], parsed_args.flags.opt_n, parsed_args.flags.opt_y);
    }

    if (parsed_args.flags.opt_n or parsed_args.flags.opt_y) {
        tdos.io.screenLine("Usage: DELETE {[u][d:][path/]filespec} {;N|;Y}");
        return 1;
    }

    var line_buf: [130]u8 = undefined;
    while (tdos.prompt.readInteractiveSpec(&line_buf)) |line| {
        const line_args = tdos.prompt.parseConfirmArgs(line, 1) catch |err| {
            switch (err) {
                error.TooManyArgs => tdos.io.screenLine("Usage: [u][d:][path/]filespec {;N|;Y}"),
                error.InvalidOption => tdos.io.screenLine("Invalid option"),
                error.ConflictingOptions => tdos.io.screenLine("Conflicting options"),
            }
            continue;
        };
        if (line_args.count != 1) continue;
        _ = runDelete(line_args.positional[0], line_args.flags.opt_n, line_args.flags.opt_y);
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

// --- Host unit tests ---

const t = std.testing;

fn deleteIn(spec: []const u8, opt_n: bool, opt_y: bool) usize {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    defer Folder.goHome();
    return runDeleteCore(arena.allocator(), spec, opt_n, opt_y);
}

test "DELETE: user areas, directories, patterns and errors" {
    var fake: tdos.Fake = .{ .user = 3 };
    defer fake.deinit();
    fake.kinds[1] = .tdfsd;
    fake.start();
    _ = try fake.add(1, 0, "/", "BX.DO$", "");
    _ = try fake.add(1, 3, "/", "BX.DO$", "");
    _ = try fake.add(0, 7, "/", "FOO.TXT", "");
    _ = try fake.add(1, 0, "/SUB", "ONE.TMP", "");
    (try fake.add(1, 0, "/SUB", "TWO.TMP", "")).high[8] = 0x80;
    _ = try fake.add(1, 0, "/SUB", "THREE.TMP", "");
    _ = try fake.add(1, 0, "/SUB", "FOUR.TXT", "");

    try t.expectEqual(0, deleteIn("0B:BX.DO$", false, false));
    try t.expectEqual(0, deleteIn("A7:foo.txt", false, false));
    try fake.expectOut("BX.DO$\r\nFOO.TXT\r\n");
    try t.expect(fake.get(1, 0, "/", "BX.DO$") == null and fake.get(1, 3, "/", "BX.DO$") != null);
    fake.answer = 'N';
    try t.expectEqual(0, deleteIn("0B:/SUB/*.TMP", false, true));
    try t.expectEqual(6 - 1, fake.files.items.len);
    fake.out.clearRetainingCapacity();
    // N to the first question: all of them, without asking.
    try t.expectEqual(0, deleteIn("0B:/SUB/*.TMP", false, false));
    try fake.expectOut("Ambiguous filename: confirm individual files (y/n)? N\r\nONE.TMP\r\nTWO.TMP read-only, not deleted\r\nTHREE.TMP\r\n");
    try t.expectEqual(3, fake.user);
    try t.expectEqualStrings("/", fake.dirs[1]);

    for ([_][2][]const u8{
        .{ "32A:FOO.TXT", "Invalid user number" },    .{ "Q:FOO.TXT", "Invalid drive" },                  .{ "A:\\FOO.TXT", "Invalid filename" },
        .{ "0B:", "Invalid filename" },               .{ "0B:SUB/", "Invalid filename" },                 .{ "0B:NONE/X", "Directory not found" },
        .{ "B:SUB/X", "No directories on this drive" }, .{ "0B:long name.text", "Invalid filename" }, .{ "0B:SUB/TWO.TMP", "TWO.TMP read-only, not deleted" },
        .{ "C:X", "Invalid drive" },                  .{ "0B:SUB/NONE", "File not found" },
    }) |case| {
        try t.expectEqual(1, deleteIn(case[0], false, false));
        try t.expectStringStartsWith(fake.out.items, case[1]);
        fake.out.clearRetainingCapacity();
    }
}

test "DELETE takes more than 2048 files that stay" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.start();
    for (0..2100) |i| {
        var buf: [12]u8 = undefined;
        const f = try fake.add(0, 0, "/", try std.fmt.bufPrint(&buf, "F{d}.TMP", .{i}), "");
        if (i != 2099) f.high[8] = 0x80;
    }
    try t.expectEqual(0, deleteIn("*.TMP", true, false));
    try t.expectEqual(2099, fake.files.items.len);
}
