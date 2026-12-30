const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");

const MatchItem = struct {
    name11: [11]u8,
    is_ro: bool,
    is_dir: bool = false,
};

const SpecError = error{
    InvalidDrive,
    InvalidUser,
    InvalidPath,
    InvalidFilename,
};

const ParsedRenameSpec = struct {
    drive: ?u8,
    user: ?u8,
    dir_path: []const u8,
    leaf: []const u8,
};

fn parseDecimalUser(s: []const u8) SpecError!u8 {
    if (s.len == 0) return error.InvalidDrive;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidDrive;
    }
    const val = std.fmt.parseInt(u8, s, 10) catch return error.InvalidUser;
    if (val > 31) return error.InvalidUser;
    return val;
}

fn parseDriveUserPrefix(body: []const u8) SpecError!struct { drive: ?u8, user: ?u8 } {
    if (body.len == 0) return error.InvalidDrive;

    if (body.len == 1 and std.ascii.isAlphabetic(body[0])) {
        const c = std.ascii.toUpper(body[0]);
        if (c < 'A' or c > 'P') return error.InvalidDrive;
        return .{ .drive = c - 'A', .user = null };
    }

    var all_digits = true;
    for (body) |c| {
        if (!std.ascii.isDigit(c)) {
            all_digits = false;
            break;
        }
    }
    if (all_digits) {
        return .{ .drive = null, .user = try parseDecimalUser(body) };
    }

    if (body.len >= 2 and std.ascii.isAlphabetic(body[0])) {
        const c = std.ascii.toUpper(body[0]);
        if (c < 'A' or c > 'P') return error.InvalidDrive;
        const u = try parseDecimalUser(body[1..]);
        return .{ .drive = c - 'A', .user = u };
    }

    if (body.len >= 2 and std.ascii.isAlphabetic(body[body.len - 1])) {
        const c = std.ascii.toUpper(body[body.len - 1]);
        if (c < 'A' or c > 'P') return error.InvalidDrive;
        const u = try parseDecimalUser(body[0 .. body.len - 1]);
        return .{ .drive = c - 'A', .user = u };
    }

    return error.InvalidDrive;
}

pub fn parseRenameSpec(raw_spec: []const u8) SpecError!ParsedRenameSpec {
    const spec = std.mem.trim(u8, raw_spec, " \t\r\n");
    if (spec.len == 0) return error.InvalidFilename;
    if (std.mem.indexOfScalar(u8, spec, '\\') != null) return error.InvalidPath;

    var drive: ?u8 = null;
    var user: ?u8 = null;
    var rest = spec;

    const first_slash = std.mem.indexOfScalar(u8, spec, '/');
    if (std.mem.indexOfScalar(u8, spec, ':')) |colon| {
        if (first_slash == null or colon < first_slash.?) {
            const p = try parseDriveUserPrefix(spec[0..colon]);
            drive = p.drive;
            user = p.user;
            rest = spec[colon + 1 ..];
            if (std.mem.indexOfScalar(u8, rest, ':') != null) {
                return error.InvalidDrive;
            }
        }
    }

    if (std.mem.lastIndexOfScalar(u8, rest, '/')) |slash| {
        const dir_path = if (slash == 0) "/" else rest[0..slash];
        return .{
            .drive = drive,
            .user = user,
            .dir_path = dir_path,
            .leaf = rest[slash + 1 ..],
        };
    }

    return .{
        .drive = drive,
        .user = user,
        .dir_path = "",
        .leaf = rest,
    };
}

fn formatRelName(dir_path: []const u8, name11: *const [11]u8, out: *[128]u8) []const u8 {
    var leaf_buf: [12]u8 = undefined;
    const leaf = tdos.path.formatName83Trimmed(name11, &leaf_buf);
    return tdos.path.joinDirLeaf(dir_path, leaf, out) orelse leaf;
}

fn formatUg5Full(
    user: u8,
    drv: u8,
    dir_path: []const u8,
    name11: *const [11]u8,
    out: *[160]u8,
) []const u8 {
    var rel_buf: [128]u8 = undefined;
    const rel = formatRelName(dir_path, name11, &rel_buf);
    const drv_ch: u8 = 'A' + @as(u8, @intCast(drv & 0x0F));
    return std.fmt.bufPrint(out, "{d}{c}:{s}", .{ user, drv_ch, rel }) catch rel;
}

const Ops = struct {
    ctx: *anyopaque,
    getDrive: *const fn (*anyopaque) u8,
    getUser: *const fn (*anyopaque) u8,
    setUser: *const fn (*anyopaque, u8) void,
    isDriveRo: *const fn (*anyopaque, u8) bool,
    probeUseFatdir: *const fn (*anyopaque, u8, u8) bool,
    fatdirGetcwd: *const fn (*anyopaque, u8, *[124]u8) tdos.tdos.GetcwdResult,
    fatdirChdir: *const fn (*anyopaque, u8, []const u8) u8,
    fatdirFind: *const fn (*anyopaque, u8, u16, u8, *const [11]u8, u16, *tdos.tdos.FatDirEntry) u8,
    fatdirRename: *const fn (*anyopaque, u8, []const u8, []const u8) u8,
    cpmSearchFirst: *const fn (*anyopaque, u8, *const [11]u8, *[128]u8) u8,
    cpmSearchNext: *const fn (*anyopaque, u8, *const [11]u8, *[128]u8) u8,
    cpmRename: *const fn (*anyopaque, u8, *const [11]u8, *const [11]u8) u8,
    confirmWildcard: *const fn (*anyopaque, bool, bool) tdos.prompt.ConfirmMode,
    askEach: *const fn (*anyopaque, []const u8, []const u8) bool,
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

fn chdirScoped(ops: Ops, drv: u8, dir_path: []const u8, saved_cwd_buf: *[124]u8, saved_slash_buf: *[124]u8) !?[]const u8 {
    if (dir_path.len == 0) return null;
    const cwd_info = ops.fatdirGetcwd(ops.ctx, drv, saved_cwd_buf);
    const saved_cwd: []const u8 = if (cwd_info.al == 0)
        tdos.path.translateSlashes(tdos.path.trimNul(saved_cwd_buf), saved_slash_buf)
    else
        "/";
    if (ops.fatdirChdir(ops.ctx, drv, dir_path) != 0) {
        return error.DirectoryNotFound;
    }
    return saved_cwd;
}

fn renameOne(
    ops: Ops,
    drv: u8,
    use_fatdir: bool,
    old_dir: []const u8,
    new_dir: []const u8,
    src11: *const [11]u8,
    dst11: *const [11]u8,
    is_dir: bool,
) bool {
    var src_buf: [12]u8 = undefined;
    var dst_buf: [12]u8 = undefined;
    const src_str = tdos.path.formatName83Trimmed(src11, &src_buf);
    const dst_str = tdos.path.formatName83Trimmed(dst11, &dst_buf);

    if (old_dir.len == 0 and new_dir.len == 0 and !is_dir) {
        if (ops.cpmRename(ops.ctx, drv, src11, dst11) == 0) {
            return true;
        }
        if (!use_fatdir) return false;
    }

    if (!use_fatdir) return false;

    var old_path_buf: [128]u8 = undefined;
    var new_path_buf: [128]u8 = undefined;
    const old_path = tdos.path.joinDirLeaf(old_dir, src_str, &old_path_buf) orelse return false;
    const new_path = tdos.path.joinDirLeaf(new_dir, dst_str, &new_path_buf) orelse return false;
    return ops.fatdirRename(ops.ctx, drv, old_path, new_path) == 0;
}

fn lookupSingleFatdir(
    ops: Ops,
    drv: u8,
    dir_path: []const u8,
    name11: *const [11]u8,
) !?MatchItem {
    var saved_cwd_buf: [124]u8 = @splat(0);
    var saved_slash_buf: [124]u8 = undefined;
    const restore_cwd = try chdirScoped(ops, drv, dir_path, &saved_cwd_buf, &saved_slash_buf);
    defer if (restore_cwd) |cwd| {
        _ = ops.fatdirChdir(ops.ctx, drv, cwd);
    };

    var entry: tdos.tdos.FatDirEntry = .{};
    if (ops.fatdirFind(ops.ctx, drv, 0, 0x10, name11, 0xFFFF, &entry) != 0) {
        return null;
    }
    const is_dir = (entry.attr & 0x10) != 0;
    return .{
        .name11 = entry.name11,
        .is_ro = !is_dir and (entry.attr & 0x01) != 0,
        .is_dir = is_dir,
    };
}

fn lookupSingleCpm(
    ops: Ops,
    drv: u8,
    name11: *const [11]u8,
) ?MatchItem {
    var dma: [128]u8 = @splat(0);
    const al = ops.cpmSearchFirst(ops.ctx, drv, name11, &dma);
    if (al > 3) return null;
    const off = @as(usize, al) * 32;
    const entry = dma[off .. off + 32];
    if (entry[0] == 0xE5) return null;
    var clean11: [11]u8 = undefined;
    for (0..11) |i| clean11[i] = entry[1 + i] & 0x7F;
    return .{
        .name11 = clean11,
        .is_ro = (entry[9] & 0x80) != 0,
        .is_dir = false,
    };
}

fn collectWildcardFatdir(
    ops: Ops,
    alloc: std.mem.Allocator,
    drv: u8,
    dir_path: []const u8,
    pat11: *const [11]u8,
    matches: *std.ArrayList(MatchItem),
) !void {
    var saved_cwd_buf: [124]u8 = @splat(0);
    var saved_slash_buf: [124]u8 = undefined;
    const restore_cwd = try chdirScoped(ops, drv, dir_path, &saved_cwd_buf, &saved_slash_buf);
    defer if (restore_cwd) |cwd| {
        _ = ops.fatdirChdir(ops.ctx, drv, cwd);
    };

    var pos: u16 = 0;
    var entry: tdos.tdos.FatDirEntry = .{};
    while (ops.fatdirFind(ops.ctx, drv, pos, 0x00, pat11, 0xFFFF, &entry) == 0) {
        pos = entry.pos;
        if ((entry.attr & 0x10) != 0) continue;
        try matches.append(alloc, .{
            .name11 = entry.name11,
            .is_ro = (entry.attr & 0x01) != 0,
            .is_dir = false,
        });
    }
}

fn collectWildcardCpm(
    ops: Ops,
    alloc: std.mem.Allocator,
    drv: u8,
    pat11: *const [11]u8,
    matches: *std.ArrayList(MatchItem),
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
                try matches.append(alloc, .{
                    .name11 = name11,
                    .is_ro = (entry[9] & 0x80) != 0,
                    .is_dir = false,
                });
            }
        }
        al = ops.cpmSearchNext(ops.ctx, drv, pat11, &dma);
    }
}

fn collectExistingTargetsFatdir(
    ops: Ops,
    alloc: std.mem.Allocator,
    drv: u8,
    dir_path: []const u8,
    pat11: *const [11]u8,
    existing: *std.AutoHashMapUnmanaged([11]u8, void),
) !void {
    var saved_cwd_buf: [124]u8 = @splat(0);
    var saved_slash_buf: [124]u8 = undefined;
    const restore_cwd = try chdirScoped(ops, drv, dir_path, &saved_cwd_buf, &saved_slash_buf);
    defer if (restore_cwd) |cwd| {
        _ = ops.fatdirChdir(ops.ctx, drv, cwd);
    };

    var pos: u16 = 0;
    var entry: tdos.tdos.FatDirEntry = .{};
    while (ops.fatdirFind(ops.ctx, drv, pos, 0x10, pat11, 0xFFFF, &entry) == 0) {
        pos = entry.pos;
        if (entry.name11[0] == '.') continue;
        try existing.put(alloc, entry.name11, {});
    }
}

fn collectExistingTargetsCpm(
    ops: Ops,
    alloc: std.mem.Allocator,
    drv: u8,
    pat11: *const [11]u8,
    existing: *std.AutoHashMapUnmanaged([11]u8, void),
) !void {
    var dma: [128]u8 = @splat(0);
    var al = ops.cpmSearchFirst(ops.ctx, drv, pat11, &dma);
    while (al <= 3) {
        const off = @as(usize, al) * 32;
        const entry = dma[off .. off + 32];
        if (entry[0] != 0xE5) {
            var name11: [11]u8 = undefined;
            for (0..11) |i| name11[i] = entry[1 + i] & 0x7F;
            try existing.put(alloc, name11, {});
        }
        al = ops.cpmSearchNext(ops.ctx, drv, pat11, &dma);
    }
}

fn runRenameCore(
    ops: Ops,
    alloc: std.mem.Allocator,
    old_spec: []const u8,
    new_spec: []const u8,
    opt_n: bool,
    opt_y: bool,
) usize {
    const old_sp = parseRenameSpec(old_spec) catch |err| {
        switch (err) {
            error.InvalidDrive => ops.writeLine("Invalid drive letter usage"),
            error.InvalidUser => ops.writeLine("Invalid user number usage"),
            error.InvalidPath, error.InvalidFilename => ops.writeLine("Invalid filename 1"),
        }
        return 1;
    };
    const new_sp = parseRenameSpec(new_spec) catch |err| {
        switch (err) {
            error.InvalidDrive => ops.writeLine("Invalid drive letter usage"),
            error.InvalidUser => ops.writeLine("Invalid user number usage"),
            error.InvalidPath, error.InvalidFilename => ops.writeLine("Invalid filename 2"),
        }
        return 1;
    };

    if (old_sp.leaf.len == 0) {
        ops.writeLine("Invalid filename 1");
        return 1;
    }
    if (new_sp.leaf.len == 0) {
        ops.writeLine("Invalid filename 2");
        return 1;
    }

    if (old_sp.drive != null and new_sp.drive != null and old_sp.drive.? != new_sp.drive.?) {
        ops.writeLine("Invalid drive letter usage");
        return 1;
    }
    const cur_drv = ops.getDrive(ops.ctx);
    if (old_sp.drive == null and new_sp.drive != null and new_sp.drive.? != cur_drv) {
        ops.writeLine("Invalid drive letter usage");
        return 1;
    }
    const drv = old_sp.drive orelse new_sp.drive orelse cur_drv;

    const saved_user = ops.getUser(ops.ctx);
    if (old_sp.user != null and new_sp.user != null and old_sp.user.? != new_sp.user.?) {
        ops.writeLine("Invalid user number usage");
        return 1;
    }
    if (old_sp.user == null and new_sp.user != null and new_sp.user.? != saved_user) {
        ops.writeLine("Invalid user number usage");
        return 1;
    }
    const target_user = old_sp.user orelse new_sp.user orelse saved_user;

    const old_fcb = tdos.path.parseFcb(old_sp.leaf) catch {
        ops.writeLine("Invalid filename 1");
        return 1;
    };
    const new_fcb = tdos.path.parseFcb(new_sp.leaf) catch {
        ops.writeLine("Invalid filename 2");
        return 1;
    };
    if (!old_fcb.has_name) {
        ops.writeLine("Invalid filename 1");
        return 1;
    }
    if (!new_fcb.has_name) {
        ops.writeLine("Invalid filename 2");
        return 1;
    }

    if (target_user != saved_user) {
        ops.setUser(ops.ctx, target_user);
    }
    defer if (target_user != saved_user) {
        ops.setUser(ops.ctx, saved_user);
    };

    const use_fatdir = ops.probeUseFatdir(ops.ctx, drv, target_user);
    if ((old_sp.dir_path.len > 0 or new_sp.dir_path.len > 0) and !use_fatdir) {
        ops.writeLine("No directories on this drive");
        return 1;
    }

    if (ops.isDriveRo(ops.ctx, drv)) {
        ops.writeLine("Destination drive read only");
        return 1;
    }

    const same_dir = std.mem.eql(u8, old_sp.dir_path, new_sp.dir_path);

    if (!old_fcb.has_wild) {
        const src_match = if (use_fatdir)
            (lookupSingleFatdir(ops, drv, old_sp.dir_path, old_fcb.fcb[1..12]) catch {
                ops.writeLine("Directory not found");
                return 1;
            })
        else
            lookupSingleCpm(ops, drv, old_fcb.fcb[1..12]);

        const src_info = src_match orelse {
            ops.writeLine("File not found");
            return 1;
        };

        const dst11 = tdos.path.expandWildTarget(&src_info.name11, new_fcb.fcb[1..12]);
        var src_name_buf: [128]u8 = undefined;
        var dst_name_buf: [128]u8 = undefined;
        const src_name = formatRelName(old_sp.dir_path, &src_info.name11, &src_name_buf);
        const dst_name = formatRelName(new_sp.dir_path, &dst11, &dst_name_buf);

        if (same_dir and std.mem.eql(u8, &src_info.name11, &dst11)) {
            ops.writeFmt("{s} rename to same filename\r\n", .{src_name});
            return 1;
        }
        if (src_info.is_ro) {
            ops.writeFmt("{s} read only\r\n", .{src_name});
            return 1;
        }

        const dst_exists = if (use_fatdir)
            (lookupSingleFatdir(ops, drv, new_sp.dir_path, &dst11) catch {
                ops.writeLine("Directory not found");
                return 1;
            }) != null
        else
            lookupSingleCpm(ops, drv, &dst11) != null;

        if (dst_exists) {
            ops.writeFmt("{s} already exists\r\n", .{dst_name});
            return 1;
        }

        if (opt_y and !ops.askEach(ops.ctx, src_name, dst_name)) {
            return 0;
        }

        if (!renameOne(ops, drv, use_fatdir, old_sp.dir_path, new_sp.dir_path, &src_info.name11, &dst11, src_info.is_dir)) {
            if (ops.isDriveRo(ops.ctx, drv)) {
                ops.writeLine("Destination drive read only");
            } else {
                ops.writeFmt("{s} rename failed\r\n", .{src_name});
            }
            return 1;
        }

        var src_disp_buf: [160]u8 = undefined;
        var dst_disp_buf: [160]u8 = undefined;
        const src_disp = formatUg5Full(target_user, drv, old_sp.dir_path, &src_info.name11, &src_disp_buf);
        const dst_disp = formatUg5Full(target_user, drv, new_sp.dir_path, &dst11, &dst_disp_buf);
        ops.writeFmt(" {s} renamed {s}\r\n", .{ src_disp, dst_disp });
        return 0;
    }

    var matches: std.ArrayList(MatchItem) = .empty;
    defer matches.deinit(alloc);

    if (use_fatdir) {
        collectWildcardFatdir(ops, alloc, drv, old_sp.dir_path, old_fcb.fcb[1..12], &matches) catch |err| switch (err) {
            error.DirectoryNotFound => {
                ops.writeLine("Directory not found");
                return 1;
            },
            error.OutOfMemory => {
                ops.writeLine("Insufficient memory");
                return 1;
            },
        };
    } else {
        collectWildcardCpm(ops, alloc, drv, old_fcb.fcb[1..12], &matches) catch {
            ops.writeLine("Insufficient memory");
            return 1;
        };
    }

    if (matches.items.len == 0) {
        ops.writeLine("File not found");
        return 1;
    }

    const mode = ops.confirmWildcard(ops.ctx, opt_n, opt_y);

    var existing_dst: std.AutoHashMapUnmanaged([11]u8, void) = .empty;
    defer existing_dst.deinit(alloc);

    if (use_fatdir) {
        collectExistingTargetsFatdir(ops, alloc, drv, new_sp.dir_path, new_fcb.fcb[1..12], &existing_dst) catch |err| switch (err) {
            error.DirectoryNotFound => {
                ops.writeLine("Directory not found");
                return 1;
            },
            error.OutOfMemory => {
                ops.writeLine("Insufficient memory");
                return 1;
            },
        };
    } else {
        collectExistingTargetsCpm(ops, alloc, drv, new_fcb.fcb[1..12], &existing_dst) catch {
            ops.writeLine("Insufficient memory");
            return 1;
        };
    }

    var any_ok = false;
    for (matches.items) |*item| {
        const dst11 = tdos.path.expandWildTarget(&item.name11, new_fcb.fcb[1..12]);
        var src_name_buf: [128]u8 = undefined;
        var dst_name_buf: [128]u8 = undefined;
        const src_name = formatRelName(old_sp.dir_path, &item.name11, &src_name_buf);
        const dst_name = formatRelName(new_sp.dir_path, &dst11, &dst_name_buf);

        if (same_dir and std.mem.eql(u8, &item.name11, &dst11)) {
            ops.writeFmt("{s} rename to same filename\r\n", .{src_name});
            continue;
        }
        if (item.is_ro) {
            ops.writeFmt("{s} read only\r\n", .{src_name});
            continue;
        }
        if (existing_dst.contains(dst11)) {
            ops.writeFmt("{s} already exists\r\n", .{dst_name});
            continue;
        }
        if (mode == .ask_each and !ops.askEach(ops.ctx, src_name, dst_name)) {
            continue;
        }

        if (renameOne(ops, drv, use_fatdir, old_sp.dir_path, new_sp.dir_path, &item.name11, &dst11, item.is_dir)) {
            if (same_dir) {
                _ = existing_dst.remove(item.name11);
            }
            existing_dst.put(alloc, dst11, {}) catch {
                ops.writeLine("Insufficient memory");
                return 1;
            };
            var src_disp_buf: [160]u8 = undefined;
            var dst_disp_buf: [160]u8 = undefined;
            const src_disp = formatUg5Full(target_user, drv, old_sp.dir_path, &item.name11, &src_disp_buf);
            const dst_disp = formatUg5Full(target_user, drv, new_sp.dir_path, &dst11, &dst_disp_buf);
            ops.writeFmt(" {s} renamed {s}\r\n", .{ src_disp, dst_disp });
            any_ok = true;
        } else if (ops.isDriveRo(ops.ctx, drv)) {
            ops.writeLine("Destination drive read only");
            return 1;
        } else {
            ops.writeFmt("{s} rename failed\r\n", .{src_name});
        }
    }

    return if (any_ok) 0 else 1;
}

// --- Target runtime bindings (`tpaHeapSlice` + `tdos` syscalls) ---

extern var __bss_end: u8;

inline fn currentSp() usize {
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("mov %%rsp, %[sp]"
            : [sp] "=r" (-> usize),
        ),
        .riscv32, .riscv64 => asm volatile ("mv %[sp], sp"
            : [sp] "=r" (-> usize),
        ),
        else => @compileError("unsupported architecture"),
    };
}

fn tpaHeapSlice() []u8 {
    const stack_guard: usize = 64 * 1024;
    const start = std.mem.alignForward(usize, @intFromPtr(&__bss_end), 16);
    const sp = currentSp();
    if (sp <= stack_guard) return &.{};
    const limit = std.mem.alignBackward(usize, sp - stack_guard, 16);
    if (limit <= start) return &.{};
    return @as([*]u8, @ptrFromInt(start))[0 .. limit - start];
}

const RealCtx = struct {
    srch_fcb: [36]u8 = @splat(0),
};

fn realGetDrive(_: *anyopaque) u8 {
    return tdos.sys.drvGet();
}

fn realGetUser(_: *anyopaque) u8 {
    return @truncate(tdos.sys.fUserNum(0xFF));
}

fn realSetUser(_: *anyopaque, u: u8) void {
    _ = tdos.sys.fUserNum(u);
}

fn realIsDriveRo(_: *anyopaque, drv: u8) bool {
    return (tdos.sys.drvRoVec() & (@as(u16, 1) << @intCast(drv & 0x0F))) != 0;
}

fn realProbeUseFatdir(_: *anyopaque, drv: u8, user: u8) bool {
    const caps = tdos.fs_cap.probeDrive(drv);
    return caps.has_fatdir and (user == 0 or caps.kind == .fat);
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

fn realFatdirRename(_: *anyopaque, drv: u8, old_path: []const u8, new_path: []const u8) u8 {
    return tdos.tdos.fatdirRename(drv, old_path, new_path);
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

fn realCpmRename(_: *anyopaque, drv: u8, src11: *const [11]u8, dst11: *const [11]u8) u8 {
    var ren_fcb: [36]u8 = @splat(0);
    ren_fcb[0] = (drv & 0x0F) + 1;
    @memcpy(ren_fcb[1..12], src11);
    @memcpy(ren_fcb[17..28], dst11);
    return tdos.sys.fRename(&ren_fcb);
}

fn realConfirmWildcard(_: *anyopaque, opt_n: bool, opt_y: bool) tdos.prompt.ConfirmMode {
    return tdos.prompt.confirmWildcardMode(true, opt_n, opt_y);
}

fn realAskEach(_: *anyopaque, src_str: []const u8, dst_str: []const u8) bool {
    var pbuf: [64]u8 = undefined;
    const p = std.fmt.bufPrint(&pbuf, "{s} to {s} Ok to rename (y/n)? ", .{ src_str, dst_str }) catch
        "Ok to rename (y/n)? ";
    return tdos.io.promptYesNo(p);
}

fn realWriteStr(_: *anyopaque, s: []const u8) void {
    tdos.io.writeStr(s);
}

fn runRename(old_spec: []const u8, new_spec: []const u8, opt_n: bool, opt_y: bool) usize {
    var ctx: RealCtx = .{};
    const ops: Ops = .{
        .ctx = &ctx,
        .getDrive = realGetDrive,
        .getUser = realGetUser,
        .setUser = realSetUser,
        .isDriveRo = realIsDriveRo,
        .probeUseFatdir = realProbeUseFatdir,
        .fatdirGetcwd = realFatdirGetcwd,
        .fatdirChdir = realFatdirChdir,
        .fatdirFind = realFatdirFind,
        .fatdirRename = realFatdirRename,
        .cpmSearchFirst = realCpmSearchFirst,
        .cpmSearchNext = realCpmSearchNext,
        .cpmRename = realCpmRename,
        .confirmWildcard = realConfirmWildcard,
        .askEach = realAskEach,
        .writeStr = realWriteStr,
    };

    var fba = std.heap.FixedBufferAllocator.init(tpaHeapSlice());
    return runRenameCore(ops, fba.allocator(), old_spec, new_spec, opt_n, opt_y);
}

fn runMain() usize {
    var tail_buf: [127]u8 = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed_args = tdos.prompt.parseConfirmArgs(tail, 2) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.writeLine("Usage: RENAME [d:][path/]oldname [path/]newname {;N|;Y}"),
            error.InvalidOption => tdos.io.writeLine("Invalid option"),
            error.ConflictingOptions => tdos.io.writeLine("Conflicting options"),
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
        tdos.io.writeLine("Usage: RENAME [d:][path/]oldname [path/]newname {;N|;Y}");
        return 1;
    }

    var line_buf: [130]u8 = undefined;
    while (tdos.prompt.readInteractiveSpec(&line_buf)) |line| {
        const line_args = tdos.prompt.parseConfirmArgs(line, 2) catch |err| {
            switch (err) {
                error.TooManyArgs => tdos.io.writeLine("Usage: [d:][path/]oldname [path/]newname {;N|;Y}"),
                error.InvalidOption => tdos.io.writeLine("Invalid option"),
                error.ConflictingOptions => tdos.io.writeLine("Conflicting options"),
            }
            continue;
        };
        if (line_args.count != 2) {
            tdos.io.writeLine("Usage: [d:][path/]oldname [path/]newname {;N|;Y}");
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

const MockFile = struct {
    drv: u8,
    user: u8,
    dir: []const u8,
    name11: [11]u8,
    is_ro: bool = false,
    is_dir: bool = false,
    extents: u8 = 1,
};

const MockCtx = struct {
    alloc: std.mem.Allocator,
    cur_drv: u8 = 0,
    cur_user: u8 = 0,
    ro_mask: u16 = 0,
    use_fatdir: bool = true,
    cwd: []const u8 = "",
    files: std.ArrayList(MockFile) = .empty,
    search_items: std.ArrayList(MockFile) = .empty,
    search_idx: usize = 0,
    out: std.ArrayList(u8) = .empty,

    fn deinit(self: *MockCtx) void {
        self.files.deinit(self.alloc);
        self.search_items.deinit(self.alloc);
        self.out.deinit(self.alloc);
    }

    fn clearOut(self: *MockCtx) void {
        self.out.clearRetainingCapacity();
    }

    fn addFile(self: *MockCtx, drv: u8, user: u8, dir: []const u8, name: []const u8, is_ro: bool, extents: u8) !void {
        const parsed = try tdos.path.parseFcb(name);
        try self.files.append(self.alloc, .{
            .drv = drv,
            .user = user,
            .dir = dir,
            .name11 = parsed.fcb[1..12].*,
            .is_ro = is_ro,
            .extents = extents,
        });
    }

    fn countExt(self: *const MockCtx, drv: u8, dir: []const u8, ext3: *const [3]u8) usize {
        var n: usize = 0;
        for (self.files.items) |f| {
            if (f.drv == drv and std.mem.eql(u8, f.dir, dir) and std.mem.eql(u8, f.name11[8..11], ext3)) {
                n += 1;
            }
        }
        return n;
    }

    fn ops(self: *MockCtx) Ops {
        return .{
            .ctx = self,
            .getDrive = mockGetDrive,
            .getUser = mockGetUser,
            .setUser = mockSetUser,
            .isDriveRo = mockIsDriveRo,
            .probeUseFatdir = mockProbeUseFatdir,
            .fatdirGetcwd = mockFatdirGetcwd,
            .fatdirChdir = mockFatdirChdir,
            .fatdirFind = mockFatdirFind,
            .fatdirRename = mockFatdirRename,
            .cpmSearchFirst = mockCpmSearchFirst,
            .cpmSearchNext = mockCpmSearchNext,
            .cpmRename = mockCpmRename,
            .confirmWildcard = mockConfirmWildcard,
            .askEach = mockAskEach,
            .writeStr = mockWriteStr,
        };
    }
};

fn mockGetDrive(raw: *anyopaque) u8 {
    const c: *MockCtx = @ptrCast(@alignCast(raw));
    return c.cur_drv;
}
fn mockGetUser(raw: *anyopaque) u8 {
    const c: *MockCtx = @ptrCast(@alignCast(raw));
    return c.cur_user;
}
fn mockSetUser(raw: *anyopaque, u: u8) void {
    const c: *MockCtx = @ptrCast(@alignCast(raw));
    c.cur_user = u;
}
fn mockIsDriveRo(raw: *anyopaque, drv: u8) bool {
    const c: *MockCtx = @ptrCast(@alignCast(raw));
    return (c.ro_mask & (@as(u16, 1) << @intCast(drv))) != 0;
}
fn mockProbeUseFatdir(raw: *anyopaque, _: u8, user: u8) bool {
    const c: *MockCtx = @ptrCast(@alignCast(raw));
    return c.use_fatdir and user == 0;
}
fn mockFatdirGetcwd(raw: *anyopaque, _: u8, out_path: *[124]u8) tdos.tdos.GetcwdResult {
    const c: *MockCtx = @ptrCast(@alignCast(raw));
    @memset(out_path, 0);
    if (c.cwd.len == 0) {
        out_path[0] = '\\';
    } else {
        out_path[0] = '\\';
        @memcpy(out_path[1 .. 1 + c.cwd.len], c.cwd);
    }
    return .{ .al = 0, .is_fat = false };
}
fn mockFatdirChdir(raw: *anyopaque, _: u8, path: []const u8) u8 {
    const c: *MockCtx = @ptrCast(@alignCast(raw));
    if (std.mem.eql(u8, path, "/")) {
        c.cwd = "";
        return 0;
    }
    c.cwd = std.mem.trimStart(u8, path, "/");
    return 0;
}
fn mockFatdirFind(raw: *anyopaque, drv: u8, pos: u16, sattr: u8, pat11: *const [11]u8, _: u16, out: *tdos.tdos.FatDirEntry) u8 {
    const c: *MockCtx = @ptrCast(@alignCast(raw));
    var sorted = std.ArrayList(MockFile).empty;
    defer sorted.deinit(c.alloc);
    for (c.files.items) |f| {
        if (f.drv == drv and f.user == c.cur_user and std.mem.eql(u8, f.dir, c.cwd)) {
            sorted.append(c.alloc, f) catch return 0xFF;
        }
    }
    std.mem.sort(MockFile, sorted.items, {}, struct {
        fn lt(_: void, a: MockFile, b: MockFile) bool {
            return std.mem.order(u8, &a.name11, &b.name11) == .lt;
        }
    }.lt);

    var idx: usize = pos;
    while (idx < sorted.items.len) : (idx += 1) {
        const f = sorted.items[idx];
        if (f.is_dir and (sattr & 0x10) == 0) continue;
        if (!tdos.path.matchName11(&f.name11, pat11)) continue;
        out.* = .{
            .pos = @intCast(idx + 1),
            .name11 = f.name11,
            .attr = (if (f.is_ro) @as(u8, 0x01) else 0) | (if (f.is_dir) @as(u8, 0x10) else 0),
        };
        return 0;
    }
    return 0xFF;
}
fn mockFatdirRename(raw: *anyopaque, drv: u8, old_path: []const u8, new_path: []const u8) u8 {
    const c: *MockCtx = @ptrCast(@alignCast(raw));
    if (mockIsDriveRo(raw, drv)) return 5;
    const osp = parseRenameSpec(old_path) catch return 3;
    const nsp = parseRenameSpec(new_path) catch return 3;
    const ofcb = tdos.path.parseFcb(osp.leaf) catch return 3;
    const nfcb = tdos.path.parseFcb(nsp.leaf) catch return 3;
    const odir = if (osp.dir_path.len > 0) osp.dir_path else c.cwd;
    const ndir = if (nsp.dir_path.len > 0) nsp.dir_path else c.cwd;
    for (c.files.items) |*f| {
        if (f.drv == drv and f.user == c.cur_user and std.mem.eql(u8, f.dir, odir) and std.mem.eql(u8, &f.name11, ofcb.fcb[1..12])) {
            f.dir = ndir;
            f.name11 = nfcb.fcb[1..12].*;
            return 0;
        }
    }
    return 2;
}
fn mockCpmSearchFirst(raw: *anyopaque, drv: u8, pat11: *const [11]u8, dma: *[128]u8) u8 {
    const c: *MockCtx = @ptrCast(@alignCast(raw));
    c.search_items.clearRetainingCapacity();
    c.search_idx = 0;
    for (c.files.items) |f| {
        if (f.drv == drv and f.user == c.cur_user and std.mem.eql(u8, f.dir, c.cwd) and tdos.path.matchName11(&f.name11, pat11)) {
            var e: u8 = 0;
            while (e < f.extents) : (e += 1) {
                c.search_items.append(c.alloc, f) catch return 0xFF;
            }
        }
    }
    return mockCpmSearchNext(raw, drv, pat11, dma);
}
fn mockCpmSearchNext(raw: *anyopaque, _: u8, _: *const [11]u8, dma: *[128]u8) u8 {
    const c: *MockCtx = @ptrCast(@alignCast(raw));
    if (c.search_idx >= c.search_items.items.len) return 0xFF;
    const f = c.search_items.items[c.search_idx];
    const slot: u8 = @intCast(c.search_idx & 3);
    c.search_idx += 1;
    @memset(dma, 0xE5);
    const off = @as(usize, slot) * 32;
    dma[off] = c.cur_user;
    @memcpy(dma[off + 1 .. off + 12], &f.name11);
    if (f.is_ro) dma[off + 9] |= 0x80;
    return slot;
}
fn mockCpmRename(raw: *anyopaque, drv: u8, src11: *const [11]u8, dst11: *const [11]u8) u8 {
    const c: *MockCtx = @ptrCast(@alignCast(raw));
    if (mockIsDriveRo(raw, drv)) return 0xFF;
    for (c.files.items) |*f| {
        if (f.drv == drv and f.user == c.cur_user and std.mem.eql(u8, f.dir, c.cwd) and std.mem.eql(u8, &f.name11, src11)) {
            if (f.is_ro) return 0xFF;
            f.name11 = dst11.*;
            return 0;
        }
    }
    return 0xFF;
}
fn mockConfirmWildcard(_: *anyopaque, opt_n: bool, opt_y: bool) tdos.prompt.ConfirmMode {
    if (opt_y) return .ask_each;
    if (opt_n) return .all;
    return .all;
}
fn mockAskEach(_: *anyopaque, _: []const u8, _: []const u8) bool {
    return true;
}
fn mockWriteStr(raw: *anyopaque, s: []const u8) void {
    const c: *MockCtx = @ptrCast(@alignCast(raw));
    c.out.appendSlice(c.alloc, s) catch {};
}

test "parseRenameSpec handles drive, user, dir, and errors" {
    const s1 = try parseRenameSpec("3B:/SUB/FOO.TXT");
    try std.testing.expectEqual(@as(?u8, 1), s1.drive);
    try std.testing.expectEqual(@as(?u8, 3), s1.user);
    try std.testing.expectEqualStrings("/SUB", s1.dir_path);
    try std.testing.expectEqualStrings("FOO.TXT", s1.leaf);

    const s2 = try parseRenameSpec("A12:BAR.DAT");
    try std.testing.expectEqual(@as(?u8, 0), s2.drive);
    try std.testing.expectEqual(@as(?u8, 12), s2.user);
    try std.testing.expectEqualStrings("BAR.DAT", s2.leaf);

    const s3 = try parseRenameSpec("5:BAZ.TMP");
    try std.testing.expectEqual(@as(?u8, null), s3.drive);
    try std.testing.expectEqual(@as(?u8, 5), s3.user);

    try std.testing.expectError(error.InvalidDrive, parseRenameSpec("Q:FOO"));
    try std.testing.expectError(error.InvalidUser, parseRenameSpec("32:FOO"));
    try std.testing.expectError(error.InvalidUser, parseRenameSpec("A32:FOO"));
    try std.testing.expectError(error.InvalidPath, parseRenameSpec("A\\B.TXT"));
}

test "RENAME UG5 messages: success, same-name, read-only, existing target, R/O drive, missing" {
    var mock: MockCtx = .{ .alloc = std.testing.allocator };
    defer mock.deinit();
    try mock.addFile(0, 0, "", "ONE.TXT", false, 1);
    try mock.addFile(0, 0, "", "RO.TXT", true, 1);
    try mock.addFile(0, 0, "", "EXIST.TXT", false, 1);
    try mock.addFile(1, 0, "", "RODRV.TXT", false, 1);
    mock.ro_mask = 0b10; // B: read-only

    const ops = mock.ops();

    // Missing source
    mock.clearOut();
    try std.testing.expectEqual(@as(usize, 1), runRenameCore(ops, std.testing.allocator, "NOPE.TXT", "TWO.TXT", false, false));
    try std.testing.expectEqualStrings("File not found\r\n", mock.out.items);

    // Same name
    mock.clearOut();
    try std.testing.expectEqual(@as(usize, 1), runRenameCore(ops, std.testing.allocator, "ONE.TXT", "ONE.TXT", false, false));
    try std.testing.expectEqualStrings("ONE.TXT rename to same filename\r\n", mock.out.items);

    // Read-only file
    mock.clearOut();
    try std.testing.expectEqual(@as(usize, 1), runRenameCore(ops, std.testing.allocator, "RO.TXT", "RW.TXT", false, false));
    try std.testing.expectEqualStrings("RO.TXT read only\r\n", mock.out.items);

    // Existing target
    mock.clearOut();
    try std.testing.expectEqual(@as(usize, 1), runRenameCore(ops, std.testing.allocator, "ONE.TXT", "EXIST.TXT", false, false));
    try std.testing.expectEqualStrings("EXIST.TXT already exists\r\n", mock.out.items);

    // Read-only destination drive
    mock.clearOut();
    try std.testing.expectEqual(@as(usize, 1), runRenameCore(ops, std.testing.allocator, "B:RODRV.TXT", "NEW.TXT", false, false));
    try std.testing.expectEqualStrings("Destination drive read only\r\n", mock.out.items);

    // Normal rename -> UG5 format
    mock.clearOut();
    try std.testing.expectEqual(@as(usize, 0), runRenameCore(ops, std.testing.allocator, "ONE.TXT", "REN.TXT", false, false));
    try std.testing.expectEqualStrings(" 0A:ONE.TXT renamed 0A:REN.TXT\r\n", mock.out.items);

    // Invalid drive / user / filenames
    mock.clearOut();
    try std.testing.expectEqual(@as(usize, 1), runRenameCore(ops, std.testing.allocator, "A:REN.TXT", "B:TWO.TXT", false, false));
    try std.testing.expectEqualStrings("Invalid drive letter usage\r\n", mock.out.items);

    mock.clearOut();
    try std.testing.expectEqual(@as(usize, 1), runRenameCore(ops, std.testing.allocator, "32:REN.TXT", "TWO.TXT", false, false));
    try std.testing.expectEqualStrings("Invalid user number usage\r\n", mock.out.items);

    mock.clearOut();
    try std.testing.expectEqual(@as(usize, 1), runRenameCore(ops, std.testing.allocator, "NEW.TXT=OLD.TXT", "X.TXT", false, false));
    try std.testing.expectEqualStrings("Invalid filename 1\r\n", mock.out.items);
}

test "RENAME wildcard handles >512 files without cap on FATDIR and CP/M and avoids self-loop" {
    // 1. FATDIR mode: 650 files *.TMP -> *.REN (sort order shifts earlier: REN < TMP!)
    {
        var mock: MockCtx = .{ .alloc = std.testing.allocator, .use_fatdir = true };
        defer mock.deinit();
        for (0..650) |i| {
            var nb: [16]u8 = undefined;
            const fname = std.fmt.bufPrint(&nb, "F{d:0>3}.TMP", .{i}) catch unreachable;
            try mock.addFile(0, 0, "", fname, false, 1);
        }
        try std.testing.expectEqual(@as(usize, 0), runRenameCore(mock.ops(), std.testing.allocator, "*.TMP", "*.REN", true, false));
        try std.testing.expectEqual(@as(usize, 0), mock.countExt(0, "", "TMP"));
        try std.testing.expectEqual(@as(usize, 650), mock.countExt(0, "", "REN"));
    }

    // 2. CP/M mode: 650 multi-extent files *.TMP -> *.REN
    {
        var mock: MockCtx = .{ .alloc = std.testing.allocator, .use_fatdir = false };
        defer mock.deinit();
        for (0..650) |i| {
            var nb: [16]u8 = undefined;
            const fname = std.fmt.bufPrint(&nb, "C{d:0>3}.TMP", .{i}) catch unreachable;
            try mock.addFile(0, 0, "", fname, false, 3);
        }
        try std.testing.expectEqual(@as(usize, 0), runRenameCore(mock.ops(), std.testing.allocator, "*.TMP", "*.REN", true, false));
        try std.testing.expectEqual(@as(usize, 0), mock.countExt(0, "", "TMP"));
        try std.testing.expectEqual(@as(usize, 650), mock.countExt(0, "", "REN"));
    }

    // 3. Target matching source pattern (A*.TXT -> AB*.TXT) does not infinite-loop
    {
        var mock: MockCtx = .{ .alloc = std.testing.allocator, .use_fatdir = false };
        defer mock.deinit();
        try mock.addFile(0, 0, "", "A11.TXT", false, 1);
        try mock.addFile(0, 0, "", "A22.TXT", false, 1);
        try std.testing.expectEqual(@as(usize, 0), runRenameCore(mock.ops(), std.testing.allocator, "A*.TXT", "AB*.TXT", true, false));
        try std.testing.expect(std.mem.indexOf(u8, mock.out.items, " 0A:A11.TXT renamed 0A:AB1.TXT") != null);
        try std.testing.expect(std.mem.indexOf(u8, mock.out.items, " 0A:A22.TXT renamed 0A:AB2.TXT") != null);
    }

    // 4. Wildcard same-name (*.TMP -> *.TMP) reports same filename and fails
    {
        var mock: MockCtx = .{ .alloc = std.testing.allocator, .use_fatdir = true };
        defer mock.deinit();
        try mock.addFile(0, 0, "", "X1.TMP", false, 1);
        try std.testing.expectEqual(@as(usize, 1), runRenameCore(mock.ops(), std.testing.allocator, "*.TMP", "*.TMP", true, false));
        try std.testing.expectEqualStrings("X1.TMP rename to same filename\r\n", mock.out.items);
    }
}
