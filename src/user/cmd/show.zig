const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const Folder = tdos.Folder;
const io = tdos.io;

/// `AG (R/W, Archive, Global)`
fn writeAttributes(to_list: bool, attr: Folder.Attributes) void {
    const all = [_]struct { bool, u8, []const u8 }{
        .{ attr.archived, 'A', ", Archive" }, .{ attr.directory, 'D', ", Dir" }, .{ attr.fifo, 'F', ", FIFO" },
        .{ attr.global, 'G', ", Global" },    .{ attr.read_only, 'R', "" },
    };
    var any = false;
    for (all) |a| if (a[0]) {
        io.outByte(to_list, a[1]);
        any = true;
    };
    io.outStr(to_list, if (any) " (" else "- (");
    io.outStr(to_list, if (attr.read_only) "R/O" else "R/W");
    for (all) |a| if (a[0]) io.outStr(to_list, a[2]);
    io.outLine(to_list, ")");
}

fn showDrive(drive: u8, to_list: bool) usize {
    if (tdos.sys.drvLoginVec() >> @intCast(drive) & 1 == 0) {
        io.screenLine("Invalid drive");
        return 1;
    }
    const read_only = tdos.sys.drvRoVec() >> @intCast(drive) & 1 != 0;
    io.outFmt(to_list, "Drive {c} is {s}\r\n", .{ 'A' + drive, if (read_only) "read-only" else "read/write" });
    return 0;
}

fn runShowCore(gpa: std.mem.Allocator, spec: []const u8, flags: tdos.prompt.OptionFlags) usize {
    const to_list = flags.opt_l;
    // Only a drive: `SHOW B:`.
    if (tdos.path.splitUserDriveDirAndLeaf(spec)) |s| {
        if (s.drive != null and s.user == null and s.dir_path.len == 0 and s.leaf.len == 0) return showDrive(s.drive.?, to_list);
    } else |_| {}

    var folder: Folder = undefined;
    folder.open(spec, .files) catch |err| {
        io.screenLine(Folder.message(err));
        return 1;
    };
    const items = folder.list(gpa, .all) catch |err| {
        io.screenLine(Folder.message(err));
        return 1;
    };
    if (items.len == 0) {
        io.screenLine("File not found");
        return 1;
    }
    Folder.goHome();
    const mode = tdos.prompt.confirmWildcardMode(folder.isPattern(), flags.opt_n, flags.opt_y);
    for (items) |*item| {
        var name: [12]u8 = undefined;
        io.outFmt(to_list, " {d}{c}:{s} has attributes: ", .{ folder.user, 'A' + folder.drive, folder.shownName(item, &name) });
        writeAttributes(to_list, item.attr);
        if (folder.isPattern() and mode == .ask_each and !to_list) waitForCr();
    }
    return 0;
}

const show_allowed: tdos.prompt.AllowedOptions = .{
    .l = true,
    .n = true,
    .y = true,
};

fn waitForCr() void {
    io.writeScreen("Enter <CR> to continue");
    while (true) {
        const ch: u8 = @truncate(tdos.sys.ecall(6, 0xFD, 0, 0));
        switch (ch) {
            '\r', '\n' => {
                io.writeScreen("\r\n");
                return;
            },
            0x03 => {
                io.writeScreen("^C\r\n");
                tdos.sys.exit();
            },
            else => {},
        }
    }
}

fn runShow(spec: []const u8, flags: tdos.prompt.OptionFlags) usize {
    defer Folder.goHome();
    var fba = std.heap.FixedBufferAllocator.init(tdos.tdos.tpaHeapSlice());
    return runShowCore(fba.allocator(), spec, flags);
}

fn runMain() usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed = tdos.prompt.parseArgs(tail, 1, show_allowed) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.screenLine("Usage: SHOW {[d:][path/]filespec} {;L ;N ;Y}"),
            error.InvalidOption => tdos.io.screenLine("Invalid option"),
            error.ConflictingOptions => tdos.io.screenLine("Conflicting options"),
        }
        return 1;
    };

    if (parsed.count == 1) {
        return runShow(parsed.positional[0], parsed.flags);
    }

    var line_buf: [130]u8 = undefined;
    while (tdos.prompt.readInteractiveSpec(&line_buf)) |line| {
        const lp = tdos.prompt.parseArgs(line, 1, show_allowed) catch |err| {
            switch (err) {
                error.TooManyArgs => tdos.io.screenLine("Usage: [d:][path/]filespec {;L ;N ;Y}"),
                error.InvalidOption => tdos.io.screenLine("Invalid option"),
                error.ConflictingOptions => tdos.io.screenLine("Conflicting options"),
            }
            continue;
        };
        if (lp.count != 1) continue;
        const merged = tdos.prompt.mergeOptions(parsed.flags, lp.flags);
        _ = runShow(lp.positional[0], merged);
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

fn showIn(line: []const u8) !usize {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    defer Folder.goHome();
    const parsed = try tdos.prompt.parseArgs(line, 1, show_allowed);
    return runShowCore(arena.allocator(), parsed.positional[0], parsed.flags);
}

test "SHOW handles >512 files with O(1) lookup and routes ;L to list device without CR waits" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.start();
    for (0..600) |i| {
        var buf: [12]u8 = undefined;
        const f = try fake.add(0, 0, "/", try std.fmt.bufPrint(&buf, "H{d:0>3}.TMP", .{i}), "");
        f.extents = 2;
        if (i == 0) f.high[8] = 0x80;
        if (i == 599) f.high[9] = 0x80;
    }
    fake.answer = 0; // a wait for the user would never end
    try t.expectEqual(0, try showIn("*.TMP ;L ;Y"));
    try t.expectEqual(0, fake.out.items.len);
    try t.expectEqual(600, std.mem.countScalar(u8, fake.printed.items, '\n'));
    try t.expectStringStartsWith(fake.printed.items, " 0A:H000    .TMP has attributes: R (R/O)\r\n");
    try t.expectStringEndsWith(fake.printed.items, " 0A:H599    .TMP has attributes: G (R/W, Global)\r\n");

    fake.answer = '\r';
    try t.expectEqual(0, try showIn("H00*.TMP ;Y"));
    try t.expectEqual(10, std.mem.count(u8, fake.out.items, "Enter <CR> to continue"));
}

test "SHOW has the directories and the attributes that only an FCB has" {
    var fake: tdos.Fake = .{ .read_only = 0b10 };
    defer fake.deinit();
    fake.kinds[0] = .tdfsd;
    fake.start();
    (try fake.add(0, 0, "/SUB", "DEEP", "")).dos = 0x10;
    (try fake.add(0, 0, "/SUB", "PIPE.X", "")).high[0] = 0x80;
    _ = try fake.add(0, 0, "/SUB", "PLAIN.X", "");
    try t.expectEqual(0, try showIn("SUB/ ;N"));
    try fake.expectOut(" 0A:DEEP    .    has attributes: D (R/W, Dir)\r\n" ++
        " 0A:PIPE    .X   has attributes: F (R/W, FIFO)\r\n 0A:PLAIN   .X   has attributes: - (R/W)\r\n");
    try t.expectEqual(0, try showIn("B:"));
    try fake.expectOut("Drive B is read-only\r\n");
}
