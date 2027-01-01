const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");

const CopyItem = struct {
    name11: [11]u8,
    is_fifo: bool,
    is_archived: bool,
    is_ro: bool,
};

const ResolvedSpec = struct {
    user: u8,
    drv: u8,
    use_fatdir: bool,
    is_fat: bool,
    abs_dir: [124]u8,
    abs_dir_len: usize,
    pat11: [11]u8,
    has_wild: bool,
};

const Ops = struct {
    ctx: *anyopaque,
    getDrive: *const fn (*anyopaque) u8,
    getUser: *const fn (*anyopaque) u8,
    setUser: *const fn (*anyopaque, u8) void,
    getLoginMask: *const fn (*anyopaque) u16,
    getRoMask: *const fn (*anyopaque) u16,
    probeDrive: *const fn (*anyopaque, u8) tdos.fs_cap.DriveCaps,
    fatdirGetcwd: *const fn (*anyopaque, u8, *[124]u8) tdos.tdos.GetcwdResult,
    fatdirChdir: *const fn (*anyopaque, u8, []const u8) u8,
    fatdirFind: *const fn (*anyopaque, u8, u16, u8, *const [11]u8, u16, *tdos.tdos.FatDirEntry) u8,
    fatdirAttr: *const fn (*anyopaque, u8, *const [11]u8, bool, u8, ?*tdos.tdos.FatDirEntry) u8,
    cpmSearchFirst: *const fn (*anyopaque, u8, *const [11]u8, *[128]u8) u8,
    cpmSearchNext: *const fn (*anyopaque, u8, *const [11]u8, *[128]u8) u8,
    openLen: *const fn (*anyopaque, *[36]u8) u16,
    openCpm: *const fn (*anyopaque, *[36]u8) u8,
    makeLen: *const fn (*anyopaque, *[36]u8) u16,
    makeCpm: *const fn (*anyopaque, *[36]u8) u8,
    setLen: *const fn (*anyopaque, *[36]u8) u16,
    readSeq: *const fn (*anyopaque, *[36]u8, *[128]u8) u8,
    writeSeq: *const fn (*anyopaque, *[36]u8, *const [128]u8) u8,
    closeFile: *const fn (*anyopaque, *[36]u8) u8,
    deleteFile: *const fn (*anyopaque, *[36]u8) u8,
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

fn ensureUser(ops: Ops, cur_user: *u8, target: u8) void {
    if (cur_user.* != target) {
        ops.setUser(ops.ctx, target);
        cur_user.* = target;
    }
}

fn captureCwd(ops: Ops, drv: u8, out_abs: *[124]u8) []const u8 {
    var raw_buf: [124]u8 = @splat(0);
    const info = ops.fatdirGetcwd(ops.ctx, drv, &raw_buf);
    if (info.al == 0) {
        const raw = tdos.path.trimNul(&raw_buf);
        return tdos.path.translateSlashes(raw, out_abs);
    }
    out_abs[0] = '/';
    return out_abs[0..1];
}

fn formatFilePrefix(user: u8, drv: u8, dir_disp: []const u8, name11: *const [11]u8, out: *[160]u8) []const u8 {
    var nb: [12]u8 = undefined;
    const name_str = tdos.path.formatName83Trimmed(name11, &nb);
    const drv_ch: u8 = 'A' + @as(u8, @intCast(drv & 0x0F));
    if (dir_disp.len > 1) {
        return std.fmt.bufPrint(out, "{d}{c}:{s}/{s}", .{ user, drv_ch, dir_disp[1..], name_str }) catch name_str;
    }
    return std.fmt.bufPrint(out, "{d}{c}:{s}", .{ user, drv_ch, name_str }) catch name_str;
}

fn resolveSpec(ops: Ops, raw_spec: []const u8, is_src: bool, orig_user: u8, cur_user: *u8) ?ResolvedSpec {
    const sp = tdos.path.splitUserDriveDirAndLeaf(raw_spec) catch |err| {
        switch (err) {
            error.InvalidDrive => ops.writeLine("Invalid drive"),
            error.InvalidUser => ops.writeLine("Invalid user number"),
            error.InvalidPath, error.InvalidFilename => {
                ops.writeLine(if (is_src) "Invalid filename 1" else "Invalid filename 2");
            },
        }
        return null;
    };

    const drv = sp.drive orelse ops.getDrive(ops.ctx);
    const login_mask = ops.getLoginMask(ops.ctx);
    if ((login_mask & (@as(u16, 1) << @intCast(drv & 0x0F))) == 0) {
        ops.writeLine("Invalid drive");
        return null;
    }

    const spec_user = sp.user orelse orig_user;
    ensureUser(ops, cur_user, spec_user);
    if (ops.getUser(ops.ctx) != spec_user) {
        // Only privileged users can do that. Never go on with the wrong files.
        cur_user.* = orig_user;
        ops.writeLine("Invalid user number");
        return null;
    }

    const caps = ops.probeDrive(ops.ctx, drv);
    const use_fatdir = caps.has_fatdir and (spec_user == 0 or caps.kind == .fat);

    if (sp.dir_path.len > 0 and !use_fatdir) {
        ops.writeLine(if (is_src) "Invalid filename 1" else "Invalid filename 2");
        return null;
    }

    var orig_abs: [124]u8 = @splat(0);
    var orig_len: usize = 0;
    var cwd_changed = false;
    if (use_fatdir) {
        orig_len = captureCwd(ops, drv, &orig_abs).len;
        if (sp.dir_path.len > 0) {
            if (ops.fatdirChdir(ops.ctx, drv, sp.dir_path) != 0) {
                ops.writeLine("Directory not found");
                return null;
            }
            cwd_changed = true;
        }
    }
    defer if (cwd_changed) {
        ensureUser(ops, cur_user, spec_user);
        _ = ops.fatdirChdir(ops.ctx, drv, orig_abs[0..orig_len]);
    };

    var pat11: [11]u8 = @splat('?');
    var has_wild = true;

    if (sp.leaf.len > 0) {
        const could_be_dir = use_fatdir and std.mem.indexOfAny(u8, sp.leaf, "*?.") == null;
        if (!is_src and could_be_dir and ops.fatdirChdir(ops.ctx, drv, sp.leaf) == 0) {
            cwd_changed = true;
        } else {
            const parsed = tdos.path.parseFcb(sp.leaf) catch {
                ops.writeLine(if (is_src) "Invalid filename 1" else "Invalid filename 2");
                return null;
            };
            if (parsed.has_name) {
                pat11 = parsed.fcb[1..12].*;
                has_wild = parsed.has_wild;
            }
        }
    }

    var out: ResolvedSpec = .{
        .user = spec_user,
        .drv = drv,
        .use_fatdir = use_fatdir,
        .is_fat = caps.kind == .fat,
        .abs_dir = @splat(0),
        .abs_dir_len = 1,
        .pat11 = pat11,
        .has_wild = has_wild,
    };
    out.abs_dir[0] = '/';
    if (use_fatdir) {
        out.abs_dir_len = captureCwd(ops, drv, &out.abs_dir).len;
    }
    return out;
}

fn collectMatches(
    ops: Ops,
    alloc: std.mem.Allocator,
    spec: *const ResolvedSpec,
    cur_user: *u8,
    matches: *std.ArrayList(CopyItem),
) !void {
    ensureUser(ops, cur_user, spec.user);
    if (spec.use_fatdir) {
        _ = ops.fatdirChdir(ops.ctx, spec.drv, spec.abs_dir[0..spec.abs_dir_len]);
    }

    var seen: std.AutoHashMapUnmanaged([11]u8, void) = .empty;
    defer seen.deinit(alloc);

    var dma: [128]u8 = @splat(0);
    var al = ops.cpmSearchFirst(ops.ctx, spec.drv, &spec.pat11, &dma);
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
                    .is_fifo = (entry[1] & 0x80) != 0,
                    .is_archived = (entry[11] & 0x80) != 0,
                    .is_ro = (entry[9] & 0x80) != 0,
                });
            }
        }
        al = ops.cpmSearchNext(ops.ctx, spec.drv, &spec.pat11, &dma);
    }
}

fn checkDstExists(
    ops: Ops,
    cur_user: *u8,
    dst: *const ResolvedSpec,
    dst11: *const [11]u8,
    out_is_ro: *bool,
) bool {
    out_is_ro.* = false;
    ensureUser(ops, cur_user, dst.user);
    if (dst.use_fatdir) {
        _ = ops.fatdirChdir(ops.ctx, dst.drv, dst.abs_dir[0..dst.abs_dir_len]);
        var entry: tdos.tdos.FatDirEntry = .{};
        if (ops.fatdirFind(ops.ctx, dst.drv, 0, 0x06, dst11, 0xFFFF, &entry) == 0) {
            out_is_ro.* = (entry.attr & 0x01) != 0;
            return true;
        }
        return false;
    }
    var dma: [128]u8 = @splat(0);
    const al = ops.cpmSearchFirst(ops.ctx, dst.drv, dst11, &dma);
    if (al <= 3) {
        const off = @as(usize, al) * 32;
        out_is_ro.* = (dma[off + 9] & 0x80) != 0;
        return true;
    }
    return false;
}

fn markSourceArchived(ops: Ops, cur_user: *u8, src_spec: *const ResolvedSpec, item: *const CopyItem) bool {
    ensureUser(ops, cur_user, src_spec.user);
    if (src_spec.use_fatdir) {
        _ = ops.fatdirChdir(ops.ctx, src_spec.drv, src_spec.abs_dir[0..src_spec.abs_dir_len]);
    }
    if (src_spec.is_fat) {
        var fde: tdos.tdos.FatDirEntry = .{};
        if (ops.fatdirAttr(ops.ctx, src_spec.drv, &item.name11, false, 0, &fde) != 0) return false;
        return ops.fatdirAttr(ops.ctx, src_spec.drv, &item.name11, true, fde.attr | 0x20, null) == 0;
    }
    var dma: [128]u8 = @splat(0);
    const al = ops.cpmSearchFirst(ops.ctx, src_spec.drv, &item.name11, &dma);
    if (al > 3) return false;
    const off = @as(usize, al) * 32;
    var afcb: [36]u8 = @splat(0);
    afcb[0] = src_spec.drv + 1;
    @memcpy(afcb[1..12], dma[off + 1 .. off + 12]);
    afcb[11] |= 0x80; // t3 = Archived
    return ops.setAttrib(ops.ctx, &afcb) == 0;
}

fn copyOneFile(
    ops: Ops,
    cur_user: *u8,
    src_spec: *const ResolvedSpec,
    dst_spec: *const ResolvedSpec,
    item: *const CopyItem,
    dst11: *const [11]u8,
    flags: tdos.prompt.OptionFlags,
    mode: tdos.prompt.ConfirmMode,
) bool {
    var src_nb: [12]u8 = undefined;
    const src_short = tdos.path.formatName83Trimmed(&item.name11, &src_nb);

    // Same-file check (including user number)
    if (src_spec.user == dst_spec.user and
        src_spec.drv == dst_spec.drv and
        std.mem.eql(u8, src_spec.abs_dir[0..src_spec.abs_dir_len], dst_spec.abs_dir[0..dst_spec.abs_dir_len]) and
        std.mem.eql(u8, &item.name11, dst11))
    {
        ops.writeFmt("{s} copy to same filename\r\n", .{src_short});
        return false;
    }

    if (item.is_fifo) {
        ops.writeFmt("{s} FIFO file, not copied\r\n", .{src_short});
        return false;
    }

    if (flags.opt_a and item.is_archived) {
        return true;
    }

    if (src_spec.has_wild and mode == .ask_each) {
        var dst_nb: [12]u8 = undefined;
        const dst_short = tdos.path.formatName83Trimmed(dst11, &dst_nb);
        var pbuf: [64]u8 = undefined;
        const p = std.fmt.bufPrint(&pbuf, "{s} -> {s} Ok to copy (y/n)? ", .{ src_short, dst_short }) catch
            "Ok to copy (y/n)? ";
        if (!ops.askYesNo(ops.ctx, p)) return true;
    }

    var dst_is_ro = false;
    const dst_exists = checkDstExists(ops, cur_user, dst_spec, dst11, &dst_is_ro);

    if (flags.opt_r and !dst_exists) {
        return true;
    }
    if (flags.opt_x and dst_exists) {
        return true;
    }

    var src_pfx_buf: [160]u8 = undefined;
    var dst_pfx_buf: [160]u8 = undefined;
    const src_disp = formatFilePrefix(src_spec.user, src_spec.drv, src_spec.abs_dir[0..src_spec.abs_dir_len], &item.name11, &src_pfx_buf);
    const dst_disp = formatFilePrefix(dst_spec.user, dst_spec.drv, dst_spec.abs_dir[0..dst_spec.abs_dir_len], dst11, &dst_pfx_buf);

    // Open source FIRST before prompting/deleting any existing destination.
    ensureUser(ops, cur_user, src_spec.user);
    if (src_spec.use_fatdir) {
        _ = ops.fatdirChdir(ops.ctx, src_spec.drv, src_spec.abs_dir[0..src_spec.abs_dir_len]);
    }
    var src_fcb: [36]u8 = @splat(0);
    src_fcb[0] = src_spec.drv + 1;
    @memcpy(src_fcb[1..12], &item.name11);
    src_fcb[32] = 1;
    var exact_len: ?u32 = null;
    if (ops.openLen(ops.ctx, &src_fcb) == 0) {
        exact_len = std.mem.readInt(u32, src_fcb[32..36], .little);
        src_fcb[12] = 0;
        src_fcb[14] = 0;
        src_fcb[32] = 0;
    } else {
        src_fcb[12] = 0;
        src_fcb[14] = 0;
        src_fcb[32] = 0;
        src_fcb[6] |= 0x80;
        if (ops.openCpm(ops.ctx, &src_fcb) != 0) {
            ops.writeLine("Unable to open source file");
            return false;
        }
    }
    var src_open = true;
    defer if (src_open) {
        ensureUser(ops, cur_user, src_spec.user);
        _ = ops.closeFile(ops.ctx, &src_fcb);
    };

    if (dst_exists) {
        if (dst_is_ro) {
            ops.writeLine("Unable to create destination file");
            return false;
        }
        const need_prompt = flags.opt_y or (!flags.opt_n and !flags.opt_r and !(src_spec.has_wild and mode == .all));
        if (need_prompt) {
            var pbuf: [192]u8 = undefined;
            const p = std.fmt.bufPrint(&pbuf, "{s} already exists, delete (y/n)? ", .{dst_disp}) catch
                "already exists, delete (y/n)? ";
            if (!ops.askYesNo(ops.ctx, p)) return true;
        }
        ensureUser(ops, cur_user, dst_spec.user);
        if (dst_spec.use_fatdir) {
            _ = ops.fatdirChdir(ops.ctx, dst_spec.drv, dst_spec.abs_dir[0..dst_spec.abs_dir_len]);
        }
        var del_fcb: [36]u8 = @splat(0);
        del_fcb[0] = dst_spec.drv + 1;
        @memcpy(del_fcb[1..12], dst11);
        if (ops.deleteFile(ops.ctx, &del_fcb) != 0) {
            ops.writeLine("Unable to create destination file");
            return false;
        }
        ops.writeFmt("{s} already exists, deleted\r\n", .{dst_disp});
    }

    // Create destination
    ensureUser(ops, cur_user, dst_spec.user);
    if (dst_spec.use_fatdir) {
        _ = ops.fatdirChdir(ops.ctx, dst_spec.drv, dst_spec.abs_dir[0..dst_spec.abs_dir_len]);
    }
    var dst_fcb: [36]u8 = @splat(0);
    dst_fcb[0] = dst_spec.drv + 1;
    @memcpy(dst_fcb[1..12], dst11);
    var dst_exact = false;
    if (ops.makeLen(ops.ctx, &dst_fcb) == 0) {
        dst_exact = true;
    } else if (ops.makeCpm(ops.ctx, &dst_fcb) != 0) {
        ops.writeLine("Unable to create destination file");
        return false;
    }
    var dst_open = true;
    defer if (dst_open) {
        ensureUser(ops, cur_user, dst_spec.user);
        _ = ops.closeFile(ops.ctx, &dst_fcb);
    };

    var dma: [128]u8 = @splat(0);

    if (exact_len) |total_bytes| {
        var remaining = total_bytes;
        while (remaining > 0) {
            ensureUser(ops, cur_user, src_spec.user);
            if (ops.readSeq(ops.ctx, &src_fcb, &dma) != 0) {
                ops.writeLine("Unable to read source file");
                return false;
            }
            const chunk: usize = @intCast(@min(remaining, 128));
            if (!dst_exact and chunk < 128) {
                @memset(dma[chunk..128], 0x1A);
            }
            ensureUser(ops, cur_user, dst_spec.user);
            if (ops.writeSeq(ops.ctx, &dst_fcb, &dma) != 0) {
                ops.writeLine("Unable to write destination file");
                return false;
            }
            remaining -= @intCast(chunk);
        }
        if (dst_exact) {
            std.mem.writeInt(u32, dst_fcb[32..36], total_bytes, .little);
            ensureUser(ops, cur_user, dst_spec.user);
            if (ops.setLen(ops.ctx, &dst_fcb) != 0) {
                ops.writeLine("Unable to write destination file");
                return false;
            }
        }
    } else {
        // Non-T-44 CP/M drive: copy all 128-byte records until C-20 returns rc == 1 (EOF);
        // never stop at 0x1A, and treat rc != 0 && rc != 1 as a read error.
        while (true) {
            ensureUser(ops, cur_user, src_spec.user);
            const rc = ops.readSeq(ops.ctx, &src_fcb, &dma);
            if (rc == 1) break;
            if (rc != 0) {
                ops.writeLine("Unable to read source file");
                return false;
            }
            ensureUser(ops, cur_user, dst_spec.user);
            if (ops.writeSeq(ops.ctx, &dst_fcb, &dma) != 0) {
                ops.writeLine("Unable to write destination file");
                return false;
            }
        }
    }

    ensureUser(ops, cur_user, dst_spec.user);
    if (ops.closeFile(ops.ctx, &dst_fcb) != 0) {
        dst_open = false;
        ops.writeLine("Unable to close destination file");
        return false;
    }
    dst_open = false;

    ensureUser(ops, cur_user, src_spec.user);
    if (ops.closeFile(ops.ctx, &src_fcb) != 0) {
        src_open = false;
        ops.writeLine("Unable to close source file");
        return false;
    }
    src_open = false;

    ops.writeFmt("{s} copied to {s}\r\n", .{ src_disp, dst_disp });

    if (flags.opt_a) {
        if (!markSourceArchived(ops, cur_user, src_spec, item)) {
            ops.writeLine("Unable to set attributes on source file");
            return false;
        }
    }

    if (flags.opt_e) {
        ensureUser(ops, cur_user, src_spec.user);
        if (src_spec.use_fatdir) {
            _ = ops.fatdirChdir(ops.ctx, src_spec.drv, src_spec.abs_dir[0..src_spec.abs_dir_len]);
        }
        if (item.is_ro) {
            ops.writeFmt("{s} read-only, not deleted\r\n", .{src_disp});
            return false;
        }
        var del_src: [36]u8 = @splat(0);
        del_src[0] = src_spec.drv + 1;
        @memcpy(del_src[1..12], &item.name11);
        if (ops.deleteFile(ops.ctx, &del_src) != 0) {
            ops.writeFmt("{s} not deleted\r\n", .{src_disp});
            return false;
        }
        ops.writeFmt("{s} deleted\r\n", .{src_disp});
    }

    return true;
}

fn runCopyCore(
    ops: Ops,
    alloc: std.mem.Allocator,
    src_raw: []const u8,
    dst_raw: []const u8,
    flags: tdos.prompt.OptionFlags,
) usize {
    const orig_user = ops.getUser(ops.ctx);
    var cur_user = orig_user;
    defer ensureUser(ops, &cur_user, orig_user);

    const src_spec = resolveSpec(ops, src_raw, true, orig_user, &cur_user) orelse return 1;
    const dst_spec = resolveSpec(ops, dst_raw, false, orig_user, &cur_user) orelse return 1;

    const ro_vec = ops.getRoMask(ops.ctx);
    if ((ro_vec & (@as(u16, 1) << @intCast(dst_spec.drv & 0x0F))) != 0) {
        ops.writeLine("Destination drive read-only");
        return 1;
    }

    var orig_src_cwd: [124]u8 = @splat(0);
    var orig_src_len: usize = 0;
    if (src_spec.use_fatdir) {
        ensureUser(ops, &cur_user, src_spec.user);
        orig_src_len = captureCwd(ops, src_spec.drv, &orig_src_cwd).len;
    }
    var orig_dst_cwd: [124]u8 = @splat(0);
    var orig_dst_len: usize = 0;
    if (dst_spec.use_fatdir and (dst_spec.drv != src_spec.drv or dst_spec.user != src_spec.user)) {
        ensureUser(ops, &cur_user, dst_spec.user);
        orig_dst_len = captureCwd(ops, dst_spec.drv, &orig_dst_cwd).len;
    }
    defer {
        if (src_spec.use_fatdir) {
            ensureUser(ops, &cur_user, src_spec.user);
            _ = ops.fatdirChdir(ops.ctx, src_spec.drv, orig_src_cwd[0..orig_src_len]);
        }
        if (dst_spec.use_fatdir and (dst_spec.drv != src_spec.drv or dst_spec.user != src_spec.user)) {
            ensureUser(ops, &cur_user, dst_spec.user);
            _ = ops.fatdirChdir(ops.ctx, dst_spec.drv, orig_dst_cwd[0..orig_dst_len]);
        }
    }

    var matches: std.ArrayList(CopyItem) = .empty;
    defer matches.deinit(alloc);

    collectMatches(ops, alloc, &src_spec, &cur_user, &matches) catch {
        ops.writeLine("Insufficient memory");
        return 1;
    };
    if (matches.items.len == 0) {
        ops.writeLine("File not found");
        return 1;
    }

    const mode = ops.confirmWildcard(ops.ctx, src_spec.has_wild, flags.opt_n, flags.opt_y);
    var any_fail = false;

    for (matches.items) |*item| {
        const dst11 = tdos.path.expandWildTarget(&item.name11, &dst_spec.pat11);
        if (!copyOneFile(ops, &cur_user, &src_spec, &dst_spec, item, &dst11, flags, mode)) {
            any_fail = true;
        }
    }
    return if (any_fail) 1 else 0;
}

const copy_allowed: tdos.prompt.AllowedOptions = .{
    .a = true,
    .e = true,
    .n = true,
    .r = true,
    .x = true,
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

fn realSetUser(_: *anyopaque, u: u8) void {
    _ = tdos.sys.fUserNum(u);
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

fn realOpenLen(_: *anyopaque, fcb: *[36]u8) u16 {
    return tdos.sys.tdosOpenLen(fcb);
}

fn realOpenCpm(_: *anyopaque, fcb: *[36]u8) u8 {
    return tdos.sys.fOpen(fcb);
}

fn realMakeLen(_: *anyopaque, fcb: *[36]u8) u16 {
    return tdos.sys.tdosMakeLen(fcb);
}

fn realMakeCpm(_: *anyopaque, fcb: *[36]u8) u8 {
    return tdos.sys.fMake(fcb);
}

fn realSetLen(_: *anyopaque, fcb: *[36]u8) u16 {
    return tdos.sys.tdosSetLen(fcb);
}

fn realReadSeq(_: *anyopaque, fcb: *[36]u8, dma: *[128]u8) u8 {
    _ = tdos.sys.fDmaOff(dma);
    return tdos.sys.fReadSeq(fcb);
}

fn realWriteSeq(_: *anyopaque, fcb: *[36]u8, dma: *const [128]u8) u8 {
    _ = tdos.sys.fDmaOff(@constCast(dma));
    return tdos.sys.fWriteSeq(fcb);
}

fn realCloseFile(_: *anyopaque, fcb: *[36]u8) u8 {
    return tdos.sys.fClose(fcb);
}

fn realDeleteFile(_: *anyopaque, fcb: *[36]u8) u8 {
    return tdos.sys.fDelete(fcb);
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

fn runCopy(src_raw: []const u8, dst_raw: []const u8, flags: tdos.prompt.OptionFlags) usize {
    var ctx: RealCtx = .{};
    const ops: Ops = .{
        .ctx = &ctx,
        .getDrive = realGetDrive,
        .getUser = realGetUser,
        .setUser = realSetUser,
        .getLoginMask = realGetLoginMask,
        .getRoMask = realGetRoMask,
        .probeDrive = realProbeDrive,
        .fatdirGetcwd = realFatdirGetcwd,
        .fatdirChdir = realFatdirChdir,
        .fatdirFind = realFatdirFind,
        .fatdirAttr = realFatdirAttr,
        .cpmSearchFirst = realCpmSearchFirst,
        .cpmSearchNext = realCpmSearchNext,
        .openLen = realOpenLen,
        .openCpm = realOpenCpm,
        .makeLen = realMakeLen,
        .makeCpm = realMakeCpm,
        .setLen = realSetLen,
        .readSeq = realReadSeq,
        .writeSeq = realWriteSeq,
        .closeFile = realCloseFile,
        .deleteFile = realDeleteFile,
        .setAttrib = realSetAttrib,
        .confirmWildcard = realConfirmWildcard,
        .askYesNo = realAskYesNo,
        .writeStr = realWriteStr,
    };

    var fba = std.heap.FixedBufferAllocator.init(tdos.tdos.tpaHeapSlice());
    return runCopyCore(ops, fba.allocator(), src_raw, dst_raw, flags);
}

fn runMain() usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed = tdos.prompt.parseArgs(tail, 2, copy_allowed) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.writeLine("Usage: COPY {[d:][path/]src} {[d:][path/]dst} {;A ;E ;N ;R ;X ;Y}"),
            error.InvalidOption => tdos.io.writeLine("Invalid option"),
            error.ConflictingOptions => tdos.io.writeLine("Conflicting options"),
        }
        return 1;
    };

    if (parsed.count == 2) {
        return runCopy(parsed.positional[0], parsed.positional[1], parsed.flags);
    }
    if (parsed.count == 1) {
        tdos.io.writeLine("Usage: COPY {[d:][path/]src} {[d:][path/]dst} {;A ;E ;N ;R ;X ;Y}");
        return 1;
    }

    var line_buf: [130]u8 = undefined;
    while (tdos.prompt.readInteractiveSpec(&line_buf)) |line| {
        const lp = tdos.prompt.parseArgs(line, 2, copy_allowed) catch |err| {
            switch (err) {
                error.TooManyArgs => tdos.io.writeLine("Usage: [d:][path/]src [d:][path/]dst {;A ;E ;N ;R ;X ;Y}"),
                error.InvalidOption => tdos.io.writeLine("Invalid option"),
                error.ConflictingOptions => tdos.io.writeLine("Conflicting options"),
            }
            continue;
        };
        if (lp.count != 2) {
            tdos.io.writeLine("Usage: [d:][path/]src [d:][path/]dst {;A ;E ;N ;R ;X ;Y}");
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

const MockFile = struct {
    drv: u8,
    user: u8,
    dir: []const u8,
    name11: [11]u8,
    data: std.ArrayList(u8),
    is_ro: bool = false,
    is_fifo: bool = false,
    is_archived: bool = false,
    extents: u8 = 1,
    fail_open: bool = false,
    fail_read_rc: ?u8 = null,
    fail_read_at_rec: usize = 0,
};

const OpenHandle = struct {
    in_use: bool = false,
    file_idx: usize = 0,
    pos: usize = 0,
    is_write: bool = false,
};

const MockCtx = struct {
    alloc: std.mem.Allocator,
    cur_drv: u8 = 0,
    cur_user: u8 = 0,
    login_mask: u16 = 0b0011,
    ro_mask: u16 = 0,
    supports_t44: bool = true,
    t44_mask: u16 = 0xFFFF,
    use_fatdir: bool = false,
    cwd: [16][]const u8 = @splat("/"),
    files: std.ArrayList(MockFile) = .empty,
    handles: [16]OpenHandle = @splat(.{}),
    search_items: std.ArrayList(usize) = .empty,
    search_idx: usize = 0,
    yes_no_answer: bool = true,
    prompt_count: usize = 0,
    out: std.ArrayList(u8) = .empty,

    fn deinit(self: *MockCtx) void {
        for (self.files.items) |*f| f.data.deinit(self.alloc);
        self.files.deinit(self.alloc);
        self.search_items.deinit(self.alloc);
        self.out.deinit(self.alloc);
    }

    fn addFile(self: *MockCtx, drv: u8, user: u8, dir: []const u8, name: []const u8, bytes: []const u8) !*MockFile {
        const parsed = try tdos.path.parseFcb(name);
        var data: std.ArrayList(u8) = .empty;
        try data.appendSlice(self.alloc, bytes);
        try self.files.append(self.alloc, .{
            .drv = drv,
            .user = user,
            .dir = dir,
            .name11 = parsed.fcb[1..12].*,
            .data = data,
        });
        return &self.files.items[self.files.items.len - 1];
    }

    fn findFile(self: *MockCtx, drv: u8, user: u8, dir: []const u8, name11: *const [11]u8) ?usize {
        var clean: [11]u8 = undefined;
        for (0..11) |i| clean[i] = name11[i] & 0x7F;
        for (self.files.items, 0..) |f, idx| {
            if (f.drv == drv and f.user == user and std.mem.eql(u8, f.dir, dir) and std.mem.eql(u8, &f.name11, &clean)) {
                return idx;
            }
        }
        return null;
    }

    fn ops(self: *MockCtx) Ops {
        return .{
            .ctx = self,
            .getDrive = mockGetDrive,
            .getUser = mockGetUser,
            .setUser = mockSetUser,
            .getLoginMask = mockGetLoginMask,
            .getRoMask = mockGetRoMask,
            .probeDrive = mockProbeDrive,
            .fatdirGetcwd = mockFatdirGetcwd,
            .fatdirChdir = mockFatdirChdir,
            .fatdirFind = mockFatdirFind,
            .fatdirAttr = mockFatdirAttr,
            .cpmSearchFirst = mockCpmSearchFirst,
            .cpmSearchNext = mockCpmSearchNext,
            .openLen = mockOpenLen,
            .openCpm = mockOpenCpm,
            .makeLen = mockMakeLen,
            .makeCpm = mockMakeCpm,
            .setLen = mockSetLen,
            .readSeq = mockReadSeq,
            .writeSeq = mockWriteSeq,
            .closeFile = mockCloseFile,
            .deleteFile = mockDeleteFile,
            .setAttrib = mockSetAttrib,
            .confirmWildcard = mockConfirmWildcard,
            .askYesNo = mockAskYesNo,
            .writeStr = mockWriteStr,
        };
    }

    fn resolveDrv(self: *const MockCtx, fcb: *const [36]u8) u8 {
        return if (fcb[0] == 0) self.cur_drv else fcb[0] - 1;
    }

    fn mockGetDrive(raw: *anyopaque) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        return self.cur_drv;
    }
    fn mockGetUser(raw: *anyopaque) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        return self.cur_user;
    }
    fn mockSetUser(raw: *anyopaque, u: u8) void {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        self.cur_user = u;
    }
    fn mockGetLoginMask(raw: *anyopaque) u16 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        return self.login_mask;
    }
    fn mockGetRoMask(raw: *anyopaque) u16 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        return self.ro_mask;
    }
    fn mockProbeDrive(raw: *anyopaque, _: u8) tdos.fs_cap.DriveCaps {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        if (self.use_fatdir) {
            return .{ .kind = .tdfsd, .has_fatdir = true, .has_subdirs = true, .has_users = true };
        }
        return .{ .kind = .cpm };
    }
    fn mockFatdirGetcwd(raw: *anyopaque, drv: u8, out_path: *[124]u8) tdos.tdos.GetcwdResult {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        const p = self.cwd[drv];
        @memset(out_path, 0);
        @memcpy(out_path[0..p.len], p);
        return .{ .al = 0, .is_fat = false };
    }
    fn mockFatdirChdir(raw: *anyopaque, drv: u8, path: []const u8) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/SUB")) {
            self.cwd[drv] = path;
            return 0;
        }
        return 0xFF;
    }
    fn mockFatdirFind(raw: *anyopaque, drv: u8, pos: u16, _: u8, pat11: *const [11]u8, _: u16, out: *tdos.tdos.FatDirEntry) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        var i: usize = pos;
        while (i < self.files.items.len) : (i += 1) {
            const f = self.files.items[i];
            if (f.drv == drv and f.user == self.cur_user and std.mem.eql(u8, f.dir, self.cwd[drv]) and tdos.path.matchName11(&f.name11, pat11)) {
                out.* = .{
                    .pos = @intCast(i + 1),
                    .name11 = f.name11,
                    .attr = (if (f.is_ro) @as(u8, 0x01) else 0) | (if (f.is_archived) @as(u8, 0x20) else 0),
                    .size = @intCast(f.data.items.len),
                };
                return 0;
            }
        }
        return 0xFF;
    }
    fn mockFatdirAttr(_: *anyopaque, _: u8, _: *const [11]u8, _: bool, _: u8, _: ?*tdos.tdos.FatDirEntry) u8 {
        return 0xFF;
    }
    fn mockCpmSearchFirst(raw: *anyopaque, drv: u8, pat11: *const [11]u8, dma: *[128]u8) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        self.search_items.clearRetainingCapacity();
        self.search_idx = 0;
        for (self.files.items, 0..) |f, idx| {
            if (f.drv == drv and f.user == self.cur_user and std.mem.eql(u8, f.dir, self.cwd[drv]) and tdos.path.matchName11(&f.name11, pat11)) {
                for (0..f.extents) |_| {
                    self.search_items.append(self.alloc, idx) catch unreachable;
                }
            }
        }
        return mockCpmSearchNext(raw, drv, pat11, dma);
    }
    fn mockCpmSearchNext(raw: *anyopaque, _: u8, _: *const [11]u8, dma: *[128]u8) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        if (self.search_idx >= self.search_items.items.len) return 0xFF;
        const f = self.files.items[self.search_items.items[self.search_idx]];
        self.search_idx += 1;
        @memset(dma, 0);
        dma[0] = self.cur_user;
        @memcpy(dma[1..12], &f.name11);
        if (f.is_fifo) dma[1] |= 0x80;
        if (f.is_ro) dma[9] |= 0x80;
        if (f.is_archived) dma[11] |= 0x80;
        return 0;
    }
    fn allocHandle(self: *MockCtx, fidx: usize, is_write: bool) ?u8 {
        for (&self.handles, 0..) |*h, i| {
            if (!h.in_use) {
                h.* = .{ .in_use = true, .file_idx = fidx, .pos = 0, .is_write = is_write };
                return @intCast(i + 1);
            }
        }
        return null;
    }
    fn mockOpenLen(raw: *anyopaque, fcb: *[36]u8) u16 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        const drv = self.resolveDrv(fcb);
        if (!self.supports_t44 or (self.t44_mask & (@as(u16, 1) << @intCast(drv & 0x0F))) == 0) return 0xFFFF;
        const fidx = self.findFile(drv, self.cur_user, self.cwd[drv], fcb[1..12]) orelse return 0xFF;
        if (self.files.items[fidx].fail_open) return 0xFF;
        const h = self.allocHandle(fidx, false) orelse return 0xFF;
        fcb[16] = h;
        std.mem.writeInt(u32, fcb[32..36], @intCast(self.files.items[fidx].data.items.len), .little);
        return 0;
    }
    fn mockOpenCpm(raw: *anyopaque, fcb: *[36]u8) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        const drv = self.resolveDrv(fcb);
        const fidx = self.findFile(drv, self.cur_user, self.cwd[drv], fcb[1..12]) orelse return 0xFF;
        if (self.files.items[fidx].fail_open) return 0xFF;
        const h = self.allocHandle(fidx, false) orelse return 0xFF;
        fcb[16] = h;
        return 0;
    }
    fn mockMakeLen(raw: *anyopaque, fcb: *[36]u8) u16 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        const drv = self.resolveDrv(fcb);
        if (!self.supports_t44 or (self.t44_mask & (@as(u16, 1) << @intCast(drv & 0x0F))) == 0) return 0xFFFF;
        return mockMakeCpm(raw, fcb);
    }
    fn mockMakeCpm(raw: *anyopaque, fcb: *[36]u8) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        const drv = self.resolveDrv(fcb);
        if (self.findFile(drv, self.cur_user, self.cwd[drv], fcb[1..12]) != null) return 0xFF;
        self.files.append(self.alloc, .{
            .drv = drv,
            .user = self.cur_user,
            .dir = self.cwd[drv],
            .name11 = fcb[1..12].*,
            .data = .empty,
        }) catch return 0xFF;
        const h = self.allocHandle(self.files.items.len - 1, true) orelse return 0xFF;
        fcb[16] = h;
        return 0;
    }
    fn mockSetLen(raw: *anyopaque, fcb: *[36]u8) u16 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        if (!self.supports_t44) return 0xFFFF;
        const h_idx = fcb[16];
        if (h_idx == 0 or h_idx > self.handles.len or !self.handles[h_idx - 1].in_use) return 0xFF;
        const len = std.mem.readInt(u32, fcb[32..36], .little);
        const f = &self.files.items[self.handles[h_idx - 1].file_idx];
        f.data.items.len = @min(f.data.items.len, len);
        return 0;
    }
    fn mockReadSeq(raw: *anyopaque, fcb: *[36]u8, dma: *[128]u8) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        const h_idx = fcb[16];
        if (h_idx == 0 or h_idx > self.handles.len or !self.handles[h_idx - 1].in_use) return 0xFF;
        const h = &self.handles[h_idx - 1];
        const f = &self.files.items[h.file_idx];
        const rec_no = h.pos / 128;
        if (f.fail_read_rc) |err_rc| {
            if (rec_no == f.fail_read_at_rec) return err_rc;
        }
        if (h.pos >= f.data.items.len) return 1;
        @memset(dma, 0x1A);
        const n = @min(128, f.data.items.len - h.pos);
        @memcpy(dma[0..n], f.data.items[h.pos .. h.pos + n]);
        h.pos += 128;
        return 0;
    }
    fn mockWriteSeq(raw: *anyopaque, fcb: *[36]u8, dma: *const [128]u8) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        const h_idx = fcb[16];
        if (h_idx == 0 or h_idx > self.handles.len or !self.handles[h_idx - 1].in_use) return 0xFF;
        const h = &self.handles[h_idx - 1];
        const f = &self.files.items[h.file_idx];
        f.data.appendSlice(self.alloc, dma) catch return 0xFF;
        h.pos += 128;
        return 0;
    }
    fn mockCloseFile(raw: *anyopaque, fcb: *[36]u8) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        const h_idx = fcb[16];
        if (h_idx == 0 or h_idx > self.handles.len or !self.handles[h_idx - 1].in_use) return 0xFF;
        self.handles[h_idx - 1].in_use = false;
        fcb[16] = 0;
        return 0;
    }
    fn mockDeleteFile(raw: *anyopaque, fcb: *[36]u8) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        const drv = self.resolveDrv(fcb);
        const fidx = self.findFile(drv, self.cur_user, self.cwd[drv], fcb[1..12]) orelse return 0xFF;
        if (self.files.items[fidx].is_ro) return 0xFF;
        self.files.items[fidx].data.deinit(self.alloc);
        _ = self.files.swapRemove(fidx);
        return 0;
    }
    fn mockSetAttrib(raw: *anyopaque, fcb: *[36]u8) u8 {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        const drv = self.resolveDrv(fcb);
        var clean11: [11]u8 = undefined;
        for (0..11) |i| clean11[i] = fcb[1 + i] & 0x7F;
        const fidx = self.findFile(drv, self.cur_user, self.cwd[drv], &clean11) orelse return 0xFF;
        self.files.items[fidx].is_archived = (fcb[11] & 0x80) != 0;
        return 0;
    }
    fn mockConfirmWildcard(_: *anyopaque, has_wild: bool, opt_n: bool, opt_y: bool) tdos.prompt.ConfirmMode {
        if (opt_n) return .all;
        if (opt_y or has_wild) return .ask_each;
        return .all;
    }
    fn mockAskYesNo(raw: *anyopaque, _: []const u8) bool {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        self.prompt_count += 1;
        return self.yes_no_answer;
    }
    fn mockWriteStr(raw: *anyopaque, s: []const u8) void {
        const self: *MockCtx = @ptrCast(@alignCast(raw));
        self.out.appendSlice(self.alloc, s) catch unreachable;
    }
};

test "COPY opens source before prompting or deleting existing destination" {
    var ctx: MockCtx = .{ .alloc = std.testing.allocator };
    defer ctx.deinit();

    const src = try ctx.addFile(0, 0, "/", "SRC.TXT", "new data");
    src.fail_open = true;
    _ = try ctx.addFile(1, 0, "/", "DST.TXT", "precious destination");

    const rc = runCopyCore(ctx.ops(), std.testing.allocator, "A:SRC.TXT", "B:DST.TXT", .{});
    try std.testing.expectEqual(@as(usize, 1), rc);
    try std.testing.expectEqual(@as(usize, 0), ctx.prompt_count);
    try std.testing.expect(std.mem.indexOf(u8, ctx.out.items, "Unable to open source file") != null);

    const dst_idx = ctx.findFile(1, 0, "/", "DST     TXT").?;
    try std.testing.expectEqualStrings("precious destination", ctx.files.items[dst_idx].data.items);
}

test "COPY on non-T-44 CP/M drive preserves 0x1A bytes and never deletes source on read error with ;E" {
    var ctx: MockCtx = .{
        .alloc = std.testing.allocator,
        .supports_t44 = false,
    };
    defer ctx.deinit();

    var payload: [384]u8 = undefined;
    for (0..384) |i| payload[i] = @intCast((i * 7) & 0xFF);
    payload[5] = 0x1A;
    payload[130] = 0x1A;
    payload[300] = 0x1A;
    _ = try ctx.addFile(0, 0, "/", "BIN.DAT", &payload);

    // Non-T-44 binary copy with embedded 0x1A must copy all 384 bytes until rc == 1 EOF.
    const rc1 = runCopyCore(ctx.ops(), std.testing.allocator, "BIN.DAT", "B:BIN2.DAT", .{});
    try std.testing.expectEqual(@as(usize, 0), rc1);
    const dst_idx = ctx.findFile(1, 0, "/", "BIN2    DAT").?;
    try std.testing.expectEqualSlices(u8, &payload, ctx.files.items[dst_idx].data.items);

    // Non-T-44 read error (rc = 0xFF on 2nd record) must fail, close files, and NOT delete source on ;E.
    const err_src = try ctx.addFile(0, 0, "/", "ERR.DAT", &payload);
    err_src.fail_read_rc = 0xFF;
    err_src.fail_read_at_rec = 1;

    ctx.out.clearRetainingCapacity();
    const rc2 = runCopyCore(ctx.ops(), std.testing.allocator, "ERR.DAT", "B:ERR2.DAT", .{ .opt_e = true });
    try std.testing.expectEqual(@as(usize, 1), rc2);
    try std.testing.expect(std.mem.indexOf(u8, ctx.out.items, "Unable to read source file") != null);
    try std.testing.expect(ctx.findFile(0, 0, "/", "ERR     DAT") != null);
    for (ctx.handles) |h| {
        try std.testing.expect(!h.in_use);
    }
}

test "COPY supports user-prefixed drive specs (0A:ONE.TXT, 7B:, B7:, 3:) and restores user" {
    var ctx: MockCtx = .{ .alloc = std.testing.allocator };
    defer ctx.deinit();

    ctx.cur_user = 2;
    _ = try ctx.addFile(0, 0, "/", "ONE.TXT", "user0 data");
    _ = try ctx.addFile(1, 7, "/", "SEVEN.BIN", "user7 data");

    // 0A:ONE.TXT -> 7B: while current user is 2
    const rc1 = runCopyCore(ctx.ops(), std.testing.allocator, "0A:ONE.TXT", "7B:", .{});
    try std.testing.expectEqual(@as(usize, 0), rc1);
    try std.testing.expectEqual(@as(u8, 2), ctx.cur_user);
    const d1 = ctx.findFile(1, 7, "/", "ONE     TXT").?;
    try std.testing.expectEqualStrings("user0 data", ctx.files.items[d1].data.items);
    try std.testing.expect(std.mem.indexOf(u8, ctx.out.items, "0A:ONE.TXT copied to 7B:ONE.TXT") != null);

    // Same filename in different users (0A:ONE.TXT -> 3A:ONE.TXT) is allowed, not self-copy.
    const rc2 = runCopyCore(ctx.ops(), std.testing.allocator, "0A:ONE.TXT", "3:", .{});
    try std.testing.expectEqual(@as(usize, 0), rc2);
    try std.testing.expectEqual(@as(u8, 2), ctx.cur_user);
    try std.testing.expect(ctx.findFile(0, 3, "/", "ONE     TXT") != null);

    // Same user + drive + filename (7B: vs B7:) IS rejected as self-copy.
    ctx.out.clearRetainingCapacity();
    const rc3 = runCopyCore(ctx.ops(), std.testing.allocator, "7B:SEVEN.BIN", "B7:", .{});
    try std.testing.expectEqual(@as(usize, 1), rc3);
    try std.testing.expect(std.mem.indexOf(u8, ctx.out.items, "copy to same filename") != null);

    // Invalid user rejected cleanly and session user preserved.
    ctx.out.clearRetainingCapacity();
    const rc4 = runCopyCore(ctx.ops(), std.testing.allocator, "32A:ONE.TXT", "B:", .{});
    try std.testing.expectEqual(@as(usize, 1), rc4);
    try std.testing.expectEqual(@as(u8, 2), ctx.cur_user);
    try std.testing.expect(std.mem.indexOf(u8, ctx.out.items, "Invalid user number") != null);
}

test "COPY handles >512 wildcard matches without cap and reports Insufficient memory on OOM" {
    var ctx: MockCtx = .{ .alloc = std.testing.allocator };
    defer ctx.deinit();

    var name_buf: [12]u8 = undefined;
    for (0..600) |i| {
        const fname = try std.fmt.bufPrint(&name_buf, "F{d:0>3}.TMP", .{i});
        const f = try ctx.addFile(0, 0, "/", fname, "x");
        f.extents = 2; // verify extent deduplication too
    }

    const rc = runCopyCore(ctx.ops(), std.testing.allocator, "*.TMP", "B:", .{ .opt_n = true });
    try std.testing.expectEqual(@as(usize, 0), rc);

    var dst_count: usize = 0;
    for (ctx.files.items) |f| {
        if (f.drv == 1) dst_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 600), dst_count);

    // Tiny allocator triggers Insufficient memory cleanly
    var tiny_buf: [64]u8 = undefined;
    var tiny_fba = std.heap.FixedBufferAllocator.init(&tiny_buf);
    ctx.out.clearRetainingCapacity();
    const rc_oom = runCopyCore(ctx.ops(), tiny_fba.allocator(), "*.TMP", "B:", .{ .opt_n = true });
    try std.testing.expectEqual(@as(usize, 1), rc_oom);
    try std.testing.expect(std.mem.indexOf(u8, ctx.out.items, "Insufficient memory") != null);
}

test "COPY rejects non-UG5 ;B and ;C options" {
    try std.testing.expectError(error.InvalidOption, tdos.prompt.parseArgs("A.TXT B: ;B", 2, copy_allowed));
    try std.testing.expectError(error.InvalidOption, tdos.prompt.parseArgs("A.TXT B: ;C", 2, copy_allowed));
    const ok = try tdos.prompt.parseArgs("A.TXT B: ;A;E;N;R", 2, copy_allowed);
    try std.testing.expect(ok.flags.opt_a and ok.flags.opt_e and ok.flags.opt_n and ok.flags.opt_r);
}

test "COPY between tdfsd (T-44/45) drive and legacy CP/M master (no T-44/45)" {
    // Drive A: (0) has T-44/45; Drive B: (1) is a legacy TurboDOS 1.4x master without T-44/45.
    var ctx: MockCtx = .{
        .alloc = std.testing.allocator,
        .t44_mask = 0b0001,
    };
    defer ctx.deinit();

    const text67 = "Line 1 from Z80 TurboDOS 1.4x master without T-44/T-45 extensions!\n";
    try std.testing.expectEqual(@as(usize, 67), text67.len);
    _ = try ctx.addFile(1, 0, "/", "TEST.TXT", text67);
    _ = try ctx.addFile(0, 0, "/", "README.TXT", "Hello from tdfsd with exact byte length!");

    // Copy from non-T-44 master (B:) to T-44 tdfsd (A:): must copy whole record, not 1 byte.
    const rc1 = runCopyCore(ctx.ops(), std.testing.allocator, "B:TEST.TXT", "A:BACK.TXT", .{ .opt_n = true });
    try std.testing.expectEqual(@as(usize, 0), rc1);
    const back_idx = ctx.findFile(0, 0, "/", "BACK    TXT").?;
    try std.testing.expectEqual(@as(usize, 128), ctx.files.items[back_idx].data.items.len);
    try std.testing.expectEqualSlices(u8, text67, ctx.files.items[back_idx].data.items[0..67]);

    // Copy from T-44 tdfsd (A:) to non-T-45 master (B:): must fall back to C-22 and succeed.
    ctx.out.clearRetainingCapacity();
    const rc2 = runCopyCore(ctx.ops(), std.testing.allocator, "A:README.TXT", "B:WRITTEN.TXT", .{ .opt_n = true });
    try std.testing.expectEqual(@as(usize, 0), rc2);
    const wr_idx = ctx.findFile(1, 0, "/", "WRITTEN TXT").?;
    try std.testing.expectEqual(@as(usize, 128), ctx.files.items[wr_idx].data.items.len);
    try std.testing.expectEqualSlices(u8, "Hello from tdfsd with exact byte length!", ctx.files.items[wr_idx].data.items[0..40]);
    try std.testing.expectEqual(@as(u8, 0x1A), ctx.files.items[wr_idx].data.items[40]);
}
