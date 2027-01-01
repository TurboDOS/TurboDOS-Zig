const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");

const SetTarget = struct {
    name11: [11]u8,
    attr_f1: bool = false,
    attr_f2: bool = false,
    attr_f3: bool = false,
    attr_f4: bool = false,
    attr_t1: bool = false,
    attr_t2: bool = false,
    attr_t3: bool = false,
    dos_attr: u8 = 0,
};

const Ops = struct {
    ctx: *anyopaque,
    getDrive: *const fn (*anyopaque) u8,
    setDrive: *const fn (*anyopaque, u8) u16,
    getUser: *const fn (*anyopaque) u8,
    getLoginMask: *const fn (*anyopaque) u16,
    getRoMask: *const fn (*anyopaque) u16,
    drvWriteProtect: *const fn (*anyopaque) u8,
    drvReset: *const fn (*anyopaque, u16) u8,
    probeDrive: *const fn (*anyopaque, u8) tdos.fs_cap.DriveCaps,
    fatdirGetcwd: *const fn (*anyopaque, u8, *[124]u8) tdos.tdos.GetcwdResult,
    fatdirChdir: *const fn (*anyopaque, u8, []const u8) u8,
    fatdirFind: *const fn (*anyopaque, u8, u16, u8, *const [11]u8, u16, *tdos.tdos.FatDirEntry) u8,
    fatdirAttr: *const fn (*anyopaque, u8, *const [11]u8, bool, u8, ?*tdos.tdos.FatDirEntry) u8,
    cpmSearchFirst: *const fn (*anyopaque, u8, *const [11]u8, *[128]u8) u8,
    cpmSearchNext: *const fn (*anyopaque, u8, *const [11]u8, *[128]u8) u8,
    setAttrib: *const fn (*anyopaque, *[36]u8) u8,
    confirmWildcard: *const fn (*anyopaque, bool, bool, bool) tdos.prompt.ConfirmMode,
    askYesNo: *const fn (*anyopaque, []const u8) bool,
    writeStr: *const fn (*anyopaque, []const u8) void,

    fn writeLine(self: Ops, s: []const u8) void {
        self.writeStr(self.ctx, s);
        self.writeStr(self.ctx, "\r\n");
    }

    fn writeFmt(self: Ops, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, fmt, args) catch "<fmt overflow>";
        self.writeStr(self.ctx, s);
    }
};

fn collectCpmOrTdfsd(
    ops: Ops,
    alloc: std.mem.Allocator,
    drv: u8,
    pat11: *const [11]u8,
    targets: *std.ArrayList(SetTarget),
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
                try targets.append(alloc, .{
                    .name11 = name11,
                    .attr_f1 = (entry[1] & 0x80) != 0,
                    .attr_f2 = (entry[2] & 0x80) != 0,
                    .attr_f3 = (entry[3] & 0x80) != 0,
                    .attr_f4 = (entry[4] & 0x80) != 0,
                    .attr_t1 = (entry[9] & 0x80) != 0,
                    .attr_t2 = (entry[10] & 0x80) != 0,
                    .attr_t3 = (entry[11] & 0x80) != 0,
                });
            }
        }
        al = ops.cpmSearchNext(ops.ctx, drv, pat11, &dma);
    }
}

fn collectFat(
    ops: Ops,
    alloc: std.mem.Allocator,
    drv: u8,
    pat11: *const [11]u8,
    include_dirs: bool,
    targets: *std.ArrayList(SetTarget),
) !void {
    var seen: std.AutoHashMapUnmanaged([11]u8, void) = .empty;
    defer seen.deinit(alloc);

    var pos: u16 = 0;
    var entry: tdos.tdos.FatDirEntry = .{};
    const sattr: u8 = if (include_dirs) 0x16 else 0x06;
    while (ops.fatdirFind(ops.ctx, drv, pos, sattr, pat11, 0xFFFF, &entry) == 0) {
        pos = entry.pos;
        if (!include_dirs and (entry.attr & 0x10) != 0) continue;
        if (entry.name11[0] == '.') continue;
        const gop = try seen.getOrPut(alloc, entry.name11);
        if (!gop.found_existing) {
            try targets.append(alloc, .{
                .name11 = entry.name11,
                .attr_f2 = (entry.attr & 0x10) != 0,
                .attr_t1 = (entry.attr & 0x01) != 0,
                .attr_t2 = (entry.attr & 0x04) != 0,
                .attr_t3 = (entry.attr & 0x20) != 0,
                .dos_attr = entry.attr,
            });
        }
    }
}

fn formatSetAttrs(t: *const SetTarget, buf: *[6]u8) []const u8 {
    var n: usize = 0;
    if (t.attr_t3) {
        buf[n] = 'A';
        n += 1;
    }
    if (t.attr_f2) {
        buf[n] = 'D';
        n += 1;
    }
    if (t.attr_f1) {
        buf[n] = 'F';
        n += 1;
    }
    if (t.attr_t2) {
        buf[n] = 'G';
        n += 1;
    }
    if (t.attr_t1) {
        buf[n] = 'R';
        n += 1;
    }
    if (n == 0) {
        @memcpy(buf[0..3], "R/W");
        return buf[0..3];
    }
    return buf[0..n];
}

fn runSetCore(
    ops: Ops,
    alloc: std.mem.Allocator,
    spec: []const u8,
    flags: tdos.prompt.OptionFlags,
) usize {
    if (!flags.hasAttrOps()) {
        ops.writeLine("Usage: SET [d:][path/]filespec {;+A ;-A ;+F ;-F ;+G ;-G ;+R ;-R ;+D ;-D ;N ;Y}");
        return 1;
    }

    const sp = tdos.path.splitDirAndLeaf(spec) catch |err| {
        switch (err) {
            error.InvalidDrive => ops.writeLine("Invalid drive"),
            error.InvalidPath, error.InvalidFilename => ops.writeLine("Invalid filename"),
        }
        return 1;
    };

    const drv = sp.drive orelse ops.getDrive(ops.ctx);
    const login_mask = ops.getLoginMask(ops.ctx);
    if ((login_mask & (@as(u16, 1) << @intCast(drv & 0x0F))) == 0) {
        ops.writeLine("Invalid drive");
        return 1;
    }

    // Drive-level R/O: SET d: ;+R or SET d: ;-R
    if (sp.drive != null and sp.dir_path.len == 0 and sp.leaf.len == 0) {
        if (flags.hasNonDriveAttrOps() or flags.set_r == null) {
            ops.writeLine("Invalid option");
            return 1;
        }
        const drv_ch: u8 = 'A' + @as(u8, @intCast(drv & 0x0F));
        if (flags.set_r.?) {
            const orig = ops.getDrive(ops.ctx);
            if (drv != orig and ops.setDrive(ops.ctx, drv) != 0) {
                ops.writeLine("Invalid drive");
                return 1;
            }
            const rc = ops.drvWriteProtect(ops.ctx);
            if (drv != orig) _ = ops.setDrive(ops.ctx, orig);
            if (rc != 0) {
                ops.writeLine("Unable to set drive read-only");
                return 1;
            }
            ops.writeFmt("Drive {c} set to read-only\r\n", .{drv_ch});
        } else {
            const rc = ops.drvReset(ops.ctx, @as(u16, 1) << @intCast(drv & 0x0F));
            if (rc != 0) {
                ops.writeLine("Unable to set drive read/write");
                return 1;
            }
            ops.writeFmt("Drive {c} set to read/write\r\n", .{drv_ch});
        }
        return 0;
    }

    if (sp.leaf.len == 0) {
        ops.writeLine("Invalid filename");
        return 1;
    }

    const ro_vec = ops.getRoMask(ops.ctx);
    if ((ro_vec & (@as(u16, 1) << @intCast(drv & 0x0F))) != 0) {
        ops.writeLine("Destination drive read only");
        return 1;
    }

    const parsed_fcb = tdos.path.parseFcb(sp.leaf) catch {
        ops.writeLine("Invalid filename");
        return 1;
    };
    if (!parsed_fcb.has_name) {
        ops.writeLine("Invalid filename");
        return 1;
    }

    const caps = ops.probeDrive(ops.ctx, drv);
    const user = ops.getUser(ops.ctx);
    const use_fatdir = caps.has_fatdir and (user == 0 or caps.kind == .fat);

    var orig_abs: [124]u8 = @splat(0);
    var orig_len: usize = 0;
    var cwd_changed = false;
    if (sp.dir_path.len > 0) {
        if (!use_fatdir) {
            ops.writeLine("No directories on this drive");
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
            ops.writeLine("Directory not found");
            return 1;
        }
        cwd_changed = true;
    }
    defer if (cwd_changed) {
        _ = ops.fatdirChdir(ops.ctx, drv, orig_abs[0..orig_len]);
    };

    var targets: std.ArrayList(SetTarget) = .empty;
    defer targets.deinit(alloc);

    if (caps.kind == .fat) {
        collectFat(ops, alloc, drv, parsed_fcb.fcb[1..12], flags.set_d != null, &targets) catch {
            ops.writeLine("Insufficient memory");
            return 1;
        };
    } else {
        collectCpmOrTdfsd(ops, alloc, drv, parsed_fcb.fcb[1..12], &targets) catch {
            ops.writeLine("Insufficient memory");
            return 1;
        };
    }

    if (targets.items.len == 0) {
        ops.writeLine("File not found");
        return 1;
    }

    const mode = ops.confirmWildcard(ops.ctx, parsed_fcb.has_wild, flags.opt_n, flags.opt_y);
    var any_err = false;

    for (targets.items) |*t| {
        if (parsed_fcb.has_wild and mode == .ask_each) {
            var nb: [12]u8 = undefined;
            const nstr = tdos.path.formatName83Trimmed(&t.name11, &nb);
            var pbuf: [48]u8 = undefined;
            const p = std.fmt.bufPrint(&pbuf, "{s} Ok to set (y/n)? ", .{nstr}) catch "Ok to set (y/n)? ";
            if (!ops.askYesNo(ops.ctx, p)) continue;
        }

        if (flags.set_a) |v| t.attr_t3 = v;
        if (flags.set_f) |v| t.attr_f1 = v;
        if (flags.set_g) |v| t.attr_t2 = v;
        if (flags.set_r) |v| t.attr_t1 = v;
        if (flags.set_d) |v| t.attr_f2 = v;

        var ok = false;
        if (caps.kind == .fat) {
            var new_dos: u8 = t.dos_attr & ~@as(u8, 0x25);
            if (t.attr_t1) new_dos |= 0x01;
            if (t.attr_t2) new_dos |= 0x04;
            if (t.attr_t3) new_dos |= 0x20;
            ok = ops.fatdirAttr(ops.ctx, drv, &t.name11, true, new_dos, null) == 0;
        } else {
            var afcb: [36]u8 = @splat(0);
            afcb[0] = drv + 1;
            @memcpy(afcb[1..12], &t.name11);
            if (t.attr_f1) afcb[1] |= 0x80;
            if (t.attr_f2) afcb[2] |= 0x80;
            if (t.attr_f3) afcb[3] |= 0x80;
            if (t.attr_f4) afcb[4] |= 0x80;
            if (t.attr_t1) afcb[9] |= 0x80;
            if (t.attr_t2) afcb[10] |= 0x80;
            if (t.attr_t3) afcb[11] |= 0x80;
            ok = ops.setAttrib(ops.ctx, &afcb) == 0;
        }

        if (!ok) {
            ops.writeLine("Network error");
            any_err = true;
            continue;
        }

        var pad: [12]u8 = undefined;
        tdos.path.formatName12Padded(&t.name11, false, &pad);
        var abuf: [6]u8 = undefined;
        const astr = formatSetAttrs(t, &abuf);
        const drv_ch: u8 = 'A' + @as(u8, @intCast(drv & 0x0F));
        ops.writeFmt(" {d}{c}:{s} set to {s}\r\n", .{ user, drv_ch, pad[0..], astr });
    }

    return if (any_err) 1 else 0;
}

const set_allowed: tdos.prompt.AllowedOptions = .{
    .n = true,
    .y = true,
    .attr_ops = true,
};

// --- Target runtime bindings ---

const RealCtx = struct {
    srch_fcb: [36]u8 = @splat(0),
};

fn realGetDrive(_: *anyopaque) u8 {
    return tdos.sys.drvGet();
}

fn realSetDrive(_: *anyopaque, drv: u8) u16 {
    return tdos.sys.drvSet(drv);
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

fn realDrvWriteProtect(_: *anyopaque) u8 {
    return tdos.sys.drvWriteProtect();
}

fn realDrvReset(_: *anyopaque, mask: u16) u8 {
    return tdos.sys.drvReset(mask);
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

fn realFatdirAttr(_: *anyopaque, drv: u8, name11: *const [11]u8, set: bool, new_attr: u8, out: ?*tdos.tdos.FatDirEntry) u8 {
    return tdos.tdos.fatdirAttr(drv, name11, set, new_attr, out);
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

fn realSetAttrib(_: *anyopaque, fcb: *[36]u8) u8 {
    return tdos.sys.fAttrib(fcb);
}

fn realConfirmWildcard(_: *anyopaque, has_wild: bool, opt_n: bool, opt_y: bool) tdos.prompt.ConfirmMode {
    return tdos.prompt.confirmWildcardMode(has_wild, opt_n, opt_y);
}

fn realAskYesNo(_: *anyopaque, p: []const u8) bool {
    return tdos.io.promptYesNo(p);
}

fn realWriteStr(_: *anyopaque, s: []const u8) void {
    tdos.io.writeStr(s);
}

fn runSet(spec: []const u8, flags: tdos.prompt.OptionFlags) usize {
    var ctx: RealCtx = .{};
    const ops: Ops = .{
        .ctx = &ctx,
        .getDrive = realGetDrive,
        .setDrive = realSetDrive,
        .getUser = realGetUser,
        .getLoginMask = realGetLoginMask,
        .getRoMask = realGetRoMask,
        .drvWriteProtect = realDrvWriteProtect,
        .drvReset = realDrvReset,
        .probeDrive = realProbeDrive,
        .fatdirGetcwd = realFatdirGetcwd,
        .fatdirChdir = realFatdirChdir,
        .fatdirFind = realFatdirFind,
        .fatdirAttr = realFatdirAttr,
        .cpmSearchFirst = realCpmSearchFirst,
        .cpmSearchNext = realCpmSearchNext,
        .setAttrib = realSetAttrib,
        .confirmWildcard = realConfirmWildcard,
        .askYesNo = realAskYesNo,
        .writeStr = realWriteStr,
    };

    var fba = std.heap.FixedBufferAllocator.init(tdos.tdos.tpaHeapSlice());
    return runSetCore(ops, fba.allocator(), spec, flags);
}

fn runMain() usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed = tdos.prompt.parseArgs(tail, 1, set_allowed) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.writeLine("Usage: SET {[d:][path/]filespec} {;+A ;-A ;+F ;-F ;+G ;-G ;+R ;-R ;+D ;-D ;N ;Y}"),
            error.InvalidOption => tdos.io.writeLine("Invalid option"),
            error.ConflictingOptions => tdos.io.writeLine("Conflicting options"),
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
                error.TooManyArgs => tdos.io.writeLine("Usage: [d:][path/]filespec {;options}"),
                error.InvalidOption => tdos.io.writeLine("Invalid option"),
                error.ConflictingOptions => tdos.io.writeLine("Conflicting options"),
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

const MockFile = struct {
    name11: [11]u8,
    attr_f2: bool = false,
    attr_t1: bool = false,
    attr_t2: bool = false,
    extents: u8 = 1,
};

const MockCtx = struct {
    alloc: std.mem.Allocator,
    cur_drv: u8 = 0,
    ro_mask: u16 = 0,
    files: std.ArrayList(MockFile) = .empty,
    search_items: std.ArrayList(usize) = .empty,
    search_idx: usize = 0,
    out: std.ArrayList(u8) = .empty,

    fn deinit(self: *MockCtx) void {
        self.files.deinit(self.alloc);
        self.search_items.deinit(self.alloc);
        self.out.deinit(self.alloc);
    }

    fn ops(self: *MockCtx) Ops {
        return .{
            .ctx = self,
            .getDrive = mockGetDrive,
            .setDrive = mockSetDrive,
            .getUser = mockGetUser,
            .getLoginMask = mockGetLoginMask,
            .getRoMask = mockGetRoMask,
            .drvWriteProtect = mockDrvWriteProtect,
            .drvReset = mockDrvReset,
            .probeDrive = mockProbeDrive,
            .fatdirGetcwd = mockFatdirGetcwd,
            .fatdirChdir = mockFatdirChdir,
            .fatdirFind = mockFatdirFind,
            .fatdirAttr = mockFatdirAttr,
            .cpmSearchFirst = mockCpmSearchFirst,
            .cpmSearchNext = mockCpmSearchNext,
            .setAttrib = mockSetAttrib,
            .confirmWildcard = mockConfirmWildcard,
            .askYesNo = mockAskYesNo,
            .writeStr = mockWriteStr,
        };
    }

    fn mockGetDrive(raw: *anyopaque) u8 {
        return @as(*MockCtx, @ptrCast(@alignCast(raw))).cur_drv;
    }
    fn mockSetDrive(raw: *anyopaque, d: u8) u16 {
        @as(*MockCtx, @ptrCast(@alignCast(raw))).cur_drv = d;
        return 0;
    }
    fn mockGetUser(_: *anyopaque) u8 {
        return 0;
    }
    fn mockGetLoginMask(_: *anyopaque) u16 {
        return 0b0011;
    }
    fn mockGetRoMask(raw: *anyopaque) u16 {
        return @as(*MockCtx, @ptrCast(@alignCast(raw))).ro_mask;
    }
    fn mockDrvWriteProtect(raw: *anyopaque) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        self.ro_mask |= @as(u16, 1) << @intCast(self.cur_drv & 0x0F);
        return 0;
    }
    fn mockDrvReset(raw: *anyopaque, mask: u16) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        self.ro_mask &= ~mask;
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
    fn mockFatdirFind(_: *anyopaque, _: u8, _: u16, _: u8, _: *const [11]u8, _: u16, _: *tdos.tdos.FatDirEntry) u8 {
        return 0xFF;
    }
    fn mockFatdirAttr(_: *anyopaque, _: u8, _: *const [11]u8, _: bool, _: u8, _: ?*tdos.tdos.FatDirEntry) u8 {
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
        if (f.attr_f2) dma[2] |= 0x80;
        if (f.attr_t1) dma[9] |= 0x80;
        if (f.attr_t2) dma[10] |= 0x80;
        return 0;
    }
    fn mockSetAttrib(raw: *anyopaque, fcb: *[36]u8) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        var clean11: [11]u8 = undefined;
        for (0..11) |i| clean11[i] = fcb[1 + i] & 0x7F;
        for (self.files.items) |*f| {
            if (std.mem.eql(u8, &f.name11, &clean11)) {
                f.attr_f2 = (fcb[2] & 0x80) != 0;
                f.attr_t1 = (fcb[9] & 0x80) != 0;
                f.attr_t2 = (fcb[10] & 0x80) != 0;
                return 0;
            }
        }
        return 0xFF;
    }
    fn mockConfirmWildcard(_: *anyopaque, _: bool, opt_n: bool, _: bool) tdos.prompt.ConfirmMode {
        return if (opt_n) .all else .ask_each;
    }
    fn mockAskYesNo(_: *anyopaque, _: []const u8) bool {
        return true;
    }
    fn mockWriteStr(raw: *anyopaque, s: []const u8) void {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        self.out.appendSlice(self.alloc, s) catch unreachable;
    }
};

test "SET handles >512 files, ;+D/;-D, ;+G, and drive R/O without cap" {
    var ctx: MockCtx = .{ .alloc = std.testing.allocator };
    defer ctx.deinit();

    var nb: [12]u8 = undefined;
    for (0..600) |i| {
        const fname = try std.fmt.bufPrint(&nb, "S{d:0>3}.TMP", .{i});
        const p = try tdos.path.parseFcb(fname);
        try ctx.files.append(std.testing.allocator, .{ .name11 = p.fcb[1..12].*, .extents = 2 });
    }

    const parsed = try tdos.prompt.parseArgs("*.TMP ;+D +G ;N", 1, set_allowed);
    const rc = runSetCore(ctx.ops(), std.testing.allocator, parsed.positional[0], parsed.flags);
    try std.testing.expectEqual(@as(usize, 0), rc);
    for (ctx.files.items) |f| {
        try std.testing.expect(f.attr_f2 and f.attr_t2);
    }

    const parsed_off = try tdos.prompt.parseArgs("S000.TMP ;-D", 1, set_allowed);
    try std.testing.expectEqual(@as(usize, 0), runSetCore(ctx.ops(), std.testing.allocator, parsed_off.positional[0], parsed_off.flags));
    try std.testing.expect(!ctx.files.items[0].attr_f2 and ctx.files.items[0].attr_t2);

    // Drive-level R/O + R/W
    const drv_ro = try tdos.prompt.parseArgs("B: ;+R", 1, set_allowed);
    try std.testing.expectEqual(@as(usize, 0), runSetCore(ctx.ops(), std.testing.allocator, drv_ro.positional[0], drv_ro.flags));
    try std.testing.expectEqual(@as(u16, 0b0010), ctx.ro_mask);

    const drv_rw = try tdos.prompt.parseArgs("B: ;-R", 1, set_allowed);
    try std.testing.expectEqual(@as(usize, 0), runSetCore(ctx.ops(), std.testing.allocator, drv_rw.positional[0], drv_rw.flags));
    try std.testing.expectEqual(@as(u16, 0), ctx.ro_mask);
}

test "SET on FAT drive updates ATTR_SYSTEM (0x04) for ;+G and preserves ATTR_DIRECTORY (0x10)" {
    const FatMock = struct {
        attr_seen: [2]u8 = .{ 0x20, 0x10 }, // [0] = FILE.TXT (A), [1] = SUBDIR (D)
        find_idx: usize = 0,

        fn getDrive(_: *anyopaque) u8 {
            return 0;
        }
        fn setDrive(_: *anyopaque, _: u8) u16 {
            return 0;
        }
        fn getUser(_: *anyopaque) u8 {
            return 0;
        }
        fn getLoginMask(_: *anyopaque) u16 {
            return 1;
        }
        fn getRoMask(_: *anyopaque) u16 {
            return 0;
        }
        fn drvWriteProtect(_: *anyopaque) u8 {
            return 0;
        }
        fn drvReset(_: *anyopaque, _: u16) u8 {
            return 0;
        }
        fn probeDrive(_: *anyopaque, _: u8) tdos.fs_cap.DriveCaps {
            return .{ .kind = .fat, .has_fatdir = true, .has_subdirs = true, .has_users = false };
        }
        fn fatdirGetcwd(_: *anyopaque, _: u8, out_path: *[124]u8) tdos.tdos.GetcwdResult {
            out_path[0] = '\\';
            return .{ .al = 0, .is_fat = true };
        }
        fn fatdirChdir(_: *anyopaque, _: u8, _: []const u8) u8 {
            return 0;
        }
        fn fatdirFind(raw: *anyopaque, _: u8, pos: u16, _: u8, _: *const [11]u8, _: u16, out: *tdos.tdos.FatDirEntry) u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (pos >= 2) return 0xFF;
            out.* = .{};
            out.pos = pos + 1;
            out.name11 = if (pos == 0) "FILE    TXT".* else "SUBDIR     ".*;
            out.attr = self.attr_seen[pos];
            return 0;
        }
        fn fatdirAttr(raw: *anyopaque, _: u8, name11: *const [11]u8, set: bool, new_attr: u8, _: ?*tdos.tdos.FatDirEntry) u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!set) return 0xFF;
            if (std.mem.eql(u8, name11, "FILE    TXT")) {
                self.attr_seen[0] = new_attr;
            } else {
                self.attr_seen[1] = new_attr;
            }
            return 0;
        }
        fn cpmSearch(_: *anyopaque, _: u8, _: *const [11]u8, _: *[128]u8) u8 {
            return 0xFF;
        }
        fn setAttrib(_: *anyopaque, _: *[36]u8) u8 {
            return 0xFF;
        }
        fn confirmWildcard(_: *anyopaque, _: bool, _: bool, _: bool) tdos.prompt.ConfirmMode {
            return .all;
        }
        fn askYesNo(_: *anyopaque, _: []const u8) bool {
            return true;
        }
        fn writeStr(_: *anyopaque, _: []const u8) void {}
    };

    var fm: FatMock = .{};
    const ops: Ops = .{
        .ctx = &fm,
        .getDrive = FatMock.getDrive,
        .setDrive = FatMock.setDrive,
        .getUser = FatMock.getUser,
        .getLoginMask = FatMock.getLoginMask,
        .getRoMask = FatMock.getRoMask,
        .drvWriteProtect = FatMock.drvWriteProtect,
        .drvReset = FatMock.drvReset,
        .probeDrive = FatMock.probeDrive,
        .fatdirGetcwd = FatMock.fatdirGetcwd,
        .fatdirChdir = FatMock.fatdirChdir,
        .fatdirFind = FatMock.fatdirFind,
        .fatdirAttr = FatMock.fatdirAttr,
        .cpmSearchFirst = FatMock.cpmSearch,
        .cpmSearchNext = FatMock.cpmSearch,
        .setAttrib = FatMock.setAttrib,
        .confirmWildcard = FatMock.confirmWildcard,
        .askYesNo = FatMock.askYesNo,
        .writeStr = FatMock.writeStr,
    };

    // Set +G +R -A on all entries including directories (+D)
    const p1 = try tdos.prompt.parseArgs("*.* ;+G +R -A +D ;N", 1, set_allowed);
    try std.testing.expectEqual(@as(usize, 0), runSetCore(ops, std.testing.allocator, p1.positional[0], p1.flags));
    // FILE.TXT must get 0x05 (R | G), NOT 0x10 (DIR); SUBDIR must keep 0x10 (DIR) + 0x05 (R | G)!
    try std.testing.expectEqual(@as(u8, 0x05), fm.attr_seen[0]);
    try std.testing.expectEqual(@as(u8, 0x15), fm.attr_seen[1]);
}
