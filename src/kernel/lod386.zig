//! `.386` program loader and system calls (`LOD386`), for x86-64 kernels.
//!
//! `.386` programs are the 32-bit programs of TurboDOS 86 PC SMP. The format,
//! the memory layout and the calls are described in
//! `TurboDOS86/pcsmp/PROGRAMMERS_GUIDE_386.md`; `TurboDOS86/pcsmp/LOD386.A` is
//! the 8086 module that this one follows. Here the CPU runs them itself, in
//! its 32-bit compatibility mode.
//!
//! A program sees 2 MB from offset 0. The segments of the HAL put them at the
//! start of the program area, so `TPA_BASE` is added to every pointer here,
//! after a check against the 2 MB. Most calls then go to `osntry` unchanged;
//! this file holds only those that differ from the native ones.

const std = @import("std");
const builtin = @import("builtin");
const hal = if (builtin.is_test) struct {
    pub const has_lod386 = true;
    pub fn copyFromUser(_: []u8, _: usize) bool {
        return false;
    }
    pub fn copyToUser(_: usize, _: []const u8) bool {
        return false;
    }
    pub fn fenceI() void {}
} else @import("hal");
const netreq = @import("netreq.zig");
const osntry = @import("osntry.zig");
const vfs = @import("vfs.zig");

pub const enabled = hal.has_lod386;

pub const TPA_BASE: usize = 0x0040_0000;
pub const TPA_SIZE: usize = 0x0020_0000;
/// The stack area on top, where no program image may reach.
const IMAGE_LIMIT: usize = 0x001F_0000;
pub const INITIAL_SP: usize = 0x001F_FFF0;
const DEFAULT_DMA: usize = 0x80;
const FCB_CR: usize = 32;

const UNSUPPORTED: isize = 0xFFFF;

/// `M386` file header, version 1.
pub const Header = extern struct {
    magic: [4]u8,
    version: u8,
    hdr_size: u8,
    flags: u16,
    load_off: u32,
    img_size: u32,
    entry_off: u32,
    min_kb: u32,
    reserved: [8]u8,
};

/// `cpm_memlayout` of function 228.
const MemLayout = extern struct {
    reserved0: [5]u32 = @splat(0),
    tpa_start: u32 = TPA_BASE,
    stack_start: u32 = TPA_BASE + IMAGE_LIMIT,
    tpa_end: u32 = TPA_BASE + TPA_SIZE,
    reserved1: u32 = 0,
};

/// `tdos_lock_t` of function 240.
const LockRange = extern struct {
    fcb_ptr: u32,
    offset: u32,
    length: u32,
    unlock: u32,
};

/// `tdos_usrfn_t` of function 241: as `osntry.TdosUserFunc`, but with a 32-bit
/// buffer pointer.
const UserFunc = extern struct {
    route_ch: u8,
    func_bl: u8,
    arg_bh: u8,
    rsvd: u8,
    dx: u16,
    ax_out: u16,
    bx_out: u16,
    cx_out: u16,
    dx_out: u16,
    rsvd2: u16,
    buf_ptr: u32,
};

/// CP/M-86 disk parameter block, as `CPMSUP.A` `DPBFCN` builds it.
pub const Dpb = extern struct {
    spt: u16 align(1),
    bsh: u8,
    blm: u8,
    exm: u8,
    dsm: u16 align(1),
    drm: u16 align(1),
    al: u16 align(1),
    cks: u16 align(1) = 0,
    off: u16 align(1),
    pad: u8 = 0,
};

comptime {
    if (@sizeOf(Header) != 32) @compileError("M386 header must be 32 bytes");
    if (@sizeOf(MemLayout) != 36 or @offsetOf(MemLayout, "tpa_start") != 20) @compileError("cpm_memlayout");
    if (@sizeOf(LockRange) != 16) @compileError("tdos_lock_t must be 16 bytes");
    if (@sizeOf(UserFunc) != 20) @compileError("tdos_usrfn_t must be 20 bytes");
    if (@sizeOf(Dpb) != 16) @compileError("DPB copy must be 16 bytes");
}

/// What a session keeps while it runs a `.386` program.
pub const State = struct {
    running: bool = false,
    /// FCB of the last F_SFIRST: F_SNEXT gets no pointer to one.
    search_fcb: [36]u8 = @splat(0),
};

pub fn isRunning() bool {
    return osntry.activeState().prog386.running;
}

/// Called after `osntry.resetProgramState`, before the program starts.
pub fn begin() void {
    const s = osntry.activeState();
    s.user_dma_addr = DEFAULT_DMA;
    s.prog386 = .{ .running = true };
}

pub fn end() void {
    osntry.activeState().prog386 = .{};
}

/// Kernel's view of `[ptr, ptr + len)`, null when it isn't all in the 2 MB.
fn translate(ptr: usize, len: usize) ?usize {
    if (ptr > TPA_SIZE or len > TPA_SIZE - ptr) return null;
    return TPA_BASE + ptr;
}

fn isValidRange(ptr: usize, len: usize) bool {
    return translate(ptr, len) != null;
}

fn copyFrom(dst: []u8, ptr: usize) bool {
    return hal.copyFromUser(dst, translate(ptr, dst.len) orelse return false);
}

fn copyTo(ptr: usize, src: []const u8) bool {
    return hal.copyToUser(translate(ptr, src.len) orelse return false, src);
}

const user_mem: osntry.UserMem = .{
    .isValidUserRange = isValidRange,
    .copyFromUser = copyFrom,
    .copyToUser = copyTo,
};

// --- Loader ---

pub const LoadError = error{
    InvalidHeader,
    ProgramTooBig,
    TruncatedFile,
    UserCopyFailed,
};

pub fn parseHeader(rec: *const [128]u8) LoadError!Header {
    const h = std.mem.bytesToValue(Header, rec[0..@sizeOf(Header)]);
    if (!std.mem.eql(u8, &h.magic, "M386") or h.version != 1) return error.InvalidHeader;
    if (h.hdr_size < @sizeOf(Header) or h.hdr_size >= rec.len) return error.InvalidHeader;
    if (@as(u64, h.load_off) + h.img_size >= IMAGE_LIMIT) return error.ProgramTooBig;
    if (h.min_kb > TPA_SIZE / 1024) return error.ProgramTooBig;
    if (h.entry_off >= TPA_SIZE) return error.InvalidHeader;
    return h;
}

/// Loads an opened `.386` file into the active program area, which has to be
/// new (all zero), and closes the file. Returns the entry point.
pub fn loadFromOpenFcb(fcb: *[36]u8) (LoadError || osntry.Error)!usize {
    defer _ = osntry.fClose(fcb) catch {};

    const rec = osntry.dmaBuf();
    fcb[FCB_CR] = 0;
    if (try osntry.fReadSeq(fcb) != 0) return error.TruncatedFile;
    const h = try parseHeader(rec);

    var skip: usize = h.hdr_size;
    var dst: usize = h.load_off;
    var left: usize = h.img_size;
    while (true) {
        const n = @min(left, rec.len - skip);
        if (!copyTo(dst, rec[skip..][0..n])) return error.UserCopyFailed;
        dst += n;
        left -= n;
        skip = 0;
        if (left == 0) break;
        if (try osntry.fReadSeq(fcb) != 0) return error.TruncatedFile;
    }
    hal.fenceI();
    return h.entry_off;
}

// --- System calls ---

fn failed(err: osntry.Error, code: isize) osntry.DispatchOutcome {
    return if (osntry.isAbortError(err)) osntry.abortWithCleanup() else .{ .ok = code };
}

/// Answers `INT 0x30` of a `.386` program: `EAX` = function, `EDX` = `info`.
pub fn dispatchSyscall(eax: u32, info: u32) osntry.DispatchOutcome {
    const func: u16 = @truncate(eax); // like LOD386.A, which looks at AX only
    switch (func) {
        13, 15, 17, 18, 31, 221, 240, 241 => {
            const val = special(func, info) catch |err| return failed(err, switch (func) {
                15, 17, 18, 240 => 0xFF,
                else => UNSUPPORTED,
            });
            return .{ .ok = val orelse UNSUPPORTED };
        },
        12 => return .{ .ok = 0x2022 }, // CP/M-386, BDOS 2.2
        228 => {
            const layout: MemLayout = .{};
            return .{ .ok = if (copyTo(info, std.mem.asBytes(&layout))) 0 else UNSUPPORTED };
        },
        // Network interface and consoles of other processors: MON32 answers
        // these with 32-bit numbers, and -1 (NET_ENONE) without an interface.
        242...247 => return .{ .ok = 0xFFFF_FFFF },
        // T-34 to T-40, comm channels: there are none. T-38 says so with 0xFF.
        248 => return .{ .ok = switch ((info >> 16) & 0xFF) {
            38 => 0xFF,
            34...37, 39, 40 => 0,
            else => UNSUPPORTED,
        } },
        249...0xFFFF => return .{ .ok = UNSUPPORTED },
        else => {},
    }
    return switch (osntry.dispatchSyscall(func, info, 0, 0, user_mem)) {
        .ok => |val| .{ .ok = val & 0xFFFF },
        else => |other| other,
    };
}

/// Calls that LOD386.A or the 32-bit layout makes different. Null = bad pointer.
fn special(func: u16, info: u32) osntry.Error!?isize {
    const s = osntry.activeState();
    switch (func) {
        13 => { // DRV_ALLRESET leaves the program's DMA address alone
            try osntry.checkAbort();
            return 0;
        },
        15 => { // F_OPEN: CR = 0xFF counts as 0
            var fcb: [36]u8 = undefined;
            if (!copyFrom(&fcb, info)) return null;
            if (fcb[FCB_CR] == 0xFF) fcb[FCB_CR] = 0;
            const al = try osntry.fOpen(&fcb);
            return if (copyTo(info, &fcb)) al else null;
        },
        17, 18 => { // F_SFIRST, F_SNEXT: EDX is ignored for F_SNEXT
            const fcb = &s.prog386.search_fcb;
            if (func == 17 and !copyFrom(fcb, info)) return null;
            const al = if (func == 17) try osntry.fSearchFirst(fcb) else try osntry.fSearchNext(fcb);
            if (al != 0xFF and !copyTo(s.user_dma_addr, &s.dma_buf)) return null;
            return al;
        },
        31 => {
            const dpb = try currentDpb();
            return if (copyTo(info, std.mem.asBytes(&dpb))) 0 else null;
        },
        221 => {
            for ("\x1B[2J\x1B[H") |ch| try osntry.cWrite(ch);
            return 0;
        },
        240 => {
            var req: LockRange = undefined;
            var fcb: [36]u8 = undefined;
            if (!copyFrom(std.mem.asBytes(&req), info)) return null;
            if (!copyFrom(&fcb, req.fcb_ptr)) return null;
            try osntry.checkAbort();
            if (req.length == 0) return 0; // nothing to do, as in TPCSUP.A
            return try vfs.lockRange(try osntry.currentDrive(), &fcb, req.offset, req.length, req.unlock != 0);
        },
        241 => {
            var req: UserFunc = undefined;
            var buf: [128]u8 = @splat(0);
            if (!copyFrom(std.mem.asBytes(&req), info)) return null;
            if (req.buf_ptr != 0 and !copyFrom(&buf, req.buf_ptr)) return null;
            var native: osntry.TdosUserFunc = .{
                .route_ch = req.route_ch,
                .func_bl = req.func_bl,
                .arg_bh = req.arg_bh,
                .dx = req.dx,
            };
            const ax = try osntry.tdosUserFunc(&native, if (req.buf_ptr != 0) &buf else null);
            req.ax_out = native.ax_out;
            req.bx_out = native.bx_out;
            req.cx_out = native.cx_out;
            req.dx_out = native.dx_out;
            if (req.buf_ptr != 0 and !copyTo(req.buf_ptr, &buf)) return null;
            return if (copyTo(info, std.mem.asBytes(&req))) ax else null;
        },
        else => unreachable,
    }
}

fn currentDpb() osntry.Error!Dpb {
    try osntry.checkAbort();
    const drv = try osntry.currentDrive();
    const alloc = try vfs.allocInfo(drv);
    // T-20: a local drive reports what tdfsd does, 32 sectors of 512 bytes
    var phys: netreq.Regs = .{ .cl = 20, .dl = drv, .al = 2, .bl = 32 };
    if (vfs.isLocalDrive(drv)) {
        phys.cl = 0;
    } else {
        try netreq.callTFunction(&phys, null, null, null);
    }
    return buildDpb(
        alloc,
        phys.al,
        @as(u16, phys.bl) | (@as(u16, phys.bh) << 8),
        @as(u16, phys.cl) | (@as(u16, phys.ch) << 8),
    );
}

/// The arithmetic of `DPBFCN` in `CPMSUP.A`, except that EXM is halved with a
/// shift: its `ROR` sets bit 7 for 2 KB and larger blocks.
pub fn buildDpb(alloc: vfs.AllocInfo, sector_code: u8, sectors_per_track: u16, reserved_tracks: u16) Dpb {
    const bsh: u3 = @truncate(alloc.blksiz);
    const blm: u8 = @intCast((@as(u16, 1) << bsh) - 1);
    const dsm = alloc.total_blks -% 1;
    var exm = std.math.rotr(u8, blm, 3) & 0x0F;
    if (dsm > 0xFF) exm >>= 1;
    const dir_bits: u5 = @min(alloc.dirblks, 16);
    return .{
        .spt = @truncate(@as(u32, sectors_per_track) << @min(sector_code, 7)),
        .bsh = bsh,
        .blm = blm,
        .exm = exm,
        .dsm = dsm,
        .drm = @as(u16, @truncate(@as(u32, alloc.dirblks) << (@as(u5, bsh) + 2))) -% 1,
        .al = @truncate(@as(u32, 0xFFFF_0000) >> dir_bits),
        .off = reserved_tracks,
    };
}

// --- Host unit tests ---

test "parseHeader accepts M386 v1 and rejects what LOD386.A rejects" {
    var rec: [128]u8 = @splat(0);
    const good: Header = .{
        .magic = "M386".*,
        .version = 1,
        .hdr_size = 32,
        .flags = 0,
        .load_off = 0x100,
        .img_size = 0x1000,
        .entry_off = 0x100,
        .min_kb = 64,
        .reserved = @splat(0),
    };
    const put = struct {
        fn put(r: *[128]u8, h: Header) *const [128]u8 {
            @memcpy(r[0..32], std.mem.asBytes(&h));
            return r;
        }
    }.put;
    try std.testing.expectEqual(@as(u32, 0x100), (try parseHeader(put(&rec, good))).entry_off);

    var h = good;
    h.magic[0] = 'N';
    try std.testing.expectError(error.InvalidHeader, parseHeader(put(&rec, h)));
    h = good;
    h.version = 2;
    try std.testing.expectError(error.InvalidHeader, parseHeader(put(&rec, h)));
    for ([_]u8{ 0, 31, 128, 255 }) |size| {
        h = good;
        h.hdr_size = size;
        try std.testing.expectError(error.InvalidHeader, parseHeader(put(&rec, h)));
    }
    h = good;
    h.img_size = 0x001F_0000 - 0x100;
    try std.testing.expectError(error.ProgramTooBig, parseHeader(put(&rec, h)));
    h.img_size -= 1;
    _ = try parseHeader(put(&rec, h));
    h.load_off = 0xFFFF_FFFF;
    try std.testing.expectError(error.ProgramTooBig, parseHeader(put(&rec, h)));
    h = good;
    h.min_kb = 2049;
    try std.testing.expectError(error.ProgramTooBig, parseHeader(put(&rec, h)));
    h = good;
    h.entry_off = 0x0020_0000;
    try std.testing.expectError(error.InvalidHeader, parseHeader(put(&rec, h)));
}

test "translate keeps pointers inside the 2 MB" {
    try std.testing.expectEqual(@as(?usize, 0x40_0000), translate(0, 1));
    try std.testing.expectEqual(@as(?usize, 0x5F_FFFF), translate(0x1F_FFFF, 1));
    try std.testing.expectEqual(@as(?usize, null), translate(0x1F_FFFF, 2));
    try std.testing.expectEqual(@as(?usize, null), translate(0x20_0000, 1));
    try std.testing.expectEqual(@as(?usize, null), translate(0xFFFF_FFFF, 1));
    try std.testing.expectEqual(@as(?usize, null), translate(0xFFFF_FFFF, std.math.maxInt(usize)));
}

test "buildDpb" {
    // 4 KB blocks, 1000 of them, 2 for the directory
    const dpb = buildDpb(.{ .blksiz = 5, .dirblks = 2, .total_blks = 1000, .free_blks = 0 }, 2, 32, 1);
    try std.testing.expectEqual(@as(u16, 128), dpb.spt);
    try std.testing.expectEqual(@as(u8, 5), dpb.bsh);
    try std.testing.expectEqual(@as(u8, 31), dpb.blm);
    try std.testing.expectEqual(@as(u8, 1), dpb.exm);
    try std.testing.expectEqual(@as(u16, 999), dpb.dsm);
    try std.testing.expectEqual(@as(u16, 255), dpb.drm);
    try std.testing.expectEqual(@as(u16, 0xC000), dpb.al);
    try std.testing.expectEqual(@as(u16, 1), dpb.off);
    // 1 KB blocks, 200 of them: EXM 0
    try std.testing.expectEqual(@as(u8, 0), buildDpb(.{ .blksiz = 3, .dirblks = 1, .total_blks = 200, .free_blks = 0 }, 0, 26, 2).exm);
}
