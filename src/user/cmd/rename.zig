const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const Folder = tdos.Folder;
const io = tdos.io;

fn say(err: anyerror, which: []const u8) usize {
    switch (err) {
        error.InvalidDrive => io.screenLine("Invalid drive letter usage"),
        error.InvalidUser => io.screenLine("Invalid user number usage"),
        error.InvalidPath, error.InvalidFilename => io.screenFmt("Invalid filename {s}\r\n", .{which}),
        else => |e| io.screenLine(Folder.message(@errorCast(e))),
    }
    return 1;
}

fn runRenameCore(gpa: std.mem.Allocator, old_spec: []const u8, new_spec: []const u8, opt_n: bool, opt_y: bool) usize {
    var old = tdos.path.splitUserDriveDirAndLeaf(old_spec) catch |err| return say(err, "1");
    var new = tdos.path.splitUserDriveDirAndLeaf(new_spec) catch |err| return say(err, "2");
    if (old.leaf.len == 0) return say(error.InvalidFilename, "1");
    if (new.leaf.len == 0) return say(error.InvalidFilename, "2");

    // Both are on one drive and in one user area. Either name can say which.
    const user: u8 = @truncate(tdos.sys.fUserNum(0xFF));
    if (new.drive) |d| if (d != old.drive orelse tdos.sys.drvGet()) return say(error.InvalidDrive, "");
    if (new.user) |u| if (u != old.user orelse user) return say(error.InvalidUser, "");
    old.drive = old.drive orelse new.drive;
    old.user = old.user orelse new.user;
    new.drive = old.drive;
    new.user = old.user;

    var from: Folder = undefined;
    var to: Folder = undefined;
    from.openSplit(old, .files) catch |err| return say(err, "1");
    to.openSplit(new, .files) catch |err| return say(err, "2");
    if (isReadOnly(&from)) {
        io.screenLine("Destination drive read only");
        return 1;
    }
    // A pattern doesn't rename directories.
    const items = from.list(gpa, if (from.isPattern()) .files else .all) catch |err| return say(err, "1");
    if (items.len == 0) {
        io.screenLine("File not found");
        return 1;
    }
    Folder.goHome();
    const mode = tdos.prompt.confirmWildcardMode(from.isPattern(), opt_n, opt_y);
    var failed = false;
    var renamed = false;
    for (items) |*item| {
        if (renameOne(gpa, &from, &to, item, mode)) |done| {
            renamed = renamed or done;
        } else |err| switch (err) {
            error.Failed => failed = true,
            error.Stop => return 1,
        }
    }
    return @intFromBool(failed and !renamed);
}

fn isReadOnly(folder: *const Folder) bool {
    return tdos.sys.drvRoVec() >> @intCast(folder.drive) & 1 != 0;
}

/// False: the user said no.
fn renameOne(gpa: std.mem.Allocator, from: *const Folder, to: *const Folder, item: *const Folder.Item, mode: tdos.prompt.ConfirmMode) error{ Failed, Stop }!bool {
    var name_buf: [Folder.MAX_NAME]u8 = undefined;
    const name = to.targetName(item, &name_buf) catch |err| {
        _ = say(err, "2");
        return error.Failed;
    };
    const old: Typed = .{ .folder = from, .name = item.name };
    const new: Typed = .{ .folder = to, .name = name };
    const same_folder = from.same(to);
    if (same_folder and std.mem.eql(u8, item.name, name)) {
        io.screenFmt("{f} rename to same filename\r\n", .{old});
        return error.Failed;
    }
    if (item.attr.read_only and !item.directory) {
        io.screenFmt("{f} read only\r\n", .{old});
        return error.Failed;
    }
    const there = to.find(gpa, name) catch |err| {
        _ = say(err, "2");
        return if (err == error.OutOfMemory) error.Stop else error.Failed;
    };
    // Its own name in other capitals is free.
    if (there) |other| if (!same_folder or !std.mem.eql(u8, other.name, item.name)) {
        io.screenFmt("{f} already exists\r\n", .{new});
        return error.Failed;
    };
    if (mode == .ask_each) {
        Folder.goHome();
        if (!io.askYesNo("{f} to {f} Ok to rename (y/n)? ", .{ old, new })) return false;
    }
    from.rename(item, to, name) catch {
        if (isReadOnly(from)) {
            io.screenLine("Destination drive read only");
            return error.Stop;
        }
        io.screenFmt("{f} rename failed\r\n", .{old});
        return error.Failed;
    };
    io.writeFmt(" {d}{c}:{f} renamed {d}{c}:{f}\r\n", .{ from.user, 'A' + from.drive, old, to.user, 'A' + to.drive, new });
    return true;
}

/// A name with its directory, as the user gave that.
const Typed = struct {
    folder: *const Folder,
    name: []const u8,

    pub fn format(self: Typed, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const typed = self.folder.typed;
        const slash = if (typed.len == 0 or std.mem.endsWith(u8, typed, "/")) "" else "/";
        try w.print("{s}{s}{s}", .{ typed, slash, self.name });
    }
};

fn runRename(old_spec: []const u8, new_spec: []const u8, opt_n: bool, opt_y: bool) usize {
    defer Folder.goHome();
    var fba = std.heap.FixedBufferAllocator.init(tdos.tdos.tpaHeapSlice());
    return runRenameCore(fba.allocator(), old_spec, new_spec, opt_n, opt_y);
}

fn runMain() usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed_args = tdos.prompt.parseConfirmArgs(tail, 2) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.screenLine("Usage: RENAME [d:][path/]oldname [path/]newname {;N|;Y}"),
            error.InvalidOption => tdos.io.screenLine("Invalid option"),
            error.ConflictingOptions => tdos.io.screenLine("Conflicting options"),
        }
        return 1;
    };

    if (parsed_args.count == 2) {
        return runRename(
            parsed_args.positional[0],
            parsed_args.positional[1],
            parsed_args.flags.opt_n,
            parsed_args.flags.opt_y,
        );
    }

    if (parsed_args.count == 1 or parsed_args.flags.opt_n or parsed_args.flags.opt_y) {
        tdos.io.screenLine("Usage: RENAME [d:][path/]oldname [path/]newname {;N|;Y}");
        return 1;
    }

    var line_buf: [130]u8 = undefined;
    while (tdos.prompt.readInteractiveSpec(&line_buf)) |line| {
        const line_args = tdos.prompt.parseConfirmArgs(line, 2) catch |err| {
            switch (err) {
                error.TooManyArgs => tdos.io.screenLine("Usage: [d:][path/]oldname [path/]newname {;N|;Y}"),
                error.InvalidOption => tdos.io.screenLine("Invalid option"),
                error.ConflictingOptions => tdos.io.screenLine("Conflicting options"),
            }
            continue;
        };
        if (line_args.count != 2) {
            tdos.io.screenLine("Usage: [d:][path/]oldname [path/]newname {;N|;Y}");
            continue;
        }
        _ = runRename(
            line_args.positional[0],
            line_args.positional[1],
            line_args.flags.opt_n,
            line_args.flags.opt_y,
        );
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

fn renameIn(old: []const u8, new: []const u8, opt_n: bool) usize {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    defer Folder.goHome();
    return runRenameCore(arena.allocator(), old, new, opt_n, false);
}

test "RENAME UG5 messages: success, same-name, read-only, existing target, R/O drive, missing" {
    var fake: tdos.Fake = .{ .read_only = 0b10 };
    defer fake.deinit();
    fake.start();
    _ = try fake.add(0, 0, "/", "ONE.TXT", "");
    (try fake.add(0, 0, "/", "RO.TXT", "")).high[8] = 0x80;
    _ = try fake.add(0, 0, "/", "EXIST.TXT", "");
    _ = try fake.add(1, 0, "/", "RODRV.TXT", "");
    for ([_]struct { []const u8, []const u8, usize, []const u8 }{
        .{ "NOPE.TXT", "TWO.TXT", 1, "File not found" },
        .{ "ONE.TXT", "ONE.TXT", 1, "ONE.TXT rename to same filename" },
        .{ "RO.TXT", "RW.TXT", 1, "RO.TXT read only" },
        .{ "ONE.TXT", "EXIST.TXT", 1, "EXIST.TXT already exists" },
        .{ "B:RODRV.TXT", "NEW.TXT", 1, "Destination drive read only" },
        .{ "ONE.TXT", "REN.TXT", 0, " 0A:ONE.TXT renamed 0A:REN.TXT" },
        .{ "A:REN.TXT", "B:TWO.TXT", 1, "Invalid drive letter usage" },
        .{ "REN.TXT", "B:TWO.TXT", 1, "Invalid drive letter usage" },
        .{ "Q:REN.TXT", "TWO.TXT", 1, "Invalid drive letter usage" },
        .{ "32:REN.TXT", "TWO.TXT", 1, "Invalid user number usage" },
        .{ "A32:REN.TXT", "TWO.TXT", 1, "Invalid user number usage" },
        .{ "REN.TXT", "4:TWO.TXT", 1, "Invalid user number usage" },
        .{ "NEW.TXT=OLD.TXT", "X.TXT", 1, "Invalid filename 1" },
        .{ "A\\B.TXT", "X.TXT", 1, "Invalid filename 1" },
        .{ "REN.TXT", "MY X.TXT", 1, "Invalid filename 2" },
        .{ "REN.TXT", "SUB/X.TXT", 1, "No directories on this drive" },
    }) |case| {
        try t.expectEqual(case[2], renameIn(case[0], case[1], false));
        try t.expectStringStartsWith(fake.out.items, case[3]);
        try t.expectEqual(case[3].len + 2, fake.out.items.len);
        fake.out.clearRetainingCapacity();
    }
}

test "RENAME wildcard handles >512 files without cap on FATDIR and CP/M and avoids self-loop" {
    for ([_]bool{ true, false }) |directories| {
        var fake: tdos.Fake = .{};
        defer fake.deinit();
        if (directories) fake.kinds[0] = .tdfsd;
        fake.start();
        for (0..650) |i| {
            var buf: [12]u8 = undefined;
            const f = try fake.add(0, 0, "/", try std.fmt.bufPrint(&buf, "F{d:0>3}.TMP", .{i}), "");
            if (!directories) f.extents = 3;
        }
        try t.expectEqual(0, renameIn("*.TMP", "*.REN", true));
        for (fake.files.items) |*f| try t.expectEqualStrings("REN", f.name11[8..]);

        // The new names fit the old pattern too.
        _ = try fake.add(0, 0, "/", "A11.TXT", "");
        _ = try fake.add(0, 0, "/", "A22.TXT", "");
        fake.out.clearRetainingCapacity();
        try t.expectEqual(0, renameIn("A*.TXT", "AB*.TXT", true));
        try fake.expectOut(" 0A:A11.TXT renamed 0A:AB1.TXT\r\n 0A:A22.TXT renamed 0A:AB2.TXT\r\n");
        try t.expectEqual(1, renameIn("AB1.*", "AB1.*", true));
        try fake.expectOut("AB1.TXT rename to same filename\r\n");
    }
}

test "RENAME moves files and directories, and gives the name with its directory" {
    var fake: tdos.Fake = .{ .user = 5 };
    defer fake.deinit();
    fake.kinds[1] = .tdfsd;
    fake.start();
    _ = try fake.add(1, 0, "/", "ONE.TXT", "");
    (try fake.add(1, 0, "/", "OLD", "")).dos = 0x10;
    try t.expectEqual(0, renameIn("0B:ONE.TXT", "SUB/TWO.TXT", false));
    try fake.expectOut(" 0B:ONE.TXT renamed 0B:SUB/TWO.TXT\r\n");
    try t.expect(fake.get(1, 0, "/SUB", "TWO.TXT") != null);
    try t.expectEqual(0, renameIn("0B:OLD", "NEW", false));
    try t.expect(fake.get(1, 0, "/", "NEW") != null);
    try t.expectEqual(5, fake.user);
}
