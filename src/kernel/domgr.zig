//! TurboDOS Do-File Manager (`DOMGR`).
//!
//! Pure arch-free kernel module implementing `DOCONI`, `ADFFCN` (`T-16`),
//! `DOCNCL`, and `CKDOST` matching `TurboDOS86/DOMGR.A`:
//! - Maintains the active do-file and a nesting stack of outer do-files
//!   (up to `MAX_DEPTH = 16` nested levels; invoked via syscall `249` / `T-16`).
//! - Feeds characters from the active do-file to `conmgr` when no real key is
//!   waiting, skipping `LF` (`0x0A`) and `NUL` (`0x00`).
//! - On `Ctrl-Z` (`0x1A`) or `C-20` EOF/read error, closes the active FCB, pops
//!   any outer do-file from the stack, requests saved command-line restoration
//!   via `cmdint.setRestoreFlag()` (`SETCBF`), and returns `CR` (`0x0D`).
//! - Uses injectable `Ops` so host unit tests exercise all state transitions.

const std = @import("std");
const builtin = @import("builtin");

const netreq = if (builtin.is_test) struct {} else @import("netreq.zig");
const vfs = if (builtin.is_test) struct {} else @import("vfs.zig");
const cmdint = if (builtin.is_test) struct {} else @import("cmdint.zig");

pub const MAX_DEPTH: usize = 16;

pub const DoFrame = struct {
    fcb: [36]u8 = @splat(0),
    buf: [128]u8 = @splat(0),
    unread: u8 = 0,
    drive: u8 = 0,
    user: u8 = 0,
    opened: bool = false,

    fn isOn(self: *const DoFrame, drv: u8) bool {
        const d = self.fcb[0] & 0x1F;
        return self.opened and (if (d == 0) self.drive else d - 1) == drv;
    }
};

pub const Ops = struct {
    currentDrive: *const fn () u8,
    currentUser: *const fn () u8,
    setUser: *const fn (user: u8) void,
    fcbOpen: *const fn (cur_drv: u8, fcb: *[36]u8) u8,
    fcbReadSeq: *const fn (cur_drv: u8, fcb: *[36]u8, dma_out: *[128]u8) u8,
    fcbClose: *const fn (cur_drv: u8, fcb: *[36]u8) u8,
    saveCommandLine: *const fn () bool,
    clearSavedLines: *const fn () void,
    setRestoreFlag: *const fn () void,
};

pub const DoManager = struct {
    ops: Ops,
    active: DoFrame = .{},
    has_active: bool = false,
    stack: [MAX_DEPTH]DoFrame = @splat(.{}),
    stack_len: usize = 0,

    pub fn init(ops: Ops) DoManager {
        return .{ .ops = ops };
    }

    pub fn isActive(self: *const DoManager) bool {
        return self.has_active;
    }

    /// If a do-file that is still open is on this drive.
    pub fn usesDrive(self: *const DoManager, drv: u8) bool {
        if (self.has_active and self.active.isOn(drv)) return true;
        for (self.stack[0..self.stack_len]) |*frame| if (frame.isOn(drv)) return true;
        return false;
    }

    fn withFrameUser(self: *const DoManager, frame: *const DoFrame) u8 {
        const saved = self.ops.currentUser();
        if (saved != frame.user) {
            self.ops.setUser(frame.user);
        }
        return saved;
    }

    fn restoreFrameUser(self: *const DoManager, frame: *const DoFrame, saved: u8) void {
        if (saved != frame.user) {
            self.ops.setUser(saved);
        }
    }

    fn closeFrame(self: *DoManager, frame: *DoFrame) void {
        if (!frame.opened) return;
        const saved = self.withFrameUser(frame);
        defer self.restoreFrameUser(frame, saved);
        _ = self.ops.fcbClose(frame.drive, &frame.fcb);
        frame.opened = false;
    }

    /// Cancels and closes the active do-file and every stacked outer do-file (`DOCNCL`).
    pub fn cancelAll(self: *DoManager) void {
        if (self.has_active) {
            self.closeFrame(&self.active);
            self.active = .{};
            self.has_active = false;
        }
        while (self.stack_len > 0) {
            self.stack_len -= 1;
            self.closeFrame(&self.stack[self.stack_len]);
            self.stack[self.stack_len] = .{};
        }
    }

    fn failActivate(self: *DoManager) u8 {
        self.cancelAll();
        self.ops.clearSavedLines();
        return 0xFF;
    }

    /// Activates a do-file from a 12-byte FCB header (`ADFFCN`).
    /// Returns `0` on success, `0xFF` on failure (cancelling all do-files and saved lines).
    pub fn activate(self: *DoManager, fcb12: *const [12]u8) u8 {
        if (!self.ops.saveCommandLine()) {
            return self.failActivate();
        }
        if (self.has_active) {
            if (self.stack_len >= self.stack.len) {
                return self.failActivate();
            }
            self.stack[self.stack_len] = self.active;
            self.stack_len += 1;
            self.active = .{};
            self.has_active = false;
        }

        var frame: DoFrame = .{
            .drive = self.ops.currentDrive(),
            .user = self.ops.currentUser(),
        };
        @memcpy(frame.fcb[0..12], fcb12);
        // Open read-only (f6' = bit 7 of byte 6) so shared/R-O .DO files open cleanly.
        frame.fcb[6] |= 0x80;

        const rc = self.ops.fcbOpen(frame.drive, &frame.fcb);
        if (rc != 0) {
            return self.failActivate();
        }
        frame.opened = true;
        frame.unread = 0;
        self.active = frame;
        self.has_active = true;
        return 0;
    }

    /// Returns the next character from the active do-file (`DOCONI`).
    /// Skips `LF` (`0x0A`) and `NUL` (`0x00`); on `0x1A` or EOF/read error, closes
    /// the active FCB, pops any outer do-file, calls `setRestoreFlag()`, and returns `CR`.
    pub fn nextChar(self: *DoManager) u8 {
        while (self.has_active) {
            if (self.active.unread == 0) {
                const saved = self.withFrameUser(&self.active);
                const rc = self.ops.fcbReadSeq(self.active.drive, &self.active.fcb, &self.active.buf);
                self.restoreFrameUser(&self.active, saved);
                self.active.unread = 128;
                if (rc != 0) {
                    self.active.buf[0] = 0x1A;
                }
            }

            const idx: usize = 128 - @as(usize, self.active.unread);
            self.active.unread -= 1;
            const ch = self.active.buf[idx];

            if (ch == 0x0A or ch == 0x00) {
                continue;
            }
            if (ch == 0x1A) {
                self.closeFrame(&self.active);
                if (self.stack_len > 0) {
                    self.stack_len -= 1;
                    self.active = self.stack[self.stack_len];
                    self.stack[self.stack_len] = .{};
                    self.has_active = true;
                } else {
                    self.active = .{};
                    self.has_active = false;
                }
                self.ops.setRestoreFlag();
                return 0x0D;
            }
            return ch;
        }
        return 0x0D;
    }
};

fn kernelCurrentDrive() u8 {
    return (netreq.currentSession() catch return 0).current_drive;
}

fn kernelCurrentUser() u8 {
    return (netreq.currentSession() catch return 0).user;
}

fn kernelCurrentCompat() u8 {
    return (netreq.currentSession() catch return 0x80).compat;
}

fn kernelSetUser(user: u8) void {
    netreq.setUser(user) catch {};
}

fn kernelFcbOpen(cur_drv: u8, fcb: *[36]u8) u8 {
    var regs: netreq.Regs = .{ .cl = 15 };
    vfs.setKernelOpenMode(true);
    defer vfs.setKernelOpenMode(false);
    vfs.fcbOp(15, cur_drv, kernelCurrentUser(), kernelCurrentCompat(), &regs, fcb, null, null) catch return 0xFF;
    return regs.al;
}

fn kernelFcbReadSeq(cur_drv: u8, fcb: *[36]u8, dma_out: *[128]u8) u8 {
    var regs: netreq.Regs = .{ .cl = 20 };
    vfs.fcbOp(20, cur_drv, kernelCurrentUser(), kernelCurrentCompat(), &regs, fcb, null, dma_out) catch return 0xFF;
    return regs.al;
}

fn kernelFcbClose(cur_drv: u8, fcb: *[36]u8) u8 {
    var regs: netreq.Regs = .{ .cl = 16 };
    vfs.fcbOp(16, cur_drv, kernelCurrentUser(), kernelCurrentCompat(), &regs, fcb, null, null) catch return 0xFF;
    return regs.al;
}

fn kernelSaveCommandLine() bool {
    return cmdint.saveCommandLine();
}

fn kernelClearSavedLines() void {
    cmdint.clearSavedLines();
}

fn kernelSetRestoreFlag() void {
    cmdint.setRestoreFlag();
}

pub const kernel_ops: Ops = .{
    .currentDrive = kernelCurrentDrive,
    .currentUser = kernelCurrentUser,
    .setUser = kernelSetUser,
    .fcbOpen = kernelFcbOpen,
    .fcbReadSeq = kernelFcbReadSeq,
    .fcbClose = kernelFcbClose,
    .saveCommandLine = kernelSaveCommandLine,
    .clearSavedLines = kernelClearSavedLines,
    .setRestoreFlag = kernelSetRestoreFlag,
};

fn noopU8() u8 {
    return 0;
}
fn noopSetU8(_: u8) void {}
fn noopFcb(_: u8, _: *[36]u8) u8 {
    return 0xFF;
}
fn noopFcbDma(_: u8, _: *[36]u8, _: *[128]u8) u8 {
    return 0xFF;
}
fn noopBool() bool {
    return false;
}
fn noopVoid() void {}

const test_noop_ops: Ops = .{
    .currentDrive = noopU8,
    .currentUser = noopU8,
    .setUser = noopSetU8,
    .fcbOpen = noopFcb,
    .fcbReadSeq = noopFcbDma,
    .fcbClose = noopFcb,
    .saveCommandLine = noopBool,
    .clearSavedLines = noopVoid,
    .setRestoreFlag = noopVoid,
};

pub fn kernelOps() Ops {
    return if (builtin.is_test) test_noop_ops else kernel_ops;
}

pub fn initKernelManager() DoManager {
    return DoManager.init(kernelOps());
}

var default_mgr: DoManager = initKernelManager();
pub const ManagerProvider = *const fn () ?*DoManager;
var mgr_provider: ?ManagerProvider = null;

pub fn setManagerProvider(p: ?ManagerProvider) void {
    mgr_provider = p;
}

fn activeMgr() *DoManager {
    return if (mgr_provider) |f| (f() orelse &default_mgr) else &default_mgr;
}

pub fn isActive() bool {
    return activeMgr().isActive();
}

pub fn usesDrive(drv: u8) bool {
    return activeMgr().usesDrive(drv);
}

pub fn cancelAll() void {
    activeMgr().cancelAll();
}

pub fn activate(fcb12: *const [12]u8) u8 {
    return activeMgr().activate(fcb12);
}

pub fn nextChar() u8 {
    return activeMgr().nextChar();
}

// --- Host unit tests ---

const MockFile = struct {
    name11: [11]u8,
    data: []const u8,
    fail_read_at_rec: ?usize = null,
};

const MockEnv = struct {
    files: [32]MockFile = undefined,
    file_count: usize = 0,
    cur_drive: u8 = 0,
    cur_user: u8 = 0,
    save_ok: bool = true,
    save_calls: usize = 0,
    clear_calls: usize = 0,
    restore_calls: usize = 0,
    close_calls: usize = 0,
    last_read_drives: [16]u8 = @splat(0),
    last_read_users: [16]u8 = @splat(0),
    read_call_count: usize = 0,
    open_Positions: [32]usize = @splat(0),

    fn reset(self: *MockEnv) void {
        self.* = .{};
    }

    fn addFile(self: *MockEnv, name11: *const [11]u8, data: []const u8) void {
        self.files[self.file_count] = .{ .name11 = name11.*, .data = data };
        self.file_count += 1;
    }

    fn findFile(self: *const MockEnv, fcb: *const [36]u8) ?usize {
        var clean: [11]u8 = undefined;
        for (0..11) |i| clean[i] = fcb[1 + i] & 0x7F;
        for (0..self.file_count) |i| {
            if (std.mem.eql(u8, &self.files[i].name11, &clean)) return i;
        }
        return null;
    }
};

var mock_env: MockEnv = .{};

fn mockCurDrive() u8 {
    return mock_env.cur_drive;
}
fn mockCurUser() u8 {
    return mock_env.cur_user;
}
fn mockSetUser(u: u8) void {
    mock_env.cur_user = u;
}
fn mockOpen(_: u8, fcb: *[36]u8) u8 {
    const idx = mock_env.findFile(fcb) orelse return 0xFF;
    fcb[35] = @intCast(idx);
    mock_env.open_Positions[idx] = 0;
    return 0;
}
fn mockReadSeq(cur_drv: u8, fcb: *[36]u8, dma_out: *[128]u8) u8 {
    if (mock_env.read_call_count < mock_env.last_read_drives.len) {
        mock_env.last_read_drives[mock_env.read_call_count] = cur_drv;
        mock_env.last_read_users[mock_env.read_call_count] = mock_env.cur_user;
        mock_env.read_call_count += 1;
    }
    const idx = fcb[35];
    const file = &mock_env.files[idx];
    const pos = mock_env.open_Positions[idx];
    const rec = pos / 128;
    if (file.fail_read_at_rec) |bad_rec| {
        if (rec == bad_rec) return 0xFF;
    }
    if (pos >= file.data.len) return 1;
    const end = @min(pos + 128, file.data.len);
    const chunk = file.data[pos..end];
    @memcpy(dma_out[0..chunk.len], chunk);
    if (chunk.len < 128) {
        @memset(dma_out[chunk.len..128], 0x1A);
    }
    mock_env.open_Positions[idx] = end;
    return 0;
}
fn mockClose(_: u8, _: *[36]u8) u8 {
    mock_env.close_calls += 1;
    return 0;
}
fn mockSaveLine() bool {
    mock_env.save_calls += 1;
    return mock_env.save_ok;
}
fn mockClearLines() void {
    mock_env.clear_calls += 1;
}
fn mockSetRestore() void {
    mock_env.restore_calls += 1;
}

const mock_ops: Ops = .{
    .currentDrive = mockCurDrive,
    .currentUser = mockCurUser,
    .setUser = mockSetUser,
    .fcbOpen = mockOpen,
    .fcbReadSeq = mockReadSeq,
    .fcbClose = mockClose,
    .saveCommandLine = mockSaveLine,
    .clearSavedLines = mockClearLines,
    .setRestoreFlag = mockSetRestore,
};

fn readAllDoLine(dm: *DoManager, out: []u8) usize {
    var i: usize = 0;
    while (i < out.len) {
        const c = dm.nextChar();
        if (c == 0x0D) return i;
        out[i] = c;
        i += 1;
    }
    return i;
}

test "domgr reads multi-record file, skips LF and NUL, handles file without CRLF" {
    mock_env.reset();
    var big_data: [300]u8 = undefined;
    @memset(&big_data, 'A');
    big_data[5] = 0x00; // NUL skipped
    big_data[6] = 0x0A; // LF skipped
    big_data[128] = '\r'; // splits line at record boundary
    big_data[129] = '\n';
    // No trailing CR/LF at byte 300!
    mock_env.addFile("BIG     DO ", &big_data);

    var dm = DoManager.init(mock_ops);
    try std.testing.expect(!dm.isActive());

    var fcb12: [12]u8 = @splat(0);
    @memcpy(fcb12[1..12], "BIG     DO ");
    try std.testing.expectEqual(@as(u8, 0), dm.activate(&fcb12));
    try std.testing.expect(dm.isActive());
    try std.testing.expectEqual(@as(usize, 1), mock_env.save_calls);

    var line1: [256]u8 = undefined;
    const len1 = readAllDoLine(&dm, &line1);
    try std.testing.expectEqual(@as(usize, 126), len1);
    try std.testing.expect(dm.isActive());

    var line2: [256]u8 = undefined;
    const len2 = readAllDoLine(&dm, &line2);
    try std.testing.expectEqual(@as(usize, 170), len2);
    // EOF on 300-byte file without trailing CR/LF closed it and returned CR + setRestoreFlag!
    try std.testing.expect(!dm.isActive());
    try std.testing.expectEqual(@as(usize, 1), mock_env.close_calls);
    try std.testing.expectEqual(@as(usize, 1), mock_env.restore_calls);
}

test "domgr nesting preserves drive and user per frame and resumes outer" {
    mock_env.reset();
    mock_env.cur_drive = 0;
    mock_env.cur_user = 0;
    mock_env.addFile("OUTER   DO ", "CMD1\r\nCMD2\r\n");
    mock_env.addFile("INNER   DO ", "IN1\r\n");

    var dm = DoManager.init(mock_ops);
    var outer_fcb: [12]u8 = @splat(0);
    @memcpy(outer_fcb[1..12], "OUTER   DO ");
    try std.testing.expectEqual(@as(u8, 0), dm.activate(&outer_fcb));

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("CMD1", buf[0..readAllDoLine(&dm, &buf)]);

    // Simulate switching drive and user before activating INNER.DO
    mock_env.cur_drive = 2;
    mock_env.cur_user = 5;
    var inner_fcb: [12]u8 = @splat(0);
    @memcpy(inner_fcb[1..12], "INNER   DO ");
    try std.testing.expectEqual(@as(u8, 0), dm.activate(&inner_fcb));
    try std.testing.expectEqualStrings("IN1", buf[0..readAllDoLine(&dm, &buf)]);
    // EOF of INNER.DO restores OUTER.DO
    try std.testing.expectEqual(@as(usize, 0), readAllDoLine(&dm, &buf));
    try std.testing.expect(dm.isActive());
    try std.testing.expectEqual(@as(usize, 1), mock_env.close_calls);
    try std.testing.expectEqual(@as(usize, 1), mock_env.restore_calls);

    // Outer continues under drive 0, user 0, even while global drive=2, user=5
    try std.testing.expectEqualStrings("CMD2", buf[0..readAllDoLine(&dm, &buf)]);
    try std.testing.expectEqual(@as(u8, 0), mock_env.last_read_drives[2]);
    try std.testing.expectEqual(@as(u8, 0), mock_env.last_read_users[2]);
    // Outer finishes
    try std.testing.expectEqual(@as(usize, 0), readAllDoLine(&dm, &buf));
    try std.testing.expect(!dm.isActive());
    try std.testing.expectEqual(@as(usize, 2), mock_env.close_calls);
    try std.testing.expectEqual(@as(u8, 5), mock_env.cur_user);
}

test "domgr handles read error, cancelAll, missing file, save failure, and stack overflow" {
    // 1. Read error mid-file closes and pops cleanly
    mock_env.reset();
    var two_recs: [200]u8 = @splat('B');
    two_recs[3] = '\r';
    two_recs[4] = '\n';
    mock_env.addFile("ERR     DO ", &two_recs);
    mock_env.files[0].fail_read_at_rec = 1;

    var dm = DoManager.init(mock_ops);
    var fcb: [12]u8 = @splat(0);
    @memcpy(fcb[1..12], "ERR     DO ");
    try std.testing.expectEqual(@as(u8, 0), dm.activate(&fcb));
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("BBB", buf[0..readAllDoLine(&dm, &buf)]);
    // Remaining 123 bytes of rec 0, then rec 1 fails -> 0x1A -> close + CR
    try std.testing.expectEqual(@as(usize, 123), readAllDoLine(&dm, &buf));
    try std.testing.expect(!dm.isActive());
    try std.testing.expectEqual(@as(usize, 1), mock_env.close_calls);
    try std.testing.expectEqual(@as(usize, 1), mock_env.restore_calls);

    // 2. cancelAll closes both active and stacked FCBs
    mock_env.reset();
    mock_env.addFile("A       DO ", "X\r\n");
    dm = DoManager.init(mock_ops);
    @memcpy(fcb[1..12], "A       DO ");
    try std.testing.expectEqual(@as(u8, 0), dm.activate(&fcb));
    try std.testing.expectEqual(@as(u8, 0), dm.activate(&fcb));
    try std.testing.expectEqual(@as(u8, 0), dm.activate(&fcb));
    dm.cancelAll();
    try std.testing.expect(!dm.isActive());
    try std.testing.expectEqual(@as(usize, 3), mock_env.close_calls);

    // 3. Missing file cancels outer do-file and clears saved lines
    mock_env.reset();
    mock_env.addFile("A       DO ", "X\r\n");
    dm = DoManager.init(mock_ops);
    try std.testing.expectEqual(@as(u8, 0), dm.activate(&fcb));
    var missing: [12]u8 = @splat(0);
    @memcpy(missing[1..12], "MISSING DO ");
    try std.testing.expectEqual(@as(u8, 0xFF), dm.activate(&missing));
    try std.testing.expect(!dm.isActive());
    try std.testing.expectEqual(@as(usize, 1), mock_env.close_calls);
    try std.testing.expectEqual(@as(usize, 1), mock_env.clear_calls);

    // 4. saveCommandLine failure cancels everything
    mock_env.reset();
    mock_env.addFile("A       DO ", "X\r\n");
    dm = DoManager.init(mock_ops);
    try std.testing.expectEqual(@as(u8, 0), dm.activate(&fcb));
    mock_env.save_ok = false;
    try std.testing.expectEqual(@as(u8, 0xFF), dm.activate(&fcb));
    try std.testing.expect(!dm.isActive());
    try std.testing.expectEqual(@as(usize, 1), mock_env.clear_calls);

    // 5. Stack overflow (> MAX_DEPTH) cancels everything and clears saved lines
    mock_env.reset();
    mock_env.addFile("A       DO ", "X\r\n");
    dm = DoManager.init(mock_ops);
    for (0..MAX_DEPTH + 1) |_| {
        try std.testing.expectEqual(@as(u8, 0), dm.activate(&fcb));
    }
    try std.testing.expectEqual(@as(u8, 0xFF), dm.activate(&fcb));
    try std.testing.expect(!dm.isActive());
    try std.testing.expectEqual(@as(usize, MAX_DEPTH + 1), mock_env.close_calls);
    try std.testing.expectEqual(@as(usize, 1), mock_env.clear_calls);
}
