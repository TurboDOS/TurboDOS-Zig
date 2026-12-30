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

comptime {
    if (@sizeOf(FatDirEntry) != 128) @compileError("FatDirEntry must be 128 bytes");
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
