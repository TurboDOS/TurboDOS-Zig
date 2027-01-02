const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const Folder = tdos.Folder;
const io = tdos.io;

var buffer: [32 * 1024]u8 = undefined;

const Both = struct {
    from: *const Folder,
    to: *const Folder,
    flags: tdos.prompt.OptionFlags,
    mode: tdos.prompt.ConfirmMode,
};

fn openSpec(folder: *Folder, spec: []const u8, use: Folder.Use) bool {
    folder.open(spec, use) catch |err| {
        io.screenLine(switch (err) {
            error.InvalidFilename, error.NoDirectories => if (use == .files) "Invalid filename 1" else "Invalid filename 2",
            else => |e| Folder.message(e),
        });
        return false;
    };
    return true;
}

fn copyOneFile(gpa: std.mem.Allocator, both: Both, item: *Folder.Item) error{OutOfMemory}!bool {
    const from = both.from;
    const to = both.to;
    const flags = both.flags;
    var name_buf: [Folder.MAX_NAME]u8 = undefined;
    const name = to.targetName(item, &name_buf) catch |err| {
        switch (err) {
            error.ShortNamesOnly => io.screenFmt("{s} not copied, drive {c} has only names of 8 and 3 characters\r\n", .{ item.name, 'A' + to.drive }),
            error.InvalidFilename => io.screenLine("Invalid filename 2"),
        }
        return false;
    };
    const there = to.find(gpa, name) catch |err| {
        io.screenLine(if (err == error.InvalidFilename) "Invalid filename 2" else Folder.message(err));
        return if (err == error.OutOfMemory) error.OutOfMemory else false;
    };

    // A long name can be typed in other capitals, or as the short name.
    if (from.same(to) and std.mem.eql(u8, item.name, if (there) |old| old.name else name)) {
        io.screenFmt("{s} copy to same filename\r\n", .{item.name});
        return false;
    }
    if (item.attr.fifo) {
        io.screenFmt("{s} FIFO file, not copied\r\n", .{item.name});
        return false;
    }
    if (flags.opt_a and item.attr.archived) return true;

    if (from.isPattern() and both.mode == .ask_each) {
        Folder.goHome();
        if (!io.askYesNo("{s} -> {s} Ok to copy (y/n)? ", .{ item.name, name })) return true;
    }
    if (flags.opt_r and there == null) return true;
    if (flags.opt_x and there != null) return true;

    if (there) |*old| if (!old.directory and from.maybeSameFile(item, to, old, &buffer)) {
        // Nothing is deleted then, also with ;E.
        io.screenFmt("{f} has the same contents, not copied\r\n", .{Shown{ .folder = to, .name = old.name }});
        return !flags.opt_e;
    };

    const target: Shown = .{ .folder = to, .name = name };
    // Open the source first, before the destination is deleted.
    var file = from.openFile(item.name) catch {
        io.screenLine("Unable to open source file");
        return false;
    };
    var is_open = true;
    defer if (is_open) file.close() catch {};

    if (there) |old| {
        if (old.attr.read_only or old.directory) {
            io.screenLine("Unable to create destination file");
            return false;
        }
        if (flags.opt_y or !flags.opt_n and !flags.opt_r and !(from.isPattern() and both.mode == .all)) {
            Folder.goHome();
            if (!io.askYesNo("{f} already exists, delete (y/n)? ", .{target})) return true;
        }
        to.delete(name) catch {
            io.screenLine("Unable to create destination file");
            return false;
        };
        io.writeFmt("{f} already exists, deleted\r\n", .{target});
    }

    to.copyFrom(&file, name, &buffer) catch |err| {
        io.screenLine(switch (err) {
            error.NotCreated => "Unable to create destination file",
            error.ReadError => "Unable to read source file",
            error.WriteError => "Unable to write destination file",
            error.NotClosed => "Unable to close destination file",
        });
        return false;
    };
    from.findDate(item);
    to.keepDate(name, item);
    is_open = false;
    file.close() catch {
        io.screenLine("Unable to close source file");
        return false;
    };
    const source: Shown = .{ .folder = from, .name = item.name };
    io.writeFmt("{f} copied to {f}\r\n", .{ source, target });

    if (flags.opt_a) {
        var attr = item.attr;
        attr.archived = true;
        from.setAttributes(item, attr) catch {
            io.screenLine("Unable to set attributes on source file");
            return false;
        };
    }
    if (flags.opt_e) {
        if (item.attr.read_only) {
            io.screenFmt("{f} read-only, not deleted\r\n", .{source});
            return false;
        }
        from.delete(item.name) catch {
            io.screenFmt("{f} not deleted\r\n", .{source});
            return false;
        };
        io.writeFmt("{f} deleted\r\n", .{source});
    }
    return true;
}

/// `0B:Letters/To the bank.txt`
const Shown = struct {
    folder: *const Folder,
    name: []const u8,

    pub fn format(self: Shown, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const dir, const slash = self.folder.shownDir();
        try w.print("{d}{c}:{s}{s}{s}", .{ self.folder.user, 'A' + self.folder.drive, dir, slash, self.name });
    }
};

fn runCopyCore(gpa: std.mem.Allocator, src: []const u8, dst: []const u8, flags: tdos.prompt.OptionFlags) usize {
    var from: Folder = undefined;
    var to: Folder = undefined;
    if (!openSpec(&from, src, .files) or !openSpec(&to, dst, .target)) return 1;

    if (tdos.sys.drvRoVec() >> @intCast(to.drive) & 1 != 0) {
        io.screenLine("Destination drive read-only");
        return 1;
    }
    const items = from.list(gpa, .files) catch |err| {
        io.screenLine(if (err == error.InvalidFilename) "Invalid filename 1" else Folder.message(err));
        return 1;
    };
    if (items.len == 0) {
        io.screenLine("File not found");
        return 1;
    }
    Folder.goHome();
    const both: Both = .{
        .from = &from,
        .to = &to,
        .flags = flags,
        .mode = tdos.prompt.confirmWildcardMode(from.isPattern(), flags.opt_n, flags.opt_y),
    };
    var failed = false;
    for (items) |*item| {
        const right = copyOneFile(gpa, both, item) catch return 1;
        if (!right) failed = true;
    }
    return @intFromBool(failed);
}

const copy_allowed: tdos.prompt.AllowedOptions = .{
    .a = true,
    .e = true,
    .n = true,
    .r = true,
    .x = true,
    .y = true,
};

fn runCopy(src: []const u8, dst: []const u8, flags: tdos.prompt.OptionFlags) usize {
    defer Folder.goHome();
    var fba = std.heap.FixedBufferAllocator.init(tdos.tdos.tpaHeapSlice());
    return runCopyCore(fba.allocator(), src, dst, flags);
}

fn runMain() usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed = tdos.prompt.parseArgs(tail, 2, copy_allowed) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.screenLine("Usage: COPY {[d:][path/]src} {[d:][path/]dst} {;A ;E ;N ;R ;X ;Y}"),
            error.InvalidOption => tdos.io.screenLine("Invalid option"),
            error.ConflictingOptions => tdos.io.screenLine("Conflicting options"),
        }
        return 1;
    };

    if (parsed.count == 2) {
        return runCopy(parsed.positional[0], parsed.positional[1], parsed.flags);
    }
    if (parsed.count == 1) {
        tdos.io.screenLine("Usage: COPY {[d:][path/]src} {[d:][path/]dst} {;A ;E ;N ;R ;X ;Y}");
        return 1;
    }

    var line_buf: [130]u8 = undefined;
    while (tdos.prompt.readInteractiveSpec(&line_buf)) |line| {
        const lp = tdos.prompt.parseArgs(line, 2, copy_allowed) catch |err| {
            switch (err) {
                error.TooManyArgs => tdos.io.screenLine("Usage: [d:][path/]src [d:][path/]dst {;A ;E ;N ;R ;X ;Y}"),
                error.InvalidOption => tdos.io.screenLine("Invalid option"),
                error.ConflictingOptions => tdos.io.screenLine("Conflicting options"),
            }
            continue;
        };
        if (lp.count != 2) {
            tdos.io.screenLine("Usage: [d:][path/]src [d:][path/]dst {;A ;E ;N ;R ;X ;Y}");
            continue;
        }
        const merged = tdos.prompt.mergeOptions(parsed.flags, lp.flags);
        _ = runCopy(lp.positional[0], lp.positional[1], merged);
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

/// Runs one COPY on the fake drives.
fn copyIn(fake: *tdos.Fake, src: []const u8, dst: []const u8, flags: tdos.prompt.OptionFlags) usize {
    _ = fake;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    defer Folder.goHome();
    return runCopyCore(arena.allocator(), src, dst, flags);
}

test "COPY opens source before prompting or deleting existing destination" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.start();
    (try fake.add(0, 0, "/", "SRC.TXT", "new data")).fail_open = true;
    _ = try fake.add(1, 0, "/", "DST.TXT", "precious destination");

    try t.expectEqual(1, copyIn(&fake, "A:SRC.TXT", "B:DST.TXT", .{}));
    try fake.expectOut("Unable to open source file\r\n");
    try t.expectEqualStrings("precious destination", fake.get(1, 0, "/", "DST.TXT").?.data.items);

    fake.get(0, 0, "/", "SRC.TXT").?.fail_open = false;
    fake.answer = 'N';
    try t.expectEqual(0, copyIn(&fake, "A:SRC.TXT", "B:DST.TXT", .{}));
    try t.expectEqualStrings("precious destination", fake.get(1, 0, "/", "DST.TXT").?.data.items);
    fake.answer = 'Y';
    try t.expectEqual(0, copyIn(&fake, "A:SRC.TXT", "B:DST.TXT", .{}));
    try t.expectEqualStrings("new data", fake.get(1, 0, "/", "DST.TXT").?.data.items);
    try t.expect(fake.allClosed());
}

test "COPY on non-T-44 CP/M drive preserves 0x1A bytes and never deletes source on read error with ;E" {
    var fake: tdos.Fake = .{ .lengths = 0 };
    defer fake.deinit();
    fake.start();
    var payload: [384]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i * 7);
    payload[5] = 0x1A;
    payload[130] = 0x1A;
    payload[300] = 0x1A;
    _ = try fake.add(0, 0, "/", "BIN.DAT", &payload);

    try t.expectEqual(0, copyIn(&fake, "BIN.DAT", "B:BIN2.DAT", .{}));
    try t.expectEqualSlices(u8, &payload, fake.get(1, 0, "/", "BIN2.DAT").?.data.items);

    (try fake.add(0, 0, "/", "ERR.DAT", &payload)).bad_record = 1;
    fake.out.clearRetainingCapacity();
    try t.expectEqual(1, copyIn(&fake, "ERR.DAT", "B:ERR2.DAT", .{ .opt_e = true }));
    try fake.expectOut("Unable to read source file\r\n");
    try t.expect(fake.get(0, 0, "/", "ERR.DAT") != null);
    try t.expect(fake.allClosed());

    // Also where the length is known.
    fake.lengths = 0xFFFF;
    try t.expectEqual(1, copyIn(&fake, "ERR.DAT", "B:ERR3.DAT", .{ .opt_e = true }));
    try t.expect(fake.get(0, 0, "/", "ERR.DAT") != null and fake.allClosed());
}

test "COPY supports user-prefixed drive specs (0A:ONE.TXT, 7B:, B7:, 3:) and restores user" {
    var fake: tdos.Fake = .{ .user = 2 };
    defer fake.deinit();
    fake.start();
    _ = try fake.add(0, 0, "/", "ONE.TXT", "user0 data");
    _ = try fake.add(1, 7, "/", "SEVEN.BIN", "user7 data");

    try t.expectEqual(0, copyIn(&fake, "0A:ONE.TXT", "7B:", .{}));
    try t.expectEqual(2, fake.user);
    try t.expectEqualStrings("user0 data", fake.get(1, 7, "/", "ONE.TXT").?.data.items);
    try fake.expectOut("0A:ONE.TXT copied to 7B:ONE.TXT\r\n");

    // The same name in another user area is another file.
    try t.expectEqual(0, copyIn(&fake, "0A:ONE.TXT", "3:", .{}));
    try t.expectEqual(2, fake.user);
    try t.expect(fake.get(0, 3, "/", "ONE.TXT") != null);
    fake.out.clearRetainingCapacity();

    try t.expectEqual(1, copyIn(&fake, "7B:SEVEN.BIN", "B7:", .{}));
    try fake.expectOut("SEVEN.BIN copy to same filename\r\n");

    try t.expectEqual(1, copyIn(&fake, "32A:ONE.TXT", "B:", .{}));
    try t.expectEqual(2, fake.user);
    try fake.expectOut("Invalid user number\r\n");
}

test "COPY handles >512 wildcard matches without cap and reports Insufficient memory on OOM" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.start();
    for (0..600) |i| {
        var buf: [12]u8 = undefined;
        const f = try fake.add(0, 0, "/", try std.fmt.bufPrint(&buf, "F{d:0>3}.TMP", .{i}), "x");
        f.extents = 2; // the same name twice
    }
    try t.expectEqual(0, copyIn(&fake, "*.TMP", "B:", .{ .opt_n = true }));
    try t.expectEqual(1200, fake.files.items.len);

    var tiny: [64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&tiny);
    fake.out.clearRetainingCapacity();
    try t.expectEqual(1, runCopyCore(fba.allocator(), "*.TMP", "B:", .{ .opt_n = true }));
    try fake.expectOut("Insufficient memory\r\n");
}

test "COPY: one file with two paths stays" {
    var fake: tdos.Fake = .{ .alias = 1 };
    defer fake.deinit();
    fake.start();
    _ = try fake.add(0, 0, "/", "ONE.TXT", "the only copy");
    for ([_]bool{ false, true }) |erase| {
        try t.expectEqual(@intFromBool(erase), copyIn(&fake, "A:ONE.TXT", "B:", .{ .opt_n = true, .opt_e = erase }));
        try fake.expectOut("0B:ONE.TXT has the same contents, not copied\r\n");
    }
    try t.expectEqualStrings("the only copy", fake.get(0, 0, "/", "ONE.TXT").?.data.items);
    try t.expect(fake.allClosed());
}

test "COPY: two letters of one drive have one current directory" {
    var fake: tdos.Fake = .{ .alias = 1 };
    defer fake.deinit();
    fake.kinds[0] = .tdfsd;
    fake.kinds[1] = .tdfsd;
    fake.start();
    for ([_][]const u8{ "ONE.TXT", "TWO.TXT" }) |name| {
        _ = try fake.add(0, 0, "/", name, name);
        _ = try fake.add(0, 0, "/SUB", name, "old");
    }
    try t.expectEqual(0, copyIn(&fake, "A:*.TXT", "B:SUB", .{ .opt_n = true }));
    for ([_][]const u8{ "ONE.TXT", "TWO.TXT" }) |name| {
        try t.expectEqualStrings(name, fake.get(0, 0, "/", name).?.data.items);
        try t.expectEqualStrings(name, fake.get(0, 0, "/SUB", name).?.data.items);
    }
    try t.expectEqualStrings("/", fake.dirs[0]);
    fake.dirs[0] = "/SUB";
    Folder.forget();
    try t.expectEqual(0, copyIn(&fake, "A:/ONE.TXT", "B:NEW.TXT", .{ .opt_n = true }));
    try t.expect(fake.get(0, 0, "/SUB", "NEW.TXT") != null);
    try t.expectEqualStrings("/SUB", fake.dirs[0]);
}

test "COPY refuses a directory whose path FATDIR cuts" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.kinds[1] = .tdfsd;
    fake.start();
    _ = try fake.add(0, 0, "/", "ONE.TXT", "1");
    try t.expectEqual(1, copyIn(&fake, "A:ONE.TXT", "B:DEEP", .{}));
    try fake.expectOut("The path of the directory is too long\r\n");
    try t.expectEqualStrings("/", fake.dirs[1]);
    try t.expectEqual(1, fake.files.items.len);
}

test "COPY rejects non-UG5 ;B and ;C options" {
    try t.expectError(error.InvalidOption, tdos.prompt.parseArgs("A.TXT B: ;B", 2, copy_allowed));
    try t.expectError(error.InvalidOption, tdos.prompt.parseArgs("A.TXT B: ;C", 2, copy_allowed));
    const ok = try tdos.prompt.parseArgs("A.TXT B: ;A;E;N;R", 2, copy_allowed);
    try t.expect(ok.flags.opt_a and ok.flags.opt_e and ok.flags.opt_n and ok.flags.opt_r);
}

test "COPY between tdfsd (T-44/45) drive and legacy CP/M master (no T-44/45)" {
    var fake: tdos.Fake = .{ .lengths = 0b01 };
    defer fake.deinit();
    fake.start();
    const text67 = "Line 1 from Z80 TurboDOS 1.4x master without T-44/T-45 extensions!\n";
    _ = try fake.add(1, 0, "/", "TEST.TXT", text67);
    _ = try fake.add(0, 0, "/", "README.TXT", "Hello from tdfsd with exact byte length!");

    // Without a length the whole record is copied.
    try t.expectEqual(0, copyIn(&fake, "B:TEST.TXT", "A:BACK.TXT", .{ .opt_n = true }));
    const back = fake.get(0, 0, "/", "BACK.TXT").?.data.items;
    try t.expectEqual(128, back.len);
    try t.expectEqualStrings(text67, back[0..67]);

    // To a drive without lengths, with function 22 and ^Z behind the text.
    try t.expectEqual(0, copyIn(&fake, "A:README.TXT", "B:WRITTEN.TXT", .{ .opt_n = true }));
    const written = fake.get(1, 0, "/", "WRITTEN.TXT").?.data.items;
    try t.expectEqual(128, written.len);
    try t.expectEqualStrings("Hello from tdfsd with exact byte length!\x1A", written[0..41]);

    // Between drives with lengths it stays what it was.
    fake.lengths = 0b11;
    try t.expectEqual(0, copyIn(&fake, "A:README.TXT", "B:EXACT.TXT", .{ .opt_n = true }));
    try t.expectEqualStrings("Hello from tdfsd with exact byte length!", fake.get(1, 0, "/", "EXACT.TXT").?.data.items);
}

test "COPY into a directory, with attributes" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.kinds[1] = .tdfsd;
    fake.start();
    _ = try fake.add(1, 0, "/", "NEW.TXT", "1");
    (try fake.add(1, 0, "/", "OLD.TXT", "2")).high[10] = 0x80;
    (try fake.add(1, 0, "/", "PIPE.TXT", "3")).high[0] = 0x80;
    try t.expectEqual(1, copyIn(&fake, "B:*.TXT", "B:SUB", .{ .opt_n = true, .opt_a = true }));
    try fake.expectOut("0B:NEW.TXT copied to 0B:SUB/NEW.TXT\r\nPIPE.TXT FIFO file, not copied\r\n");
    try t.expect(fake.get(1, 0, "/SUB", "NEW.TXT") != null and fake.get(1, 0, "/SUB", "OLD.TXT") == null);
    try t.expectEqual(0x80, fake.get(1, 0, "/", "NEW.TXT").?.high[10]);
    try t.expectEqualStrings("/", fake.dirs[1]);
    try t.expectEqual(1, copyIn(&fake, "B:NEW.TXT", "B:NOTHING/", .{}));
    try fake.expectOut("Directory not found\r\n");
}
