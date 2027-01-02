const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const Folder = tdos.Folder;
const io = tdos.io;

/// `AGR`, or `R/W` if it has none.
fn formatSetAttrs(attr: Folder.Attributes, buf: *[6]u8) []const u8 {
    var n: usize = 0;
    for ([_]struct { bool, u8 }{
        .{ attr.archived, 'A' }, .{ attr.directory, 'D' }, .{ attr.fifo, 'F' }, .{ attr.global, 'G' }, .{ attr.read_only, 'R' },
    }) |letter| if (letter[0]) {
        buf[n] = letter[1];
        n += 1;
    };
    return if (n == 0) "R/W" else buf[0..n];
}

fn setDrive(drive: u8, flags: tdos.prompt.OptionFlags) usize {
    if (tdos.sys.drvLoginVec() >> @intCast(drive) & 1 == 0) {
        io.screenLine("Invalid drive");
        return 1;
    }
    const read_only = flags.set_r orelse {
        io.screenLine("Invalid option");
        return 1;
    };
    if (flags.hasNonDriveAttrOps()) {
        io.screenLine("Invalid option");
        return 1;
    }
    if (read_only) {
        const before = tdos.sys.drvGet();
        if (drive != before and tdos.sys.drvSet(drive) != 0) {
            io.screenLine("Invalid drive");
            return 1;
        }
        const answer = tdos.sys.drvWriteProtect();
        if (drive != before) _ = tdos.sys.drvSet(before);
        if (answer != 0) {
            io.screenLine("Unable to set drive read-only");
            return 1;
        }
    } else if (tdos.sys.drvReset(@as(u16, 1) << @intCast(drive)) != 0) {
        io.screenLine("Unable to set drive read/write");
        return 1;
    }
    io.writeFmt("Drive {c} set to {s}\r\n", .{ 'A' + drive, if (read_only) "read-only" else "read/write" });
    return 0;
}

fn runSetCore(gpa: std.mem.Allocator, spec: []const u8, flags: tdos.prompt.OptionFlags) usize {
    if (!flags.hasAttrOps()) {
        io.screenLine("Usage: SET [d:][path/]filespec {;+A ;-A ;+F ;-F ;+G ;-G ;+R ;-R ;+D ;-D ;N ;Y}");
        return 1;
    }
    // Only a drive: `SET B:`.
    if (tdos.path.splitUserDriveDirAndLeaf(spec)) |s| {
        if (s.drive != null and s.user == null and s.dir_path.len == 0 and s.leaf.len == 0) return setDrive(s.drive.?, flags);
    } else |_| {}

    var folder: Folder = undefined;
    folder.open(spec, .files) catch |err| {
        io.screenLine(Folder.message(err));
        return 1;
    };
    if (folder.leaf.len == 0) {
        io.screenLine("Invalid filename");
        return 1;
    }
    if (tdos.sys.drvRoVec() >> @intCast(folder.drive) & 1 != 0) {
        io.screenLine("Destination drive read only");
        return 1;
    }
    // On a FAT drive nothing makes a directory of a file, or the other way round.
    const items = folder.list(gpa, if (folder.fat and flags.set_d != null) .all else .files) catch |err| {
        io.screenLine(Folder.message(err));
        return 1;
    };
    if (items.len == 0) {
        io.screenLine("File not found");
        return 1;
    }
    Folder.goHome();
    const mode = tdos.prompt.confirmWildcardMode(folder.isPattern(), flags.opt_n, flags.opt_y);
    var failed = false;
    for (items) |*item| {
        if (folder.isPattern() and mode == .ask_each) {
            Folder.goHome();
            if (!io.askYesNo("{s} Ok to set (y/n)? ", .{item.name})) continue;
        }
        var attr = item.attr;
        if (flags.set_a) |v| attr.archived = v;
        if (flags.set_f) |v| attr.fifo = v;
        if (flags.set_g) |v| attr.global = v;
        if (flags.set_r) |v| attr.read_only = v;
        if (flags.set_d) |v| attr.directory = v;
        folder.setAttributes(item, attr) catch {
            io.screenFmt("{s} not set\r\n", .{item.name});
            failed = true;
            continue;
        };
        var name: [12]u8 = undefined;
        var letters: [6]u8 = undefined;
        io.writeFmt(" {d}{c}:{s} set to {s}\r\n", .{ folder.user, 'A' + folder.drive, folder.shownName(item, &name), formatSetAttrs(item.attr, &letters) });
    }
    return @intFromBool(failed);
}

const set_allowed: tdos.prompt.AllowedOptions = .{
    .n = true,
    .y = true,
    .attr_ops = true,
};

fn runSet(spec: []const u8, flags: tdos.prompt.OptionFlags) usize {
    defer Folder.goHome();
    var fba = std.heap.FixedBufferAllocator.init(tdos.tdos.tpaHeapSlice());
    return runSetCore(fba.allocator(), spec, flags);
}

fn runMain() usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed = tdos.prompt.parseArgs(tail, 1, set_allowed) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.screenLine("Usage: SET {[d:][path/]filespec} {;+A ;-A ;+F ;-F ;+G ;-G ;+R ;-R ;+D ;-D ;N ;Y}"),
            error.InvalidOption => tdos.io.screenLine("Invalid option"),
            error.ConflictingOptions => tdos.io.screenLine("Conflicting options"),
        }
        return 1;
    };

    if (parsed.count == 1) {
        return runSet(parsed.positional[0], parsed.flags);
    }

    var line_buf: [130]u8 = undefined;
    while (tdos.prompt.readInteractiveSpec(&line_buf)) |line| {
        const lp = tdos.prompt.parseArgs(line, 1, set_allowed) catch |err| {
            switch (err) {
                error.TooManyArgs => tdos.io.screenLine("Usage: [d:][path/]filespec {;options}"),
                error.InvalidOption => tdos.io.screenLine("Invalid option"),
                error.ConflictingOptions => tdos.io.screenLine("Conflicting options"),
            }
            continue;
        };
        if (lp.count != 1) continue;
        const merged = tdos.prompt.mergeOptions(parsed.flags, lp.flags);
        _ = runSet(lp.positional[0], merged);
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

fn setIn(line: []const u8) !usize {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    defer Folder.goHome();
    const parsed = try tdos.prompt.parseArgs(line, 1, set_allowed);
    return runSetCore(arena.allocator(), parsed.positional[0], parsed.flags);
}

test "SET handles >512 files, ;+D/;-D, ;+G, and drive R/O without cap" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.kinds[0] = .tdfsd;
    fake.start();
    for (0..600) |i| {
        var buf: [12]u8 = undefined;
        const f = try fake.add(0, 0, "/", try std.fmt.bufPrint(&buf, "S{d:0>3}.TMP", .{i}), "");
        f.extents = 2;
        f.high[3] = 0x80; // the bits that SET doesn't know stay
    }
    try t.expectEqual(0, try setIn("*.TMP ;+D +G ;N"));
    for (fake.files.items) |*f| try t.expectEqualSlices(u8, &.{ 0, 0x80, 0, 0x80, 0, 0, 0, 0, 0, 0x80, 0 }, &f.high);
    fake.out.clearRetainingCapacity();

    try t.expectEqual(0, try setIn("S000.TMP ;-D"));
    try fake.expectOut(" 0A:S000    .TMP set to G\r\n");
    try t.expectEqual(0, fake.files.items[0].high[1]);

    try t.expectEqual(0, try setIn("B: ;+R"));
    try t.expectEqual(0b10, fake.read_only);
    try t.expectEqual(0, try setIn("B: ;-R"));
    try t.expectEqual(0, fake.read_only);
    try t.expectEqual(0, fake.drive);
    try fake.expectOut("Drive B set to read-only\r\nDrive B set to read/write\r\n");
}

test "SET on FAT drive updates ATTR_SYSTEM (0x04) for ;+G and preserves ATTR_DIRECTORY (0x10)" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.kinds[0] = .fat;
    fake.start();
    (try fake.add(0, 0, "/", "FILE.TXT", "")).dos = 0x22;
    (try fake.add(0, 0, "/", "SUBDIR", "")).dos = 0x10;
    try t.expectEqual(0, try setIn("*.* ;+G +R -A +D ;N"));
    try t.expectEqual(0x07, fake.files.items[0].dos);
    try t.expectEqual(0x15, fake.files.items[1].dos);
    try fake.expectOut(" 0A:FILE    .TXT set to GR\r\n 0A:SUBDIR  .    set to DGR\r\n");
}
