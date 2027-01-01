const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");

const ShowEntry = struct {
    name11: [11]u8,
    is_ro: bool = false,
    is_archive: bool = false,
    is_global: bool = false,
    is_fifo: bool = false,
    is_dir: bool = false,
};

const Ops = struct {
    ctx: *anyopaque,
    getDrive: *const fn (*anyopaque) u8,
    getUser: *const fn (*anyopaque) u8,
    getLoginMask: *const fn (*anyopaque) u16,
    getRoMask: *const fn (*anyopaque) u16,
    probeDrive: *const fn (*anyopaque, u8) tdos.fs_cap.DriveCaps,
    fatdirGetcwd: *const fn (*anyopaque, u8, *[124]u8) tdos.tdos.GetcwdResult,
    fatdirChdir: *const fn (*anyopaque, u8, []const u8) u8,
    fatdirFind: *const fn (*anyopaque, u8, u16, u8, *const [11]u8, u16, *tdos.tdos.FatDirEntry) u8,
    cpmSearchFirst: *const fn (*anyopaque, u8, *const [11]u8, *[128]u8) u8,
    cpmSearchNext: *const fn (*anyopaque, u8, *const [11]u8, *[128]u8) u8,
    confirmWildcard: *const fn (*anyopaque, bool, bool, bool) tdos.prompt.ConfirmMode,
    waitForCr: *const fn (*anyopaque) void,
    outStr: *const fn (*anyopaque, bool, []const u8) void,

    fn outLine(self: Ops, to_list: bool, s: []const u8) void {
        self.outStr(self.ctx, to_list, s);
        self.outStr(self.ctx, to_list, "\r\n");
    }

    fn outFmt(self: Ops, to_list: bool, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, fmt, args) catch "<fmt overflow>";
        self.outStr(self.ctx, to_list, s);
    }
};

fn collectShowCpm(
    ops: Ops,
    alloc: std.mem.Allocator,
    drv: u8,
    pat11: *const [11]u8,
    items: *std.ArrayList(ShowEntry),
) !void {
    var seen: std.AutoHashMapUnmanaged([11]u8, void) = .empty;
    defer seen.deinit(alloc);

    var dma: [128]u8 = @splat(0);
    var al = ops.cpmSearchFirst(ops.ctx, drv, pat11, &dma);
    while (al <= 3) {
        const off = @as(usize, al) * 32;
        const entry = dma[off .. off + 32];
        if (entry[0] != 0xE5) {
            var name11: [11]u8 = undefined;
            for (0..11) |i| name11[i] = entry[1 + i] & 0x7F;
            const gop = try seen.getOrPut(alloc, name11);
            if (!gop.found_existing) {
                try items.append(alloc, .{
                    .name11 = name11,
                    .is_fifo = (entry[1] & 0x80) != 0,
                    .is_dir = (entry[2] & 0x80) != 0,
                    .is_ro = (entry[9] & 0x80) != 0,
                    .is_global = (entry[10] & 0x80) != 0,
                    .is_archive = (entry[11] & 0x80) != 0,
                });
            }
        }
        al = ops.cpmSearchNext(ops.ctx, drv, pat11, &dma);
    }
}

fn collectShowFatdir(
    ops: Ops,
    alloc: std.mem.Allocator,
    drv: u8,
    pat11: *const [11]u8,
    is_fat: bool,
    items: *std.ArrayList(ShowEntry),
) !void {
    var idx_map: std.AutoHashMapUnmanaged([11]u8, usize) = .empty;
    defer idx_map.deinit(alloc);

    var pos: u16 = 0;
    var entry: tdos.tdos.FatDirEntry = .{};

    // Include directories (0x10), Hidden (0x02), and System/Global (0x04) + normal files.
    while (ops.fatdirFind(ops.ctx, drv, pos, 0x16, pat11, 0xFFFF, &entry) == 0) {
        pos = entry.pos;
        if (entry.name11[0] == '.') continue;
        const gop = try idx_map.getOrPut(alloc, entry.name11);
        if (!gop.found_existing) {
            gop.value_ptr.* = items.items.len;
            try items.append(alloc, .{
                .name11 = entry.name11,
                .is_ro = (entry.attr & 0x01) != 0,
                .is_global = (entry.attr & 0x04) != 0,
                .is_dir = (entry.attr & 0x10) != 0,
                .is_archive = (entry.attr & 0x20) != 0,
            });
        }
    }

    if (!is_fat) {
        // Augment with CP/M xattr bits (FIFO f1, Dir f2, Global t2) on tdfsd in O(1) per entry.
        var dma: [128]u8 = @splat(0);
        var al = ops.cpmSearchFirst(ops.ctx, drv, pat11, &dma);
        while (al <= 3) {
            const off = @as(usize, al) * 32;
            const ce = dma[off .. off + 32];
            if (ce[0] != 0xE5) {
                var n11: [11]u8 = undefined;
                for (0..11) |i| n11[i] = ce[1 + i] & 0x7F;
                if (idx_map.get(n11)) |idx| {
                    const it = &items.items[idx];
                    if ((ce[1] & 0x80) != 0) it.is_fifo = true;
                    if ((ce[2] & 0x80) != 0) it.is_dir = true;
                    if ((ce[9] & 0x80) != 0) it.is_ro = true;
                    if ((ce[10] & 0x80) != 0) it.is_global = true;
                    if ((ce[11] & 0x80) != 0) it.is_archive = true;
                }
            }
            al = ops.cpmSearchNext(ops.ctx, drv, pat11, &dma);
        }
    }
}

fn formatAttrSummary(it: *const ShowEntry, letters_buf: *[6]u8, desc_buf: *[48]u8) struct { letters: []const u8, desc: []const u8 } {
    var ln: usize = 0;
    if (it.is_archive) {
        letters_buf[ln] = 'A';
        ln += 1;
    }
    if (it.is_dir) {
        letters_buf[ln] = 'D';
        ln += 1;
    }
    if (it.is_fifo) {
        letters_buf[ln] = 'F';
        ln += 1;
    }
    if (it.is_global) {
        letters_buf[ln] = 'G';
        ln += 1;
    }
    if (it.is_ro) {
        letters_buf[ln] = 'R';
        ln += 1;
    }
    if (ln == 0) {
        letters_buf[0] = '-';
        ln = 1;
    }

    const ro_str: []const u8 = if (it.is_ro) "R/O" else "R/W";
    var pos: usize = 0;
    @memcpy(desc_buf[pos .. pos + ro_str.len], ro_str);
    pos += ro_str.len;
    const extras = [_]struct { set: bool, label: []const u8 }{
        .{ .set = it.is_archive, .label = ", Archive" },
        .{ .set = it.is_dir, .label = ", Dir" },
        .{ .set = it.is_fifo, .label = ", FIFO" },
        .{ .set = it.is_global, .label = ", Global" },
    };
    for (extras) |ex| {
        if (ex.set and pos + ex.label.len <= desc_buf.len) {
            @memcpy(desc_buf[pos .. pos + ex.label.len], ex.label);
            pos += ex.label.len;
        }
    }
    return .{ .letters = letters_buf[0..ln], .desc = desc_buf[0..pos] };
}

fn runShowCore(
    ops: Ops,
    alloc: std.mem.Allocator,
    spec: []const u8,
    flags: tdos.prompt.OptionFlags,
) usize {
    const sp = tdos.path.splitDirAndLeaf(spec) catch |err| {
        switch (err) {
            error.InvalidDrive => ops.outLine(false, "Invalid drive"),
            error.InvalidPath, error.InvalidFilename => ops.outLine(false, "Invalid filename"),
        }
        return 1;
    };

    const drv = sp.drive orelse ops.getDrive(ops.ctx);
    const login_mask = ops.getLoginMask(ops.ctx);
    if ((login_mask & (@as(u16, 1) << @intCast(drv & 0x0F))) == 0) {
        ops.outLine(false, "Invalid drive");
        return 1;
    }

    const to_list = flags.opt_l;
    const drv_ch: u8 = 'A' + @as(u8, @intCast(drv & 0x0F));

    // Drive-only status: SHOW d:
    if (sp.drive != null and sp.dir_path.len == 0 and sp.leaf.len == 0) {
        const ro_vec = ops.getRoMask(ops.ctx);
        const is_ro = (ro_vec & (@as(u16, 1) << @intCast(drv & 0x0F))) != 0;
        ops.outFmt(to_list, "Drive {c} is {s}\r\n", .{
            drv_ch,
            if (is_ro) "read-only" else "read/write",
        });
        return 0;
    }

    const caps = ops.probeDrive(ops.ctx, drv);
    const user = ops.getUser(ops.ctx);
    const use_fatdir = caps.has_fatdir and (user == 0 or caps.kind == .fat);

    var orig_abs: [124]u8 = @splat(0);
    var orig_len: usize = 0;
    var cwd_changed = false;
    if (sp.dir_path.len > 0) {
        if (!use_fatdir) {
            ops.outLine(false, "No directories on this drive");
            return 1;
        }
        var raw_buf: [124]u8 = @splat(0);
        const info = ops.fatdirGetcwd(ops.ctx, drv, &raw_buf);
        if (info.al == 0) {
            const raw = tdos.path.trimNul(&raw_buf);
            orig_len = tdos.path.translateSlashes(raw, &orig_abs).len;
        } else {
            orig_abs[0] = '/';
            orig_len = 1;
        }
        if (ops.fatdirChdir(ops.ctx, drv, sp.dir_path) != 0) {
            ops.outLine(false, "Directory not found");
            return 1;
        }
        cwd_changed = true;
    }
    defer if (cwd_changed) {
        _ = ops.fatdirChdir(ops.ctx, drv, orig_abs[0..orig_len]);
    };

    var pat11: [11]u8 = @splat('?');
    var has_wild = true;
    if (sp.leaf.len > 0) {
        const parsed_fcb = tdos.path.parseFcb(sp.leaf) catch {
            ops.outLine(false, "Invalid filename");
            return 1;
        };
        if (!parsed_fcb.has_name) {
            ops.outLine(false, "Invalid filename");
            return 1;
        }
        pat11 = parsed_fcb.fcb[1..12].*;
        has_wild = parsed_fcb.has_wild;
    }

    var items: std.ArrayList(ShowEntry) = .empty;
    defer items.deinit(alloc);

    if (use_fatdir) {
        collectShowFatdir(ops, alloc, drv, &pat11, caps.kind == .fat, &items) catch {
            ops.outLine(false, "Insufficient memory");
            return 1;
        };
    } else {
        collectShowCpm(ops, alloc, drv, &pat11, &items) catch {
            ops.outLine(false, "Insufficient memory");
            return 1;
        };
    }

    if (items.items.len == 0) {
        ops.outLine(false, "File not found");
        return 1;
    }

    const mode = ops.confirmWildcard(ops.ctx, has_wild, flags.opt_n, flags.opt_y);

    for (items.items) |*it| {
        var pad: [12]u8 = undefined;
        tdos.path.formatName12Padded(&it.name11, false, &pad);
        var lbuf: [6]u8 = undefined;
        var dbuf: [48]u8 = undefined;
        const summary = formatAttrSummary(it, &lbuf, &dbuf);
        ops.outFmt(to_list, " {d}{c}:{s} has attributes: {s} ({s})\r\n", .{
            user,
            drv_ch,
            pad[0..],
            summary.letters,
            summary.desc,
        });
        if (has_wild and mode == .ask_each and !to_list) {
            ops.waitForCr(ops.ctx);
        }
    }

    return 0;
}

const show_allowed: tdos.prompt.AllowedOptions = .{
    .l = true,
    .n = true,
    .y = true,
};

// --- Target runtime bindings ---

const RealCtx = struct {
    srch_fcb: [36]u8 = @splat(0),
};

fn realGetDrive(_: *anyopaque) u8 {
    return tdos.sys.drvGet();
}

fn realGetUser(_: *anyopaque) u8 {
    return @truncate(tdos.sys.fUserNum(0xFF));
}

fn realGetLoginMask(_: *anyopaque) u16 {
    return tdos.sys.drvLoginVec();
}

fn realGetRoMask(_: *anyopaque) u16 {
    return tdos.sys.drvRoVec();
}

fn realProbeDrive(_: *anyopaque, drv: u8) tdos.fs_cap.DriveCaps {
    return tdos.fs_cap.probeDrive(drv);
}

fn realFatdirGetcwd(_: *anyopaque, drv: u8, out_path: *[124]u8) tdos.tdos.GetcwdResult {
    return tdos.tdos.fatdirGetcwd(drv, out_path);
}

fn realFatdirChdir(_: *anyopaque, drv: u8, path: []const u8) u8 {
    return tdos.tdos.fatdirChdir(drv, path);
}

fn realFatdirFind(_: *anyopaque, drv: u8, pos: u16, sattr: u8, pat11: *const [11]u8, dir_id: u16, out: *tdos.tdos.FatDirEntry) u8 {
    return tdos.tdos.fatdirFind(drv, pos, sattr, pat11, dir_id, out);
}

fn realCpmSearchFirst(raw_ctx: *anyopaque, drv: u8, pat11: *const [11]u8, dma: *[128]u8) u8 {
    const ctx: *RealCtx = @ptrCast(@alignCast(raw_ctx));
    _ = tdos.sys.fDmaOff(dma);
    ctx.srch_fcb = @splat(0);
    ctx.srch_fcb[0] = (drv & 0x0F) + 1;
    @memcpy(ctx.srch_fcb[1..12], pat11);
    return tdos.sys.fSearchFirst(&ctx.srch_fcb);
}

fn realCpmSearchNext(raw_ctx: *anyopaque, _: u8, _: *const [11]u8, dma: *[128]u8) u8 {
    const ctx: *RealCtx = @ptrCast(@alignCast(raw_ctx));
    _ = tdos.sys.fDmaOff(dma);
    return tdos.sys.fSearchNext(&ctx.srch_fcb);
}

fn realConfirmWildcard(_: *anyopaque, has_wild: bool, opt_n: bool, opt_y: bool) tdos.prompt.ConfirmMode {
    return tdos.prompt.confirmWildcardMode(has_wild, opt_n, opt_y);
}

fn realWaitForCr(_: *anyopaque) void {
    tdos.io.writeStr("Enter <CR> to continue");
    while (true) {
        const ch: u8 = @truncate(tdos.sys.ecall(6, 0xFD, 0, 0));
        switch (ch) {
            '\r', '\n' => {
                tdos.io.writeStr("\r\n");
                return;
            },
            0x03 => {
                tdos.io.writeStr("^C\r\n");
                tdos.sys.exit();
            },
            else => {},
        }
    }
}

fn realOutStr(_: *anyopaque, to_list: bool, s: []const u8) void {
    tdos.io.outStr(to_list, s);
}

fn runShow(spec: []const u8, flags: tdos.prompt.OptionFlags) usize {
    var ctx: RealCtx = .{};
    const ops: Ops = .{
        .ctx = &ctx,
        .getDrive = realGetDrive,
        .getUser = realGetUser,
        .getLoginMask = realGetLoginMask,
        .getRoMask = realGetRoMask,
        .probeDrive = realProbeDrive,
        .fatdirGetcwd = realFatdirGetcwd,
        .fatdirChdir = realFatdirChdir,
        .fatdirFind = realFatdirFind,
        .cpmSearchFirst = realCpmSearchFirst,
        .cpmSearchNext = realCpmSearchNext,
        .confirmWildcard = realConfirmWildcard,
        .waitForCr = realWaitForCr,
        .outStr = realOutStr,
    };

    var fba = std.heap.FixedBufferAllocator.init(tdos.tdos.tpaHeapSlice());
    return runShowCore(ops, fba.allocator(), spec, flags);
}

fn runMain() usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed = tdos.prompt.parseArgs(tail, 1, show_allowed) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.writeLine("Usage: SHOW {[d:][path/]filespec} {;L ;N ;Y}"),
            error.InvalidOption => tdos.io.writeLine("Invalid option"),
            error.ConflictingOptions => tdos.io.writeLine("Conflicting options"),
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
                error.TooManyArgs => tdos.io.writeLine("Usage: [d:][path/]filespec {;L ;N ;Y}"),
                error.InvalidOption => tdos.io.writeLine("Invalid option"),
                error.ConflictingOptions => tdos.io.writeLine("Conflicting options"),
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

const MockFile = struct {
    name11: [11]u8,
    is_ro: bool = false,
    is_global: bool = false,
    extents: u8 = 1,
};

const MockCtx = struct {
    alloc: std.mem.Allocator,
    files: std.ArrayList(MockFile) = .empty,
    search_items: std.ArrayList(usize) = .empty,
    search_idx: usize = 0,
    con_out: std.ArrayList(u8) = .empty,
    lst_out: std.ArrayList(u8) = .empty,
    cr_waits: usize = 0,

    fn deinit(self: *MockCtx) void {
        self.files.deinit(self.alloc);
        self.search_items.deinit(self.alloc);
        self.con_out.deinit(self.alloc);
        self.lst_out.deinit(self.alloc);
    }

    fn ops(self: *MockCtx) Ops {
        return .{
            .ctx = self,
            .getDrive = mockGetDrive,
            .getUser = mockGetUser,
            .getLoginMask = mockGetLoginMask,
            .getRoMask = mockGetRoMask,
            .probeDrive = mockProbeDrive,
            .fatdirGetcwd = mockFatdirGetcwd,
            .fatdirChdir = mockFatdirChdir,
            .fatdirFind = mockFatdirFind,
            .cpmSearchFirst = mockCpmSearchFirst,
            .cpmSearchNext = mockCpmSearchNext,
            .confirmWildcard = mockConfirmWildcard,
            .waitForCr = mockWaitForCr,
            .outStr = mockOutStr,
        };
    }

    fn mockGetDrive(_: *anyopaque) u8 {
        return 0;
    }
    fn mockGetUser(_: *anyopaque) u8 {
        return 0;
    }
    fn mockGetLoginMask(_: *anyopaque) u16 {
        return 0b0011;
    }
    fn mockGetRoMask(_: *anyopaque) u16 {
        return 0;
    }
    fn mockProbeDrive(_: *anyopaque, _: u8) tdos.fs_cap.DriveCaps {
        return .{ .kind = .tdfsd, .has_fatdir = true, .has_subdirs = true, .has_users = true };
    }
    fn mockFatdirGetcwd(_: *anyopaque, _: u8, out_path: *[124]u8) tdos.tdos.GetcwdResult {
        out_path[0] = '/';
        return .{ .al = 0, .is_fat = false };
    }
    fn mockFatdirChdir(_: *anyopaque, _: u8, _: []const u8) u8 {
        return 0;
    }
    fn mockFatdirFind(raw: *anyopaque, _: u8, pos: u16, _: u8, pat11: *const [11]u8, _: u16, out: *tdos.tdos.FatDirEntry) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        var i: usize = pos;
        while (i < self.files.items.len) : (i += 1) {
            const f = self.files.items[i];
            if (tdos.path.matchName11(&f.name11, pat11)) {
                out.* = .{
                    .pos = @intCast(i + 1),
                    .name11 = f.name11,
                    .attr = if (f.is_ro) 0x01 else 0,
                };
                return 0;
            }
        }
        return 0xFF;
    }
    fn mockCpmSearchFirst(raw: *anyopaque, _: u8, pat11: *const [11]u8, dma: *[128]u8) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        self.search_items.clearRetainingCapacity();
        self.search_idx = 0;
        for (self.files.items, 0..) |f, idx| {
            if (tdos.path.matchName11(&f.name11, pat11)) {
                for (0..f.extents) |_| {
                    self.search_items.append(self.alloc, idx) catch unreachable;
                }
            }
        }
        return mockCpmSearchNext(raw, 0, pat11, dma);
    }
    fn mockCpmSearchNext(raw: *anyopaque, _: u8, _: *const [11]u8, dma: *[128]u8) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        if (self.search_idx >= self.search_items.items.len) return 0xFF;
        const f = self.files.items[self.search_items.items[self.search_idx]];
        self.search_idx += 1;
        @memset(dma, 0);
        @memcpy(dma[1..12], &f.name11);
        if (f.is_ro) dma[9] |= 0x80;
        if (f.is_global) dma[10] |= 0x80;
        return 0;
    }
    fn mockConfirmWildcard(_: *anyopaque, has_wild: bool, opt_n: bool, opt_y: bool) tdos.prompt.ConfirmMode {
        if (opt_n) return .all;
        if (opt_y or has_wild) return .ask_each;
        return .all;
    }
    fn mockWaitForCr(raw: *anyopaque) void {
        @as(*MockCtx, @ptrCast(@alignCast(raw))).cr_waits += 1;
    }
    fn mockOutStr(raw: *anyopaque, to_list: bool, s: []const u8) void {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        const dest = if (to_list) &self.lst_out else &self.con_out;
        dest.appendSlice(self.alloc, s) catch unreachable;
    }
};

test "SHOW handles >512 files with O(1) lookup and routes ;L to list device without CR waits" {
    var ctx: MockCtx = .{ .alloc = std.testing.allocator };
    defer ctx.deinit();

    var nb: [12]u8 = undefined;
    for (0..600) |i| {
        const fname = try std.fmt.bufPrint(&nb, "H{d:0>3}.TMP", .{i});
        const p = try tdos.path.parseFcb(fname);
        try ctx.files.append(std.testing.allocator, .{
            .name11 = p.fcb[1..12].*,
            .is_ro = (i == 0),
            .is_global = (i == 599),
            .extents = 2,
        });
    }

    const parsed = try tdos.prompt.parseArgs("*.TMP ;L ;Y", 1, show_allowed);
    const rc = runShowCore(ctx.ops(), std.testing.allocator, parsed.positional[0], parsed.flags);
    try std.testing.expectEqual(@as(usize, 0), rc);
    try std.testing.expectEqual(@as(usize, 0), ctx.con_out.items.len);
    try std.testing.expectEqual(@as(usize, 0), ctx.cr_waits);

    var lines: usize = 0;
    var it = std.mem.splitSequence(u8, ctx.lst_out.items, "\r\n");
    while (it.next()) |line| {
        if (line.len > 0) lines += 1;
    }
    try std.testing.expectEqual(@as(usize, 600), lines);
    try std.testing.expect(std.mem.indexOf(u8, ctx.lst_out.items, "H000    .TMP has attributes: R (R/O)") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.lst_out.items, "H599    .TMP has attributes: G (R/W, Global)") != null);
}
