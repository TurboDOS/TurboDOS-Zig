const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");

const Ops = struct {
    ctx: *anyopaque,
    getDrive: *const fn (*anyopaque) u8,
    getLoginMask: *const fn (*anyopaque) u16,
    writeStr: *const fn (*anyopaque, []const u8) void,

    fn writeLine(self: Ops, s: []const u8) void {
        self.writeStr(self.ctx, s);
        self.writeStr(self.ctx, "\r\n");
    }
};

fn runLabelCore(ops: Ops, tail: []const u8) usize {
    const parsed = tdos.prompt.parseArgs(tail, 1, .{}) catch |err| {
        switch (err) {
            error.TooManyArgs => ops.writeLine("Usage: LABEL [d:]filename"),
            error.InvalidOption, error.ConflictingOptions => ops.writeLine("Invalid option"),
        }
        return 1;
    };

    if (parsed.count != 1) {
        ops.writeLine("Usage: LABEL [d:]filename");
        return 1;
    }

    const sp = tdos.path.splitDirAndLeaf(parsed.positional[0]) catch |err| {
        switch (err) {
            error.InvalidDrive => ops.writeLine("Invalid drive"),
            error.InvalidPath, error.InvalidFilename => ops.writeLine("Invalid disk label"),
        }
        return 1;
    };
    if (sp.dir_path.len > 0 or sp.leaf.len == 0) {
        ops.writeLine("Invalid disk label");
        return 1;
    }

    const drv = sp.drive orelse ops.getDrive(ops.ctx);
    const login_mask = ops.getLoginMask(ops.ctx);
    if ((login_mask & (@as(u16, 1) << @intCast(drv & 0x0F))) == 0) {
        ops.writeLine("Invalid drive");
        return 1;
    }

    const fcb = tdos.path.parseFcb(sp.leaf) catch {
        ops.writeLine("Invalid disk label");
        return 1;
    };
    if (!fcb.has_name or fcb.has_wild) {
        ops.writeLine("Invalid disk label");
        return 1;
    }

    // Writing a volume label requires direct physical disk access (unavailable on Phase 1 tdfsd drives).
    ops.writeLine("Unable to label disk");
    return 1;
}

// --- Target runtime bindings ---

fn realGetDrive(_: *anyopaque) u8 {
    return tdos.sys.drvGet();
}

fn realGetLoginMask(_: *anyopaque) u16 {
    return tdos.sys.drvLoginVec();
}

fn realWriteStr(_: *anyopaque, s: []const u8) void {
    tdos.io.writeScreen(s);
}

fn runMain() usize {
    var dummy: u8 = 0;
    const ops: Ops = .{
        .ctx = &dummy,
        .getDrive = realGetDrive,
        .getLoginMask = realGetLoginMask,
        .writeStr = realWriteStr,
    };
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);
    return runLabelCore(ops, tail);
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

const MockCtx = struct {
    alloc: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,

    fn deinit(self: *MockCtx) void {
        self.out.deinit(self.alloc);
    }

    fn ops(self: *MockCtx) Ops {
        return .{
            .ctx = self,
            .getDrive = mockGetDrive,
            .getLoginMask = mockGetLoginMask,
            .writeStr = mockWriteStr,
        };
    }

    fn mockGetDrive(_: *anyopaque) u8 {
        return 0;
    }
    fn mockGetLoginMask(_: *anyopaque) u16 {
        return 0b0011;
    }
    fn mockWriteStr(raw: *anyopaque, s: []const u8) void {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        self.out.appendSlice(self.alloc, s) catch unreachable;
    }
};

test "LABEL matches UG5 write-only syntax (no display-only LABEL d: mode)" {
    var ctx: MockCtx = .{ .alloc = std.testing.allocator };
    defer ctx.deinit();

    // Missing argument -> Usage
    try std.testing.expectEqual(@as(usize, 1), runLabelCore(ctx.ops(), ""));
    try std.testing.expect(std.mem.indexOf(u8, ctx.out.items, "Usage: LABEL") != null);

    // Drive-only LABEL B: -> Invalid disk label (no display-only mode)
    ctx.out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 1), runLabelCore(ctx.ops(), "B:"));
    try std.testing.expect(std.mem.indexOf(u8, ctx.out.items, "Invalid disk label") != null);

    // Wildcard rejected
    ctx.out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 1), runLabelCore(ctx.ops(), "B:*.DAT"));
    try std.testing.expect(std.mem.indexOf(u8, ctx.out.items, "Invalid disk label") != null);

    // Valid label spec on tdfsd -> Unable to label disk
    ctx.out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 1), runLabelCore(ctx.ops(), "B:PAYABLES.DAT"));
    try std.testing.expect(std.mem.indexOf(u8, ctx.out.items, "Unable to label disk") != null);
}
