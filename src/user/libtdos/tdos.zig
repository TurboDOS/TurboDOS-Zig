//! Typed TurboDOS ABI structures and `T-41` (`FATDIR` / `PCPOWER`), `P_CLI`,
//! and `C-102` (`F_TIMEDATE`) helpers matching `src/kernel/osntry.zig`.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const path_mod = @import("path.zig");

pub const TdosTime = sys.TdosTime;
pub const TdosNodeInfo = sys.TdosNodeInfo;
pub const TdosAllocInfo = sys.TdosAllocInfo;
pub const TdosCwd = sys.TdosCwd;
pub const TdosUserFunc = sys.TdosUserFunc;
pub const tdosLockDrive = sys.tdosLockDrive;
pub const tdosRebuildMap = sys.tdosRebuildMap;
pub const tdosFlushBuffers = sys.tdosFlushBuffers;
pub const tdosReorgDir = sys.tdosReorgDir;

/// `T-41 FATDIR` subfunction `5` (`DOFIND`) / `6` (`DOATTR`) 128-byte record.
pub const FatDirEntry = extern struct {
    pos: u16 align(1) = 0,
    name11: [11]u8 = @splat(' '),
    attr: u8 = 0,
    ftime: u16 align(1) = 0,
    fdate: u16 align(1) = 0,
    size: u32 align(1) = 0,
    dir_id: u16 align(1) = 0,
    rsvd: [104]u8 = @splat(0),
};

pub const FatSpaceInfo = struct {
    free_kb: u32 = 0,
    total_kb: u32 = 0,
};

pub const GetcwdResult = struct {
    al: u8,
    is_fat: bool,
};

pub const ConsoleMode = packed struct(u32) {
    atn_enable: bool = true,
    raw_8bit: bool = false,
    ff_translate: bool = false,
    echo_ctl: bool = true,
    _reserved: u28 = 0,

    pub fn fromFlags(flags: u32) ConsoleMode {
        return @bitCast(flags & 0x0F);
    }

    pub fn toFlags(self: ConsoleMode) u32 {
        return @as(u32, @bitCast(self)) & 0x0F;
    }
};

/// In `ConCtlStatus.redirected`: `<` and `>` in the command line, and whether the input is at its end.
pub const REDIRECTED_INPUT = 1;
pub const REDIRECTED_OUTPUT = 2;
pub const INPUT_ENDED = 4;

pub const ConCtlStatus = extern struct {
    effective_mode: u32 align(1) = 0,
    session_mode: u32 align(1) = 0,
    has_program_override: u8 = 0,
    atn_char: u8 = 0x13,
    transport_kind: u8 = 0,
    /// See `REDIRECTED_INPUT` and the others.
    redirected: u8 = 0,
    session_id: u16 align(1) = 1,
    cols: u16 align(1) = 80,
    rows: u16 align(1) = 24,
    rsvd: [110]u8 = @splat(0),
};

pub const SES_FLAG_CURRENT: u8 = 0x01;
pub const SES_FLAG_UART_FOCUS: u8 = 0x02;
pub const SES_FLAG_IN_USER_MODE: u8 = 0x04;
pub const SES_FLAG_EXITING: u8 = 0x08;
pub const SES_FLAG_RAW_8BIT: u8 = 0x10;
pub const SES_FLAG_HELD: u8 = 0x20;
pub const SES_MAX_SESSIONS: usize = 4;
const SES_LIST_LEN: usize = 7;

pub const SessionEntryInfo = extern struct {
    id: u16 align(1) = 0,
    pid: u8 = 0,
    user: u8 = 0,
    drive: u8 = 0,
    flags: u8 = 0,
    transport_kind: u8 = 0,
    atn_char: u8 = 0x13,
    rsvd: [8]u8 = @splat(0),
};

pub const SesCtlList = extern struct {
    count: u8 = 0,
    max_sessions: u8 = SES_MAX_SESSIONS,
    current_id: u16 align(1) = 0,
    uart_id: u16 align(1) = 0,
    /// How many sessions there are. `count` is how many are in this block.
    total: u8 = 0,
    rsvd: u8 = 0,
    entries: [SES_LIST_LEN]SessionEntryInfo = @splat(.{}),
    pad: [128 - 8 - SES_LIST_LEN * @sizeOf(SessionEntryInfo)]u8 = @splat(0),
};

pub const DISKIO_OK: u8 = 0;
pub const DISKIO_BUSY: u8 = 3;
pub const DISKIO_RO: u8 = 4;
pub const DISKIO_IOERR: u8 = 5;
pub const DISKIO_NOPERM: u8 = 6;
pub const DISKIO_ERR: u8 = 0xFF;

pub const DiskDevInfo = extern struct {
    dev_idx: u8 = 0,
    read_only: u8 = 0,
    busy: u8 = 0,
    name_len: u8 = 0,
    sector_size: u32 align(1) = 512,
    sector_count: u64 align(1) = 0,
    name: [16]u8 = @splat(0),
    pad: [96]u8 = @splat(0),
};

pub const LocalDriveInfo = extern struct {
    drv_idx: u8 = 0,
    dev_idx: u8 = 0,
    is_mounted: u8 = 0,
    hw_ro: u8 = 0,
    sw_ro: u8 = 0,
    busy: u8 = 0,
    fat_type: u8 = 0,
    sec_per_clus: u8 = 0,
    part_sel: u16 align(1) = 0,
    rsvd: u16 align(1) = 0,
    sector_size: u32 align(1) = 512,
    part_lba: u64 align(1) = 0,
    part_sectors: u64 align(1) = 0,
    dev_sectors: u64 align(1) = 0,
    pad: [88]u8 = @splat(0),
};

pub const DiskIoSectorReq = extern struct {
    lba: u64 align(1) = 0,
    sector_count: u16 align(1) = 1, // 1..8
    dev_idx: u8 = 0,
    drv_idx: u8 = 0xFF, // 0..15 for drive-scoped op, 0xFF for device-scoped op
    flags: u8 = 0,
    rsvd: [3]u8 = @splat(0),
    data_ptr: usize align(1) = 0,
    pad: [128 - 16 - @sizeOf(usize)]u8 = @splat(0),
};

comptime {
    if (@sizeOf(FatDirEntry) != 128) @compileError("FatDirEntry must be 128 bytes");
    if (@sizeOf(ConCtlStatus) != 128) @compileError("ConCtlStatus must be 128 bytes");
    if (@sizeOf(SessionEntryInfo) != 16) @compileError("SessionEntryInfo must be 16 bytes");
    if (@sizeOf(SesCtlList) != 128) @compileError("SesCtlList must be 128 bytes");
    if (@sizeOf(DiskDevInfo) != 128) @compileError("DiskDevInfo must be 128 bytes");
    if (@sizeOf(LocalDriveInfo) != 128) @compileError("LocalDriveInfo must be 128 bytes");
    if (@sizeOf(DiskIoSectorReq) != 128) @compileError("DiskIoSectorReq must be 128 bytes");
}

var fatdir_base_cache: [16]u8 = @splat(0);

pub fn fatdirLookup(drv: u8) ?u8 {
    const idx = drv & 0x0F;
    if (fatdir_base_cache[idx] != 0) return fatdir_base_cache[idx];

    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..8], "FATDIR  ");
    var req: TdosUserFunc = .{
        .route_ch = 0x10 | idx,
        .func_bl = 0,
        .dx = idx,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc == 0 or rc >= 0xFF) return null;
    const base: u8 = @truncate(req.ax_out);
    fatdir_base_cache[idx] = base;
    return base;
}

fn fatdirPathOp(drv: u8, sub: u8, path: []const u8) u8 {
    if (path.len > 127) return 0xFF;
    const base = fatdirLookup(drv) orelse return 0xFF;
    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..path.len], path);
    var req: TdosUserFunc = .{
        .route_ch = 0x10 | (drv & 0x0F),
        .func_bl = base +% sub,
        .dx = drv & 0x0F,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    return @truncate(req.ax_out);
}

pub fn fatdirChdir(drv: u8, path: []const u8) u8 {
    return fatdirPathOp(drv, 0, path);
}

pub fn fatdirGetcwd(drv: u8, out_path: *[124]u8) GetcwdResult {
    const base = fatdirLookup(drv) orelse return .{ .al = 0xFF, .is_fat = false };
    var buf: [128]u8 = @splat(0);
    var req: TdosUserFunc = .{
        .route_ch = 0x10 | (drv & 0x0F),
        .func_bl = base +% 1,
        .dx = drv & 0x0F,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return .{ .al = 0xFF, .is_fat = false };
    const al: u8 = @truncate(req.ax_out);
    if (al == 0) {
        @memset(out_path, 0);
        const end = std.mem.indexOfScalar(u8, buf[0..123], 0) orelse 123;
        @memcpy(out_path[0..end], buf[0..end]);
    }
    const dh: u8 = @truncate(req.dx_out >> 8);
    return .{
        .al = al,
        .is_fat = (al == 0 and dh == 0xFA),
    };
}

pub fn fatdirTest(drv: u8, space_out: ?*FatSpaceInfo) u8 {
    const base = fatdirLookup(drv) orelse return 0xFF;
    var buf: [128]u8 = @splat(0);
    var req: TdosUserFunc = .{
        .route_ch = 0x10 | (drv & 0x0F),
        .func_bl = base +% 2,
        .dx = (if (space_out != null) @as(u16, 0x0100) else 0) | (drv & 0x0F),
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    const al: u8 = @truncate(req.ax_out);
    if (al == 0) {
        if (space_out) |sp| {
            sp.* = .{
                .free_kb = std.mem.readInt(u32, buf[0..4], .little),
                .total_kb = std.mem.readInt(u32, buf[4..8], .little),
            };
        }
    }
    return al;
}

pub fn fatdirMkdir(drv: u8, path: []const u8) u8 {
    return fatdirPathOp(drv, 3, path);
}

pub fn fatdirRmdir(drv: u8, path: []const u8) u8 {
    return fatdirPathOp(drv, 4, path);
}

pub fn fatdirFind(drv: u8, pos: u16, sattr: u8, pat11: *const [11]u8, dir_id: u16, out: *FatDirEntry) u8 {
    const base = fatdirLookup(drv) orelse return 0xFF;
    var buf: [128]u8 = @splat(0);
    std.mem.writeInt(u16, buf[0..2], pos, .little);
    buf[2] = sattr;
    @memcpy(buf[3..14], pat11);
    std.mem.writeInt(u16, buf[22..24], dir_id, .little);

    var req: TdosUserFunc = .{
        .route_ch = 0x10 | (drv & 0x0F),
        .func_bl = base +% 5,
        .dx = drv & 0x0F,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    const al: u8 = @truncate(req.ax_out);
    if (al == 0) {
        @memcpy(std.mem.asBytes(out), &buf);
    }
    return al;
}

pub fn fatdirAttr(drv: u8, name11: *const [11]u8, set: bool, new_attr: u8, out: ?*FatDirEntry) u8 {
    const base = fatdirLookup(drv) orelse return 0xFF;
    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..11], name11);
    if (set) buf[11] = new_attr;

    var req: TdosUserFunc = .{
        .route_ch = 0x10 | (drv & 0x0F),
        .func_bl = base +% 6,
        .dx = (if (set) @as(u16, 0x0100) else 0) | (drv & 0x0F),
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    const al: u8 = @truncate(req.ax_out);
    if (al == 0) {
        if (out) |o| @memcpy(std.mem.asBytes(o), &buf);
    }
    return al;
}

pub fn fatdirRename(drv: u8, old_path: []const u8, new_path: []const u8) u8 {
    if (old_path.len > 63 or new_path.len > 63) return 0xFF;
    const base = fatdirLookup(drv) orelse return 0xFF;
    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..old_path.len], old_path);
    @memcpy(buf[64 .. 64 + new_path.len], new_path);

    var req: TdosUserFunc = .{
        .route_ch = 0x10 | (drv & 0x0F),
        .func_bl = base +% 7,
        .dx = drv & 0x0F,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    return @truncate(req.ax_out);
}

fn pcpowerLookup() ?u8 {
    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..8], "PCPOWER ");
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = 0,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc == 0 or rc >= 0xFF) return null;
    return @truncate(req.ax_out);
}

pub fn pcpowerTest() bool {
    const base = pcpowerLookup() orelse return false;
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base,
    };
    const rc = sys.tdosUserFunc(&req);
    return rc == 0 and req.ax_out == 0;
}

pub fn pcpowerShutdown() u8 {
    const base = pcpowerLookup() orelse return 0xFF;
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 1,
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    return @truncate(req.ax_out);
}

var conctl_base_cache: u8 = 0;

pub fn conctlLookup() ?u8 {
    if (conctl_base_cache != 0) return conctl_base_cache;
    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..8], "CONCTL  ");
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = 0,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc == 0 or rc >= 0xFF) return null;
    const base: u8 = @truncate(req.ax_out);
    conctl_base_cache = base;
    return base;
}

pub fn conctlGetStatus(out: *ConCtlStatus) u8 {
    const base = conctlLookup() orelse return 0xFF;
    var buf: [128]u8 = @splat(0);
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    const al: u8 = @truncate(req.ax_out);
    if (al == 0) {
        @memcpy(std.mem.asBytes(out), &buf);
    }
    return al;
}

pub fn conctlSetProgramMode(mode: ConsoleMode) u8 {
    const base = conctlLookup() orelse return 0xFF;
    var buf: [128]u8 = @splat(0);
    std.mem.writeInt(u32, buf[0..4], mode.toFlags(), .little);
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 1,
        .arg_bh = 0,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    return @truncate(req.ax_out);
}

pub fn conctlClearProgramMode() u8 {
    const base = conctlLookup() orelse return 0xFF;
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 1,
        .arg_bh = 1,
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    return @truncate(req.ax_out);
}

pub fn conctlSetSessionMode(mode: ConsoleMode) u8 {
    const base = conctlLookup() orelse return 0xFF;
    var buf: [128]u8 = @splat(0);
    std.mem.writeInt(u32, buf[0..4], mode.toFlags(), .little);
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 2,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    return @truncate(req.ax_out);
}

pub fn conctlSetAttentionChar(ch: u8) u8 {
    const base = conctlLookup() orelse return 0xFF;
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 3,
        .dx = ch,
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    return @truncate(req.ax_out);
}

/// Waits for a key, also when the input of the program comes from a file, or from a do-file. Null: the kernel can't.
pub fn conctlReadKey() ?u8 {
    const base = conctlLookup() orelse return null;
    var req: TdosUserFunc = .{ .func_bl = base +% 5 };
    if (sys.tdosUserFunc(&req) >= 0xFF) return null;
    return @truncate(req.ax_out);
}

/// Writes to the screen, also when the output of the program goes to a file. False: the kernel can't.
pub fn conctlWriteScreen(text: []const u8) bool {
    const base = conctlLookup() orelse return false;
    var rest = text;
    while (rest.len > 0) {
        var buf: [128]u8 = undefined;
        const n = @min(rest.len, buf.len);
        @memcpy(buf[0..n], rest[0..n]);
        var req: TdosUserFunc = .{
            .func_bl = base +% 4,
            .dx = @intCast(n),
            .buf_ptr = @intFromPtr(&buf),
        };
        if (sys.tdosUserFunc(&req) >= 0xFF) return false;
        rest = rest[n..];
    }
    return true;
}

var sesctl_base_cache: u8 = 0;

pub fn sesctlLookup() ?u8 {
    if (sesctl_base_cache != 0) return sesctl_base_cache;
    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..8], "SESCTL  ");
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = 0,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc == 0 or rc >= 0xFF) return null;
    const base: u8 = @truncate(req.ax_out);
    sesctl_base_cache = base;
    return base;
}

/// Lists up to 7 sessions, without the first `skip`.
pub fn sesctlList(out: *SesCtlList, skip: u16) u8 {
    const base = sesctlLookup() orelse return 0xFF;
    var buf: [128]u8 = @splat(0);
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base,
        .dx = skip,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    const al: u8 = @truncate(req.ax_out);
    if (al == 0) {
        @memcpy(std.mem.asBytes(out), &buf);
    }
    return al;
}

pub fn sesctlSpawn(make_foreground: bool) ?u16 {
    const base = sesctlLookup() orelse return null;
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 1,
        .arg_bh = if (make_foreground) 1 else 0,
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc != 0 or req.ax_out != 0) return null;
    return req.bx_out;
}

pub fn sesctlSwitch(id: u16) u8 {
    const base = sesctlLookup() orelse return 0xFF;
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 2,
        .dx = id,
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    return @truncate(req.ax_out);
}

pub fn sesctlEnd(id: u16) u8 {
    const base = sesctlLookup() orelse return 0xFF;
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 3,
        .dx = id,
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    return @truncate(req.ax_out);
}

pub fn sesctlPtyFeedRx(id: u16, bytes: []const u8) ?usize {
    const base = sesctlLookup() orelse return null;
    const n: usize = @min(bytes.len, 127);
    var buf: [128]u8 = @splat(0);
    buf[0] = @intCast(n);
    if (n > 0) @memcpy(buf[1 .. 1 + n], bytes[0..n]);
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 4,
        .arg_bh = 0,
        .dx = id,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc != 0 or req.ax_out != 0) return null;
    return req.bx_out;
}

pub fn sesctlPtyReadTx(id: u16, out: []u8) ?usize {
    const base = sesctlLookup() orelse return null;
    const max_n: usize = @min(out.len, 127);
    var buf: [128]u8 = @splat(0);
    buf[0] = @intCast(max_n);
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 4,
        .arg_bh = 1,
        .dx = id,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc != 0 or req.ax_out != 0) return null;
    const got: usize = @min(@as(usize, buf[0]), max_n);
    if (got > 0) @memcpy(out[0..got], buf[1 .. 1 + got]);
    return got;
}

var diskio_base_cache: u8 = 0;

pub fn diskioLookup() ?u8 {
    if (diskio_base_cache != 0) return diskio_base_cache;
    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..8], "DISKIO  ");
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = 0,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc == 0 or rc >= 0xFF) return null;
    const base: u8 = @truncate(req.ax_out);
    diskio_base_cache = base;
    return base;
}

pub fn diskioDevInfo(dev_idx: u8, out: *DiskDevInfo, out_count: ?*u16) u8 {
    const base = diskioLookup() orelse return DISKIO_ERR;
    var buf: [128]u8 = @splat(0);
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base,
        .dx = dev_idx,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return DISKIO_ERR;
    if (out_count) |c| c.* = req.bx_out;
    const al: u8 = @truncate(req.ax_out);
    if (al == 0) {
        @memcpy(std.mem.asBytes(out), &buf);
    }
    return al;
}

pub fn diskioDriveInfo(drv_idx: u8, out: *LocalDriveInfo) u8 {
    const base = diskioLookup() orelse return DISKIO_ERR;
    var buf: [128]u8 = @splat(0);
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 1,
        .dx = drv_idx,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return DISKIO_ERR;
    const al: u8 = @truncate(req.ax_out);
    if (al == 0) {
        @memcpy(std.mem.asBytes(out), &buf);
    }
    return al;
}

pub fn diskioReadSectors(dev_idx: u8, lba: u64, buf: []u8) u8 {
    if (buf.len % 512 != 0) return DISKIO_ERR;
    if (buf.len == 0) return DISKIO_OK;
    const base = diskioLookup() orelse return DISKIO_ERR;
    var offset: usize = 0;
    var cur_lba = lba;
    while (offset < buf.len) {
        const rem_secs = (buf.len - offset) / 512;
        const chunk_secs: usize = @min(rem_secs, 8);
        var sreq: DiskIoSectorReq = .{
            .lba = cur_lba,
            .sector_count = @intCast(chunk_secs),
            .dev_idx = dev_idx,
            .drv_idx = 0xFF,
            .data_ptr = @intFromPtr(buf.ptr + offset),
        };
        var req: TdosUserFunc = .{
            .route_ch = 0x00,
            .func_bl = base +% 2,
            .buf_ptr = @intFromPtr(&sreq),
        };
        const rc = sys.tdosUserFunc(&req);
        if (rc >= 0xFFFF) return DISKIO_ERR;
        const al: u8 = @truncate(req.ax_out);
        if (al != 0) return al;
        offset += chunk_secs * 512;
        cur_lba += chunk_secs;
    }
    return DISKIO_OK;
}

pub fn diskioWriteSectors(dev_idx: u8, drv_idx: u8, lba: u64, buf: []const u8) u8 {
    if (buf.len % 512 != 0) return DISKIO_ERR;
    if (buf.len == 0) return DISKIO_OK;
    const base = diskioLookup() orelse return DISKIO_ERR;
    var offset: usize = 0;
    var cur_lba = lba;
    while (offset < buf.len) {
        const rem_secs = (buf.len - offset) / 512;
        const chunk_secs: usize = @min(rem_secs, 8);
        var sreq: DiskIoSectorReq = .{
            .lba = cur_lba,
            .sector_count = @intCast(chunk_secs),
            .dev_idx = dev_idx,
            .drv_idx = drv_idx,
            .data_ptr = @intFromPtr(buf.ptr + offset),
        };
        var req: TdosUserFunc = .{
            .route_ch = 0x00,
            .func_bl = base +% 3,
            .buf_ptr = @intFromPtr(&sreq),
        };
        const rc = sys.tdosUserFunc(&req);
        if (rc >= 0xFFFF) return DISKIO_ERR;
        const al: u8 = @truncate(req.ax_out);
        if (al != 0) return al;
        offset += chunk_secs * 512;
        cur_lba += chunk_secs;
    }
    return DISKIO_OK;
}

pub fn diskioFlushDevice(dev_idx: u8) u8 {
    const base = diskioLookup() orelse return DISKIO_ERR;
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 4,
        .arg_bh = 0,
        .dx = dev_idx,
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return DISKIO_ERR;
    return @truncate(req.ax_out);
}

pub fn diskioFlushDrive(drv_idx: u8) u8 {
    const base = diskioLookup() orelse return DISKIO_ERR;
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 4,
        .arg_bh = 1,
        .dx = drv_idx,
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return DISKIO_ERR;
    return @truncate(req.ax_out);
}

pub fn pCli(cmd: ?[*:0]const u8) usize {
    return sys.pCli(cmd);
}

pub fn fTimeDate(fcb: *[36]u8) u8 {
    return sys.fTimeDate(fcb);
}

/// Saves and restores a drive's `FATDIR` current working directory across temporary `chdir` calls.
pub const SavedCwd = struct {
    drv: u8 = 0,
    changed: bool = false,
    slash_buf: [124]u8 = @splat(0),
    len: usize = 0,

    pub fn capture(drv: u8, out_abs: *[124]u8) []const u8 {
        var raw_buf: [124]u8 = @splat(0);
        const info = fatdirGetcwd(drv, &raw_buf);
        if (info.al == 0) {
            const raw = path_mod.trimNul(&raw_buf);
            return path_mod.translateSlashes(raw, out_abs);
        }
        out_abs[0] = '/';
        return out_abs[0..1];
    }

    pub fn enter(self: *SavedCwd, drv: u8, dir_path: []const u8) bool {
        if (dir_path.len == 0) return true;
        self.drv = drv;
        self.len = capture(drv, &self.slash_buf).len;
        if (fatdirChdir(drv, dir_path) != 0) return false;
        self.changed = true;
        return true;
    }

    pub fn restore(self: *SavedCwd) void {
        if (self.changed) {
            _ = fatdirChdir(self.drv, self.slash_buf[0..self.len]);
            self.changed = false;
        }
    }
};

/// Returns the free TPA heap slice from `__bss_end` to `sp - 64 KiB` on freestanding user targets.
pub fn tpaHeapSlice() []u8 {
    if (builtin.is_test or builtin.os.tag != .freestanding) return &.{};
    const Linker = struct {
        extern var __bss_end: u8;
    };
    const stack_guard: usize = 64 * 1024;
    const start = std.mem.alignForward(usize, @intFromPtr(&Linker.__bss_end), 16);
    const sp = switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("mov %%rsp, %[sp]"
            : [sp] "=r" (-> usize),
        ),
        .riscv32, .riscv64 => asm volatile ("mv %[sp], sp"
            : [sp] "=r" (-> usize),
        ),
        else => @compileError("unsupported architecture"),
    };
    if (sp <= stack_guard) return &.{};
    const limit = std.mem.alignBackward(usize, sp - stack_guard, 16);
    if (limit <= start) return &.{};
    return @as([*]u8, @ptrFromInt(start))[0 .. limit - start];
}
