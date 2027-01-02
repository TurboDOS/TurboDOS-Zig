//! TurboDOS Network Requester (`NETREQ`)
//!
//! Strictly CPU- and board-independent: relies only on `hal`, `dspchr`,
//! `sysgen_par`, `link_v3`, `msgfmt`, and `netmgr`.
//!
//! Implements `PRCREQ`, `PRCREP`, `GETREP`, `NOTESV`, and `RSTFCN` matching
//! `TurboDOS86/NETREQ.A`:
//! - Builds 19..184-byte request frames (`MsgHeader` + `MsgRegs` + optional
//!   37-byte FCB part + optional 128-byte record).
//! - Resolves remote drives/printers/queues/DEFDID via `sysgen_par.readConfig()`.
//! - Maintains per-process contacted server list (`NOTESV` sets `FCD_FIRST`;
//!   `resetSession()` / `T-0` sends `FCD_LAST` to every contacted server).
//! - Handles 11-byte `SVABRT` -> `error.ServerAbort` and 20-byte `SVERR`
//!   remote disk error report -> operator callback (`'R'`/`'I'`/`'A'`) ->
//!   12-byte response -> waits for real reply.
//! - `PRCREP` unpacks returned registers, copies 35 FCB bytes to `fcb[1..36]`
//!   while preserving `fcb[0]`, and copies optional 128-byte DMA record.
//! - A server that stops answering while a program uses one of its drives is a
//!   drive that is not ready: `Not Ready Error, Drive X [Retry, Abort]`. In
//!   `NETREQ.A` such a call ends with `AL = 0xFF`, which to most programs means
//!   "no more files" or "file not found".

const std = @import("std");
const builtin = @import("builtin");

const hal = if (builtin.is_test) TestHal else @import("hal");
const dspchr = if (builtin.is_test) TestDspchr else @import("dspchr.zig");
const sysgen_par = @import("sysgen_par.zig");
const netdir = @import("netdir.zig");
const longname = @import("fs/longname.zig");
const link_v3 = if (builtin.is_test) TestLink else @import("link_v3.zig");
const msgfmt = @import("msgfmt.zig");
const netmgr = if (builtin.is_test) TestNetMgr else @import("netmgr.zig");

/// False in a single-user system (`STDSINGL`): then there is no server to ask, and
/// requests for one end with `error.NotRemoteFunction`.
pub const has_network = builtin.is_test or @import("build_options").has_network;

/// Whether work that may need the server can begin.
pub fn isReady() bool {
    return !has_network or link_v3.isUp();
}

pub const Error = error{
    InvalidDrive,
    InvalidDevice,
    LocalDevice,
    NotRemoteFunction,
    NotImplemented,
    SessionTableFull,
    MissingFcb,
    MissingRecord,
    InvalidReply,
    ServerAbort,
    NotInitialized,
    LinkDown,
    InvalidLength,
    BufferTooSmall,
    MailboxFull,
    PeerCrashed,
    PeerRestarted,
    TxFailed,
    EpochOver,
};

pub const Regs = struct {
    al: u8 = 0,
    cl: u8 = 0,
    ch: u8 = 0,
    dl: u8 = 0,
    dh: u8 = 0,
    bl: u8 = 0,
    bh: u8 = 0,
};

/// 8-byte error payload in a 20-byte `SVERR` reply (`NETSVC.A` / `NETREQ.A`).
pub const DiskErrorInfo = extern struct {
    err_type: u8,
    drive: u8,
    track: u16 align(1),
    sector: u16 align(1),
    count: u16 align(1),
};

comptime {
    if (@sizeOf(DiskErrorInfo) != 8) @compileError("DiskErrorInfo must be 8 bytes");
}

/// Operator prompt callback for 20-byte `SVERR` remote disk error reports.
/// Must return `'R'` (retry), `'I'` (ignore), or `'A'` (abort).
pub const DiskErrorHandler = *const fn (info: *const DiskErrorInfo, server_node: u16) u8;

/// The search (C-17) whose matches the server hands out with C-18. The server
/// loses its place when it restarts or gives up this machine, and would then
/// answer C-18 with "no more files".
const Search = struct {
    active: bool = false,
    lost: bool = false,
    did: u16 = 0,
    /// `link_v3.crashEpoch()` before C-17 was sent.
    epoch: u64 = 0,
    fcb: [36]u8 = @splat(0),
    current_drive: u8 = 0,
    user: u8 = 0,
    /// Matches handed out so far, and the last of them.
    count: u32 = 0,
    last: [32]u8 = @splat(0),

    fn note(self: *Search, al: u8, rec: *const [128]u8) void {
        if (al > 3) return;
        self.count += 1;
        @memcpy(&self.last, rec[@as(usize, al) * 32 ..][0..32]);
    }
};

pub const ServerEntry = struct {
    did: u16 = 0,
    oid: u16 = 0,
    opr: u8 = 0,
    lvl: u8 = 0,
};

const MAX_SERVERS: usize = 8;
const MAX_SESSIONS: usize = 16;

pub const Session = struct {
    in_use: bool = false,
    pid: u8 = 0,
    user: u8 = 0,
    logged_on: bool = true,
    /// Since the last log-off no new command has begun (`logon`).
    logged_off: bool = false,
    /// Goes up with each log-on and log-off.
    log_count: u32 = 0,
    privileged: bool = true,
    compat: u8 = 0x80,
    current_drive: u8 = 0,
    /// The drives as this session sees them. `DSKAST` is the machine's table, for the disks.
    drives: [16]sysgen_par.DevAstEntry = @splat(.invalid),
    /// The user areas a normal user may change to, one bit each.
    areas: u32 = 0,
    /// `SRHDRV` for this session.
    srhdrv: u8 = 0,
    servers: [MAX_SERVERS]ServerEntry = @splat(.{}),
    server_count: usize = 0,
    /// A system call of a program is being worked on, so there is somebody to ask.
    in_program_call: bool = false,
    search: Search = .{},

    pub fn initFromConfig(pid: u8, cfg: sysgen_par.SysConfig) Session {
        const priv = (cfg.autusr & 0x80) != 0;
        const user_num: u8 = if (cfg.autusr == 0xFF) 0 else (cfg.autusr & 0x1F);
        return .{
            .in_use = true,
            .pid = pid,
            .user = user_num,
            .logged_on = (cfg.autusr != 0xFF),
            .privileged = priv,
            .compat = cfg.compat,
            .current_drive = 0,
            .drives = cfg.dskast,
            .srhdrv = cfg.srhdrv,
        };
    }

    /// The drives, user areas and search drive a session begins with.
    pub fn resetTables(self: *Session) void {
        const cfg = sysgen_par.readConfig();
        self.drives = cfg.dskast;
        self.areas = 0;
        self.srhdrv = cfg.srhdrv;
    }

    pub fn mayUseArea(self: *const Session, user: u8) bool {
        return self.privileged or (user < 32 and self.areas & @as(u32, 1) << @intCast(user) != 0);
    }

    pub fn noteServer(self: *Session, entry: ServerEntry) bool {
        for (self.servers[0..self.server_count]) |s| {
            if (s.did == entry.did and s.oid == entry.oid and s.opr == entry.opr and s.lvl == entry.lvl) {
                return false; // already contacted
            }
        }
        if (self.server_count < MAX_SERVERS) {
            self.servers[self.server_count] = entry;
            self.server_count += 1;
            return true; // first message to this server
        }
        return false; // table full: cannot track, do not set FCD_FIRST
    }

    pub fn forgetServer(self: *Session, did: u16) void {
        if (self.search.did == did) self.search.lost = true;
        netdir.serverLost(self.pid, did);
        var i: usize = 0;
        while (i < self.server_count) {
            if (self.servers[i].did == did) {
                self.server_count -= 1;
                self.servers[i] = self.servers[self.server_count];
            } else {
                i += 1;
            }
        }
    }
};

pub const DeviceTarget = union(enum) {
    invalid,
    local: u8,
    remote: struct {
        unit: u8,
        did: u16,
    },
};

pub const SessionProvider = *const fn () ?*Session;

var sessions: [MAX_SESSIONS]Session = @splat(.{});
var session_provider: ?SessionProvider = null;
var disk_error_handler: ?DiskErrorHandler = null;

pub fn setSessionProvider(p: ?SessionProvider) void {
    session_provider = p;
}

pub fn init() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    sessions = @splat(.{});
    session_provider = null;
    disk_error_handler = null;
    dspchr.setProcessExitHook(releaseSession);
}

pub fn releaseSession(pid: u8) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    for (&sessions) |*s| {
        if (s.in_use and s.pid == pid) {
            s.* = .{};
            return;
        }
    }
}

pub fn activeSessionCount() usize {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    var count: usize = 0;
    for (&sessions) |*s| {
        if (s.in_use) count += 1;
    }
    return count;
}

pub fn setDiskErrorHandler(handler: ?DiskErrorHandler) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    disk_error_handler = handler;
}

/// Invokes the registered console disk-error prompt callback (if any).
/// Local disk backends pass `server_node = 0xFFFF` (matching TurboDOS `DSKERR`).
pub fn promptDiskError(info: *const DiskErrorInfo, server_node: u16) ?u8 {
    const handler = blk: {
        const irq = hal.disableInterrupts();
        defer hal.restoreInterrupts(irq);
        break :blk disk_error_handler;
    };
    return if (handler) |cb| cb(info, server_node) else null;
}

pub fn isPrivileged() bool {
    return (currentSession() catch return false).privileged;
}

pub fn currentSession() Error!*Session {
    if (session_provider) |f| {
        if (f()) |s| {
            const irq = hal.disableInterrupts();
            defer hal.restoreInterrupts(irq);
            if (!s.in_use) {
                s.* = Session.initFromConfig(dspchr.currentPid(), sysgen_par.readConfig());
            }
            return s;
        }
    }
    const pid = dspchr.currentPid();
    return sessionForPid(pid);
}

pub fn sessionForPid(pid: u8) Error!*Session {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    for (&sessions) |*s| {
        if (s.in_use and s.pid == pid) return s;
    }
    const cfg = sysgen_par.readConfig();
    for (&sessions) |*s| {
        if (!s.in_use) {
            s.* = Session.initFromConfig(pid, cfg);
            return s;
        }
    }
    return error.SessionTableFull;
}

pub fn setCurrentDrive(drv: u8) Error!void {
    (try currentSession()).current_drive = drv & 0x0F;
}

pub fn setUser(user: u8) Error!void {
    (try currentSession()).user = user & msgfmt.USR_NUM_MASK;
}

pub fn setCompat(compat: u8) Error!void {
    (try currentSession()).compat = compat;
}

inline fn readLe16(bytes: []const u8) u16 {
    return @as(u16, bytes[0]) | (@as(u16, bytes[1]) << 8);
}

inline fn writeLe16(bytes: []u8, val: u16) void {
    bytes[0] = @truncate(val);
    bytes[1] = @truncate(val >> 8);
}

pub fn resolveTableEntry(table: [16]sysgen_par.DevAstEntry, index: u8) DeviceTarget {
    const idx = index & 0x0F;
    const entry = table[idx];
    if (entry.flag == 0xFF) return .invalid;
    if ((entry.flag & 0x80) != 0) {
        return .{ .remote = .{
            .unit = entry.flag & 0x7F,
            .did = entry.target,
        } };
    }
    return .{ .local = entry.flag & 0x7F };
}

pub fn resolveFcbDrive(
    drives: [16]sysgen_par.DevAstEntry,
    fcb_drive_byte: u8,
    current_drive: u8,
) Error!struct { unit: u8, did: u16 } {
    const raw = fcb_drive_byte & 0x7F;
    const drv_idx: u8 = if (raw == 0 or raw == '?')
        (current_drive & 0x0F)
    else if (raw <= 16)
        raw - 1
    else
        return error.InvalidDrive;

    return switch (resolveTableEntry(drives, drv_idx)) {
        .invalid => error.InvalidDrive,
        .local => error.LocalDevice,
        .remote => |r| .{ .unit = r.unit, .did = r.did },
    };
}

/// `PRCREQ` + `SETIDS` + `NOTESV`: builds an exact 19..184-byte TurboDOS request message.
pub fn buildRequest(
    session: *Session,
    local_node: u16,
    dest_did: u16,
    is_c_fn: bool,
    regs: Regs,
    fcb: ?*const [36]u8,
    remote_drive: u8,
    dma_in: ?*const [128]u8,
    out_buf: *[msgfmt.MSG_MAX_LEN]u8,
) Error!usize {
    var fcd: u8 = if (is_c_fn) msgfmt.cFnFmt(regs.cl) else msgfmt.tFnFmt(regs.cl);
    if (!is_c_fn and regs.cl == 0) {
        fcd |= msgfmt.FCD_LAST;
    }

    // NOTESV: note contacted server (skipped when function number == 0).
    if (regs.cl != 0) {
        const is_first = session.noteServer(.{
            .did = dest_did,
            .oid = local_node,
            .opr = session.pid,
            .lvl = 0,
        });
        if (is_first) {
            fcd |= msgfmt.FCD_FIRST;
        }
    }

    @memset(out_buf, 0);

    const hdr: *msgfmt.MsgHeader = @ptrCast(out_buf[0..msgfmt.MSG_HDR_LEN]);
    hdr.* = .{
        .len = 0,
        .did = dest_did,
        .pid = session.pid,
        .sid = local_node,
        .oid = local_node,
        .opr = session.pid,
        .lvl = 0,
        .fcd = fcd,
    };

    var user_flags: u8 = session.user & msgfmt.USR_NUM_MASK;
    if (session.logged_on) {
        user_flags |= msgfmt.USR_LOGGED_ON;
        if (session.privileged) {
            user_flags |= msgfmt.USR_PRIV;
        }
    }
    if (!is_c_fn) {
        user_flags |= msgfmt.USR_TFN;
    }

    const rptr: *msgfmt.MsgRegs = @ptrCast(out_buf[msgfmt.MSG_HDR_LEN..msgfmt.MSG_BASE_LEN]);
    rptr.* = .{
        .al = regs.al,
        .cl = regs.cl,
        .ch = regs.ch,
        .dl = regs.dl,
        .dh = regs.dh,
        .bl = regs.bl,
        .bh = regs.bh,
        .user_flags = user_flags,
    };

    var len: usize = msgfmt.MSG_BASE_LEN;

    if ((fcd & msgfmt.FCD_REQ_FCB) != 0) {
        const fcb_ptr = fcb orelse return error.MissingFcb;
        const raw_drv = fcb_ptr[0] & 0x7F;
        out_buf[len] = if (raw_drv == '?') '?' else (remote_drive + 1);
        @memcpy(out_buf[len + 1 .. len + 36], fcb_ptr[1..36]);
        // NETREQ.A SRCHCM: C-17 / C-18 passes remote drive in wire FCB.RC (+15)
        // so wildcard '?' searches know which drive to scan on the server.
        if (is_c_fn and (regs.cl == 17 or regs.cl == 18)) {
            out_buf[len + 15] = remote_drive;
        }
        out_buf[len + 36] = session.compat;
        len += msgfmt.MSG_FCB_LEN;
    }

    if ((fcd & msgfmt.FCD_REQ_REC) != 0) {
        const rec_ptr = dma_in orelse return error.MissingRecord;
        @memcpy(out_buf[len .. len + msgfmt.MSG_REC_LEN], rec_ptr);
        len += msgfmt.MSG_REC_LEN;
    }

    hdr.len = @intCast(len);
    return len;
}

/// `PRCREP`: unpacks returned registers, optional 35 FCB bytes (preserving
/// caller's `fcb[0]` drive byte), and optional 128-byte DMA record.
pub fn unpackReply(
    reply: []const u8,
    regs: *Regs,
    fcb: ?*[36]u8,
    dma_out: ?*[128]u8,
) Error!void {
    if (reply.len < msgfmt.MSG_BASE_LEN) return error.InvalidReply;

    const fcd = reply[10];
    const orig_dl = regs.dl;
    const orig_dh = regs.dh;

    const rptr: *const msgfmt.MsgRegs = @ptrCast(reply[msgfmt.MSG_HDR_LEN..msgfmt.MSG_BASE_LEN]);
    regs.al = rptr.al;
    regs.cl = rptr.cl;
    regs.ch = rptr.ch;
    if ((fcd & msgfmt.FCD_REP_FCB) != 0) {
        regs.dl = orig_dl;
        regs.dh = orig_dh;
    } else {
        regs.dl = rptr.dl;
        regs.dh = rptr.dh;
    }
    regs.bl = rptr.bl;
    regs.bh = rptr.bh;

    var off: usize = msgfmt.MSG_BASE_LEN;

    if ((fcd & msgfmt.FCD_REP_FCB) != 0) {
        if (reply.len < off + msgfmt.MSG_FCB_LEN) return error.InvalidReply;
        if (fcb) |fcb_ptr| {
            // Preserve caller's fcb_ptr[0] drive byte; copy 35 bytes into [1..36].
            @memcpy(fcb_ptr[1..36], reply[off + 1 .. off + 36]);
        }
        off += msgfmt.MSG_FCB_LEN;
    }

    if ((fcd & msgfmt.FCD_REP_REC) != 0) {
        if (reply.len < off + msgfmt.MSG_REC_LEN) return error.InvalidReply;
        if (dma_out) |dma_ptr| {
            @memcpy(dma_ptr, reply[off .. off + msgfmt.MSG_REC_LEN]);
        }
    }
}

pub fn encodeDiskErrorChoice(choice: u8) u8 {
    return switch (choice) {
        'R', 'r' => 0x00,
        'I', 'i' => 0x01,
        else => 0xFF, // 'A'/'a' or default: Abort
    };
}

/// Builds the 12-byte response to a 20-byte `SVERR` remote disk error report.
pub fn buildSverrResponse(sverr_msg: []const u8, out_resp: *[12]u8) Error!void {
    if (sverr_msg.len != 20) return error.InvalidReply;

    const info: *const DiskErrorInfo = @ptrCast(sverr_msg[11..19]);
    const server_node = readLe16(sverr_msg[4..6]);
    const server_pid = sverr_msg[19];

    const handler = blk: {
        const irq = hal.disableInterrupts();
        defer hal.restoreInterrupts(irq);
        break :blk disk_error_handler;
    };
    const choice: u8 = if (handler) |cb| cb(info, server_node) else 'A';

    out_resp.* = .{
        12, // MSGLEN = 12
        sverr_msg[4], // MSGDID lo = server_node
        sverr_msg[5], // MSGDID hi
        server_pid, // MSGPID = server's process id (+0x17 of SVERR)
        sverr_msg[1], // MSGSID lo = our node
        sverr_msg[2], // MSGSID hi
        sverr_msg[6], // MSGOID lo
        sverr_msg[7], // MSGOID hi
        sverr_msg[8], // MSGOPR
        sverr_msg[9], // MSGLVL
        msgfmt.FCD_REPLY, // MSGFCD = FCD_REPLY
        encodeDiskErrorChoice(choice), // AL answer
    };
}

fn mapNetmgrError(err: netmgr.Error) Error {
    return switch (err) {
        error.NotInitialized => error.NotInitialized,
        error.LinkDown => error.LinkDown,
        error.InvalidLength => error.InvalidLength,
        error.BufferTooSmall => error.BufferTooSmall,
        error.MailboxFull => error.MailboxFull,
        error.PeerCrashed => error.PeerCrashed,
        error.PeerRestarted => error.PeerRestarted,
        error.TxFailed => error.TxFailed,
        error.EpochOver => error.EpochOver,
    };
}

/// Executes a request/reply exchange with `GETREP` special reply handling
/// (11-byte `SVABRT` -> `error.ServerAbort`, 20-byte `SVERR` -> 12-byte answer + retry wait).
pub fn exchangeRaw(
    session: *Session,
    dest_did: u16,
    req: []const u8,
    regs: *Regs,
    fcb: ?*[36]u8,
    dma_out: ?*[128]u8,
) Error!void {
    return exchange(session, dest_did, req, regs, fcb, dma_out, null);
}

/// With `epoch`, the request is sent only in that link epoch.
fn exchange(
    session: *Session,
    dest_did: u16,
    req: []const u8,
    regs: *Regs,
    fcb: ?*[36]u8,
    dma_out: ?*[128]u8,
    epoch: ?u64,
) Error!void {
    if (comptime !has_network) return error.NotRemoteFunction;
    if (req.len < msgfmt.MSG_HDR_LEN) return error.InvalidLength;

    const local_node = readLe16(req[4..6]);
    const opr = req[8];

    const mbx = netmgr.openMailbox(opr, local_node, dest_did) catch |err| return mapNetmgrError(err);
    defer netmgr.closeMailbox(mbx);

    netmgr.sendNoWaitIn(req, epoch) catch |err| {
        if (err == error.PeerCrashed or err == error.PeerRestarted) {
            session.forgetServer(dest_did);
        }
        return mapNetmgrError(err);
    };

    var rep_buf: [msgfmt.MSG_MAX_LEN]u8 = undefined;
    while (true) {
        const rep_len = netmgr.receiveMailbox(mbx, &rep_buf) catch |err| {
            if (err == error.PeerCrashed or err == error.PeerRestarted) {
                session.forgetServer(dest_did);
            }
            return mapNetmgrError(err);
        };

        if (rep_len == 11) {
            return error.ServerAbort;
        }
        if (rep_len == 20) {
            var resp12: [12]u8 = undefined;
            try buildSverrResponse(rep_buf[0..20], &resp12);
            netmgr.sendNoWait(&resp12) catch |err| {
                if (err == error.PeerCrashed or err == error.PeerRestarted) {
                    session.forgetServer(dest_did);
                }
                return mapNetmgrError(err);
            };
            continue;
        }

        try unpackReply(rep_buf[0..rep_len], regs, fcb, dma_out);
        return;
    }
}

/// `FATDIR` has base 1 on every server.
const FATDIR_CHDIR = 1;
/// The `CHDIR` of `LONGNAME`, which has base 0x10. `BH` = 1: the path begins with `/`.
pub const LONGNAME_CHDIR = 0x1D;

/// Marks the start and the end of a program's system call (`Session.in_program_call`).
pub fn setInProgramCall(on: bool) void {
    (currentSession() catch return).in_program_call = on;
}

/// The server of drive `drv` (0 = A) doesn't answer: asks the user of the program
/// what to do. Returns to try again. The kernel's own calls get the error itself.
fn askAboutServer(session: *Session, drv: u8, err: Error) Error!void {
    switch (err) {
        error.LinkDown, error.PeerCrashed, error.PeerRestarted, error.TxFailed => {},
        error.EpochOver => return, // it wasn't sent
        else => return err,
    }
    if (!session.in_program_call) return err;
    const did: u16 = switch (resolveTableEntry(session.drives, drv)) {
        .remote => |r| r.did,
        else => return err,
    };
    const info: DiskErrorInfo = .{ .err_type = 2, .drive = drv & 0x0F, .track = 0, .sector = 0, .count = 0 };
    const choice = promptDiskError(&info, did) orelse return err;
    if (choice != 'R') return error.ServerAbort;
}

/// The drive that a request for a T-function names, or null. T-19 is left out:
/// its callers tell a server that is gone from a drive that isn't there.
fn driveOfTFunction(regs: *const Regs, fcb: ?*const [36]u8, current_drive: u8) ?u8 {
    return switch (regs.cl) {
        11, 21, 25, 26, 42 => regs.dl & 0x0F,
        41 => if (regs.ch >> 4 == 1) regs.ch & 0x0F else null,
        44...49 => driveOfFcb(fcb orelse return null, current_drive),
        else => null,
    };
}

fn driveOfFcb(fcb: *const [36]u8, current_drive: u8) u8 {
    const raw = fcb[0] & 0x7F;
    return (if (raw == 0 or raw == '?') current_drive else raw - 1) & 0x0F;
}

/// Sends a C-function to the server of the drive in `fcb`.
pub fn callCFunction(
    regs: *Regs,
    fcb: ?*[36]u8,
    dma_in: ?*const [128]u8,
    dma_out: ?*[128]u8,
) Error!void {
    const session = try currentSession();
    const drv = driveOfFcb(fcb orelse return sendCFunction(regs, fcb, dma_in, dma_out, null), session.current_drive);
    while (true) {
        const epoch = link_v3.crashEpoch();
        const res = if (restoreDirectory(session, drv, epoch)) |_| switch (regs.cl) {
            17 => searchFirst(session, regs, fcb.?, dma_out, epoch),
            18 => searchNext(session, regs, fcb.?, dma_out, epoch),
            else => sendCFunction(regs, fcb, dma_in, dma_out, epoch),
        } else |err| err;
        return res catch |err| {
            try askAboutServer(session, drv, err);
            continue;
        };
    }
}

/// Takes the process back to its directory on drive `drv`, if the server has forgotten it.
fn restoreDirectory(session: *Session, drv: u8, epoch: u64) Error!void {
    var path: [128]u8 = undefined;
    const found = switch (netdir.state(session.pid, drv, epoch, &path)) {
        .ok => return,
        .lost => |p| blk: {
            var regs: Regs = .{ .cl = 41, .ch = 0x10 | drv, .bl = FATDIR_CHDIR, .dl = drv, .dh = 1 };
            var reply: [128]u8 = undefined;
            try sendTFunction(&regs, null, &path, &reply, epoch);
            if (regs.al == 0) netdir.note(session.pid, drv, session.drives[drv].target, p, epoch);
            break :blk regs.al == 0;
        },
        .unknown => false,
    };
    if (found) return;
    // The directory has gone. The process is in the root now: a program that
    // doesn't know must not go on there.
    netdir.forget(session.pid, drv);
    if (session.in_program_call) return error.ServerAbort;
}

fn searchFirst(session: *Session, regs: *Regs, fcb: *[36]u8, dma_out: ?*[128]u8, epoch: u64) Error!void {
    const search = &session.search;
    search.active = false;
    const pattern = fcb.*;
    const rec = dma_out orelse return error.MissingRecord;
    const target = try resolveFcbDrive(session.drives, pattern[0], session.current_drive);
    try sendCFunction(regs, fcb, null, rec, epoch);
    search.* = .{
        .active = true,
        .did = target.did,
        .epoch = epoch,
        .fcb = pattern,
        .current_drive = session.current_drive,
        .user = session.user,
    };
    search.note(regs.al, rec);
}

fn searchNext(session: *Session, regs: *Regs, fcb: *[36]u8, dma_out: ?*[128]u8, epoch: u64) Error!void {
    const search = &session.search;
    const rec = dma_out orelse return error.MissingRecord;
    const target = try resolveFcbDrive(session.drives, fcb[0], session.current_drive);
    if (!search.active or target.did != search.did) return sendCFunction(regs, fcb, null, rec, epoch);
    if (search.lost or search.epoch != epoch) try searchAgain(session, epoch);
    try sendCFunction(regs, fcb, null, rec, epoch);
    search.note(regs.al, rec);
}

/// Repeats a lost search up to the match that the program got last. If that
/// isn't in its place any more, files have come or gone: going on would leave
/// some out or repeat them.
fn searchAgain(session: *Session, epoch: u64) Error!void {
    const search = &session.search;
    const drive = session.current_drive;
    const user = session.user;
    session.current_drive = search.current_drive;
    session.user = search.user;
    defer session.current_drive = drive;
    defer session.user = user;

    search.lost = true;
    var fcb = search.fcb;
    var rec: [128]u8 = undefined;
    var al: u8 = 0xFF;
    for (0..@max(search.count, 1)) |i| {
        var regs: Regs = .{ .cl = if (i == 0) 17 else 18 };
        try sendCFunction(&regs, &fcb, null, &rec, epoch);
        al = regs.al;
        if (al > 3) break;
    }
    if (search.count != 0) {
        // User, name and extent
        if (al > 3 or !std.mem.eql(u8, rec[@as(usize, al) * 32 ..][0..13], search.last[0..13]))
            return error.PeerRestarted;
    }
    search.epoch = epoch;
    search.lost = false;
}

fn sendCFunction(
    regs: *Regs,
    fcb: ?*[36]u8,
    dma_in: ?*const [128]u8,
    dma_out: ?*[128]u8,
    epoch: ?u64,
) Error!void {
    const fcd = msgfmt.cFnFmt(regs.cl);
    if (comptime !has_network) return error.NotRemoteFunction;
    if (fcd == 0) return error.NotRemoteFunction;

    const cfg = sysgen_par.readConfig();
    const session = try currentSession();
    const local_node = link_v3.myNode();

    var dest_did: u16 = cfg.defdid;
    var remote_drive: u8 = 0;

    if ((fcd & msgfmt.FCD_REQ_FCB) != 0) {
        const fcb_ptr = fcb orelse return error.MissingFcb;
        const resolved = try resolveFcbDrive(session.drives, fcb_ptr[0], session.current_drive);
        dest_did = resolved.did;
        remote_drive = resolved.unit;
    }

    var req_buf: [msgfmt.MSG_MAX_LEN]u8 = undefined;
    const req_len = try buildRequest(
        session,
        local_node,
        dest_did,
        true,
        regs.*,
        if (fcb) |p| p else null,
        remote_drive,
        dma_in,
        &req_buf,
    );

    try exchange(session, dest_did, req_buf[0..req_len], regs, fcb, dma_out, epoch);
}

/// Sends a T-function to the server that it is for.
pub fn callTFunction(
    regs: *Regs,
    fcb: ?*[36]u8,
    dma_in: ?*const [128]u8,
    dma_out: ?*[128]u8,
) Error!void {
    _ = try callTFunctionEpoch(regs, fcb, dma_in, dma_out);
}

/// The same, and returns the link epoch in which it was done.
pub fn callTFunctionEpoch(
    regs: *Regs,
    fcb: ?*[36]u8,
    dma_in: ?*const [128]u8,
    dma_out: ?*[128]u8,
) Error!u64 {
    while (true) {
        const epoch = link_v3.crashEpoch();
        const session = try currentSession();
        const drv = driveOfTFunction(regs, fcb, session.current_drive) orelse {
            try sendTFunction(regs, fcb, dma_in, dma_out, null);
            return epoch;
        };
        const fatdir = regs.bl == FATDIR_CHDIR;
        const chdir = regs.cl == 41 and (fatdir or regs.bl == LONGNAME_CHDIR);
        const from_root = if (fatdir) netdir.isAbsolute(dma_in orelse "") else regs.bh == 1;
        const ready = if (chdir and from_root) {} else restoreDirectory(session, drv, epoch);
        const res = if (ready) |_| sendTFunction(regs, fcb, dma_in, dma_out, epoch) else |err| err;
        res catch |err| {
            // `DH` = 1: for this process only
            if (chdir and regs.dh == 1) switch (err) {
                error.LinkDown, error.PeerCrashed, error.PeerRestarted, error.TxFailed => netdir.unsure(session.pid, drv, session.drives[drv].target, if (fatdir) dma_in orelse "" else ""),
                else => {},
            };
            try askAboutServer(session, drv, err);
            continue;
        };
        return epoch;
    }
}

fn sendTFunction(
    regs: *Regs,
    fcb: ?*[36]u8,
    dma_in: ?*const [128]u8,
    dma_out: ?*[128]u8,
    epoch: ?u64,
) Error!void {
    if (regs.cl == 0) {
        try resetSession();
        regs.al = 0;
        return;
    }
    switch (regs.cl) {
        15, 29, 30 => return error.NotImplemented,
        else => {},
    }
    if (comptime !has_network) return error.NotRemoteFunction;

    const cfg = sysgen_par.readConfig();
    const session = try currentSession();
    const local_node = link_v3.myNode();

    var tx_regs = regs.*;
    var dest_did: u16 = cfg.defdid;
    var remote_drive: u8 = 0;

    const fcd = msgfmt.tFnFmt(tx_regs.cl);
    if ((fcd & msgfmt.FCD_REQ_FCB) != 0) {
        const fcb_ptr = fcb orelse return error.MissingFcb;
        const resolved = try resolveFcbDrive(session.drives, fcb_ptr[0], session.current_drive);
        dest_did = resolved.did;
        remote_drive = resolved.unit;
    } else switch (tx_regs.cl) {
        // Drive in DL: T-11, 19, 20, 21, 25, 26, 42
        11, 19, 20, 21, 25, 26, 42 => {
            if (tx_regs.cl == 21) {
                tx_regs.bl = 0;
                tx_regs.bh = 0;
            }
            switch (resolveTableEntry(session.drives, tx_regs.dl)) {
                .invalid => return error.InvalidDrive,
                .local => return error.LocalDevice,
                .remote => |r| {
                    dest_did = r.did;
                    tx_regs.dl = r.unit;
                },
            }
        },
        // Printer in DH: T-32 Network List Out
        32 => {
            switch (resolveTableEntry(cfg.ptrast, tx_regs.dh)) {
                .invalid => return error.InvalidDevice,
                .local => return error.LocalDevice,
                .remote => |r| {
                    dest_did = r.did;
                    tx_regs.dh = r.unit;
                },
            }
        },
        // T-41 User-Defined Function: routing byte in CH
        41 => {
            const ch = tx_regs.ch;
            if (ch == 0xFE) {
                dest_did = @as(u16, tx_regs.dl) | (@as(u16, tx_regs.dh) << 8);
                tx_regs.ch = 0;
            } else {
                const hi = ch >> 4;
                switch (hi) {
                    0 => return error.LocalDevice,
                    1 => switch (resolveTableEntry(session.drives, ch)) {
                        .invalid => return error.InvalidDrive,
                        .local => return error.LocalDevice,
                        .remote => |r| {
                            dest_did = r.did;
                            tx_regs.ch = (ch & 0xF0) | (r.unit & 0x0F);
                        },
                    },
                    2 => switch (resolveTableEntry(cfg.ptrast, ch)) {
                        .invalid => return error.InvalidDevice,
                        .local => return error.LocalDevice,
                        .remote => |r| {
                            dest_did = r.did;
                            tx_regs.ch = (ch & 0xF0) | (r.unit & 0x0F);
                        },
                    },
                    3 => switch (resolveTableEntry(cfg.queast, ch)) {
                        .invalid => return error.InvalidDevice,
                        .local => return error.LocalDevice,
                        .remote => |r| {
                            dest_did = r.did;
                            tx_regs.ch = (ch & 0xF0) | (r.unit & 0x0F);
                        },
                    },
                    else => {
                        dest_did = cfg.defdid;
                        tx_regs.ch = 0;
                    },
                }
            }
        },
        // T-9, 10, 23, 24, 33 -> DEFDID; T-34..40 -> DEFDID if DH bit 7 set
        9, 10, 23, 24, 33 => {
            dest_did = cfg.defdid;
        },
        34...40 => {
            if ((tx_regs.dh & 0x80) == 0) return error.LocalDevice;
            tx_regs.dh &= 0x7F;
            dest_did = cfg.defdid;
        },
        else => return error.NotRemoteFunction,
    }

    var req_buf: [msgfmt.MSG_MAX_LEN]u8 = undefined;
    const req_len = try buildRequest(
        session,
        local_node,
        dest_did,
        false,
        tx_regs,
        if (fcb) |p| p else null,
        remote_drive,
        dma_in,
        &req_buf,
    );

    try exchange(session, dest_did, req_buf[0..req_len], regs, fcb, dma_out, epoch);
}

/// `RSTFCN` (`T-0`): sends a `FCD_LAST` logoff message to every contacted server
/// in `session` (using `session.pid` on the wire) and clears its server list.
pub fn resetSessionFor(session: *Session) Error!void {
    session.search.active = false;
    if (comptime !has_network) return;
    longname.forgetHandles(session.pid);
    const local_node = link_v3.myNode();

    var first_err: ?Error = null;
    while (session.server_count > 0) {
        const srv = session.servers[0];
        session.server_count -= 1;
        session.servers[0] = session.servers[session.server_count];
        session.servers[session.server_count] = .{};

        var req_buf: [msgfmt.MSG_MAX_LEN]u8 = undefined;
        const req_len = try buildRequest(
            session,
            local_node,
            srv.did,
            false,
            .{ .cl = 0 },
            null,
            0,
            null,
            &req_buf,
        );
        var dummy_regs: Regs = .{ .cl = 0 };
        exchangeRaw(session, srv.did, req_buf[0..req_len], &dummy_regs, null, null) catch |err| {
            if (first_err == null) first_err = err;
        };
    }

    if (first_err) |e| return e;
}

/// `RSTFCN` (`T-0`): sends a `FCD_LAST` logoff message to every contacted server
/// in the current process's session and clears the contacted server list.
pub fn resetSession() Error!void {
    return resetSessionFor(try currentSession());
}

// --- Host unit tests ---

pub fn testResetNetMock() void {
    if (comptime !builtin.is_test) @compileError("testResetNetMock is test-only");
    TestNetMgr.reset();
}

pub fn testPushReply(msg: []const u8) void {
    if (comptime !builtin.is_test) @compileError("testPushReply is test-only");
    TestNetMgr.pushReply(msg);
}

pub fn testSentCount() usize {
    if (comptime !builtin.is_test) @compileError("testSentCount is test-only");
    return TestNetMgr.sent_count;
}

pub fn testSentFrame(idx: usize) []const u8 {
    if (comptime !builtin.is_test) @compileError("testSentFrame is test-only");
    return TestNetMgr.sent_msgs[idx][0..TestNetMgr.sent_lens[idx]];
}

const TestHal = struct {
    pub fn disableInterrupts() usize {
        return 1;
    }

    pub fn restoreInterrupts(_: usize) void {}
};

const TestDspchr = struct {
    var pid: u8 = 7;
    var exit_hook: ?*const fn (pid: u8) void = null;

    pub fn currentPid() u8 {
        return pid;
    }

    pub fn setProcessExitHook(hook: ?*const fn (pid: u8) void) void {
        exit_hook = hook;
    }
};

const TestLink = struct {
    var node: u16 = 0x0120;

    var epoch: u64 = 0;

    pub fn myNode() u16 {
        return node;
    }

    pub fn crashEpoch() u64 {
        return epoch;
    }
};

const TestNetMgr = struct {
    pub const Error = error{
        NotInitialized,
        LinkDown,
        InvalidLength,
        BufferTooSmall,
        MailboxFull,
        PeerCrashed,
        PeerRestarted,
        TxFailed,
        EpochOver,
    };

    pub const Mailbox = struct {
        opr: u8 = 0,
        local_node: u16 = 0,
        remote_node: u16 = 0,
    };

    var mbx_inst: Mailbox = .{};
    var sent_msgs: [8][msgfmt.MSG_MAX_LEN]u8 = undefined;
    var sent_lens: [8]usize = @splat(0);
    var sent_count: usize = 0;

    var queued_replies: [8][msgfmt.MSG_MAX_LEN]u8 = undefined;
    var queued_lens: [8]usize = @splat(0);
    var queued_errs: [8]?TestNetMgr.Error = @splat(null);
    var queued_head: usize = 0;
    var queued_count: usize = 0;

    fn reset() void {
        sent_count = 0;
        queued_head = 0;
        queued_count = 0;
    }

    fn pushReply(msg: []const u8) void {
        const idx = (queued_head + queued_count) % queued_replies.len;
        @memcpy(queued_replies[idx][0..msg.len], msg);
        queued_lens[idx] = msg.len;
        queued_errs[idx] = null;
        queued_count += 1;
    }

    fn pushError(err: TestNetMgr.Error) void {
        const idx = (queued_head + queued_count) % queued_replies.len;
        queued_errs[idx] = err;
        queued_lens[idx] = 0;
        queued_count += 1;
    }

    pub fn openMailbox(opr: u8, local_node: u16, remote_node: u16) TestNetMgr.Error!*Mailbox {
        mbx_inst = .{ .opr = opr, .local_node = local_node, .remote_node = remote_node };
        return &mbx_inst;
    }

    pub fn closeMailbox(_: *Mailbox) void {}

    pub fn sendNoWait(msg: []const u8) TestNetMgr.Error!void {
        return sendNoWaitIn(msg, null);
    }

    pub fn sendNoWaitIn(msg: []const u8, epoch: ?u64) TestNetMgr.Error!void {
        if (epoch) |e| if (e != TestLink.epoch) return error.EpochOver;
        if (sent_count >= sent_msgs.len) return error.TxFailed;
        @memcpy(sent_msgs[sent_count][0..msg.len], msg);
        sent_lens[sent_count] = msg.len;
        sent_count += 1;
    }

    pub fn receiveMailbox(_: *Mailbox, reply_out: []u8) TestNetMgr.Error!usize {
        if (queued_count == 0) return error.PeerCrashed;
        const err_opt = queued_errs[queued_head];
        const n = queued_lens[queued_head];
        const idx = queued_head;
        queued_head = (queued_head + 1) % queued_replies.len;
        queued_count -= 1;
        if (err_opt) |err| return err;
        @memcpy(reply_out[0..n], queued_replies[idx][0..n]);
        return n;
    }
};

test "netreq wire bytes for C-15, C-17, C-20, C-21, T-0 and PRCREP drive preservation" {
    TestNetMgr.reset();
    TestDspchr.pid = 7;
    TestLink.node = 0x0120;
    init();

    var sess = Session.initFromConfig(7, sysgen_par.SysConfig.defaultConfig());
    sess.user = 3;
    sess.logged_on = true;
    sess.privileged = true;
    sess.compat = 0x80;

    var fcb: [36]u8 = @splat(0);
    fcb[0] = 0; // default drive -> translated to remote_drive + 1
    @memcpy(fcb[1..12], "TEST    DAT");
    fcb[12] = 0x05; // EX
    fcb[32] = 0x02; // CR

    var wire: [msgfmt.MSG_MAX_LEN]u8 = undefined;

    // 1. C-15 Open File (first message to 0x0101 -> FCD_FIRST | 0x28 = 0x29)
    const c15_len = try buildRequest(&sess, 0x0120, 0x0101, true, .{ .cl = 15 }, &fcb, 0, null, &wire);
    try std.testing.expectEqual(@as(usize, 56), c15_len);
    try std.testing.expectEqual(@as(u8, 56), wire[0]);
    try std.testing.expectEqual(@as(u16, 0x0101), readLe16(wire[1..3])); // MSGDID
    try std.testing.expectEqual(@as(u8, 7), wire[3]); // MSGPID
    try std.testing.expectEqual(@as(u16, 0x0120), readLe16(wire[4..6])); // MSGSID
    try std.testing.expectEqual(@as(u16, 0x0120), readLe16(wire[6..8])); // MSGOID
    try std.testing.expectEqual(@as(u8, 7), wire[8]); // MSGOPR
    try std.testing.expectEqual(@as(u8, 0), wire[9]); // MSGLVL
    try std.testing.expectEqual(@as(u8, 0x28 | msgfmt.FCD_FIRST), wire[10]); // MSGFCD
    try std.testing.expectEqual(@as(u8, 15), wire[12]); // CL = 15
    try std.testing.expectEqual(
        @as(u8, 3 | msgfmt.USR_LOGGED_ON | msgfmt.USR_PRIV),
        wire[18],
    ); // M_USR (C-fn, user 3, logged on + priv)
    try std.testing.expectEqual(@as(u8, 1), wire[19]); // translated 1-based drive
    try std.testing.expectEqualSlices(u8, "TEST    DAT", wire[20..31]);
    try std.testing.expectEqual(@as(u8, 0x05), wire[31]); // EX
    try std.testing.expectEqual(@as(u8, 0x02), wire[51]); // CR
    try std.testing.expectEqual(@as(u8, 0x80), wire[55]); // compat byte

    // 2. C-17 Search First (second message to same server -> no FCD_FIRST, wild '?' drive kept)
    var sf_fcb: [36]u8 = @splat(0);
    sf_fcb[0] = '?';
    @memcpy(sf_fcb[1..12], "???????????");
    const c17_len = try buildRequest(&sess, 0x0120, 0x0101, true, .{ .cl = 17 }, &sf_fcb, 2, null, &wire);
    try std.testing.expectEqual(@as(usize, 56), c17_len);
    try std.testing.expectEqual(@as(u8, 0x68), wire[10]); // no FCD_FIRST
    try std.testing.expectEqual(@as(u8, 17), wire[12]);
    try std.testing.expectEqual(@as(u8, '?'), wire[19]); // '?' preserved
    try std.testing.expectEqual(@as(u8, 2), wire[19 + 15]); // RC = remote drive 2

    // 3. C-20 Read Sequential
    const c20_len = try buildRequest(&sess, 0x0120, 0x0101, true, .{ .cl = 20 }, &fcb, 0, null, &wire);
    try std.testing.expectEqual(@as(usize, 56), c20_len);
    try std.testing.expectEqual(@as(u8, 0x68), wire[10]);
    try std.testing.expectEqual(@as(u8, 20), wire[12]);

    // 4. C-21 Write Sequential (with 128-byte record)
    var rec_in: [128]u8 = undefined;
    for (&rec_in, 0..) |*b, idx| b.* = @truncate(idx ^ 0xA5);
    const c21_len = try buildRequest(&sess, 0x0120, 0x0101, true, .{ .cl = 21 }, &fcb, 0, &rec_in, &wire);
    try std.testing.expectEqual(@as(usize, 184), c21_len);
    try std.testing.expectEqual(@as(u8, 184), wire[0]);
    try std.testing.expectEqual(@as(u8, 0x38), wire[10]);
    try std.testing.expectEqual(@as(u8, 21), wire[12]);
    try std.testing.expectEqualSlices(u8, &rec_in, wire[56..184]);

    // 5. PRCREP: 35-byte FCB reply preserves caller's fcb[0] and updates fcb[1..36] + DMA.
    var caller_fcb: [36]u8 = @splat(0);
    caller_fcb[0] = 0; // caller passed 0 (current drive), server returns remote drive 2 -> 3
    @memcpy(caller_fcb[1..12], "OLDNAME TXT");

    var rep: [184]u8 = @splat(0);
    rep[0] = 184;
    rep[10] = msgfmt.FCD_REPLY | msgfmt.FCD_REP_FCB | msgfmt.FCD_REP_REC;
    rep[11] = 0x00; // AL
    rep[12] = 0x11; // CL
    rep[13] = 0x22; // CH
    rep[14] = 0x33; // DL
    rep[15] = 0x44; // DH
    rep[16] = 0x55; // BL
    rep[17] = 0x66; // BH
    rep[19] = 3; // server's drive byte (must NOT overwrite caller_fcb[0]!)
    @memcpy(rep[20..31], "NEWNAME BIN");
    rep[20 + 15] = 0x77; // D0 token
    rep[20 + 34] = 0x99; // R2 (byte 35 of FCB)
    for (0..128) |idx| rep[56 + idx] = @truncate(0xFF - idx);

    var out_regs: Regs = .{ .dl = 0xAA, .dh = 0xBB };
    var out_dma: [128]u8 = undefined;
    try unpackReply(&rep, &out_regs, &caller_fcb, &out_dma);
    try std.testing.expectEqual(@as(u8, 0x00), out_regs.al);
    try std.testing.expectEqual(@as(u8, 0x11), out_regs.cl);
    try std.testing.expectEqual(@as(u8, 0x22), out_regs.ch);
    try std.testing.expectEqual(@as(u8, 0xAA), out_regs.dl); // DX preserved when FCD_REP_FCB set!
    try std.testing.expectEqual(@as(u8, 0xBB), out_regs.dh);
    try std.testing.expectEqual(@as(u8, 0x55), out_regs.bl);
    try std.testing.expectEqual(@as(u8, 0x66), out_regs.bh);
    try std.testing.expectEqual(@as(u8, 0), caller_fcb[0]); // preserved!
    try std.testing.expectEqualSlices(u8, "NEWNAME BIN", caller_fcb[1..12]);
    try std.testing.expectEqual(@as(u8, 0x77), caller_fcb[16]);
    try std.testing.expectEqual(@as(u8, 0x99), caller_fcb[35]);
    try std.testing.expectEqualSlices(u8, rep[56..184], &out_dma);

    // 6. T-0 (resetSession) sends FCD_LAST to every contacted server and clears list.
    const cur_sess = try currentSession();
    _ = cur_sess.noteServer(.{ .did = 0x0101, .oid = 0x0120, .opr = 7, .lvl = 0 });
    var t0_rep: [19]u8 = @splat(0);
    t0_rep[0] = 19;
    t0_rep[10] = msgfmt.FCD_REPLY;
    TestNetMgr.pushReply(&t0_rep);

    try resetSession();
    try std.testing.expectEqual(@as(usize, 0), cur_sess.server_count);
    try std.testing.expectEqual(@as(usize, 1), TestNetMgr.sent_count);
    try std.testing.expectEqual(@as(usize, 19), TestNetMgr.sent_lens[0]);
    try std.testing.expectEqual(msgfmt.FCD_LAST, TestNetMgr.sent_msgs[0][10]);
    try std.testing.expectEqual(@as(u8, 0), TestNetMgr.sent_msgs[0][12]);
    try std.testing.expect((TestNetMgr.sent_msgs[0][18] & msgfmt.USR_TFN) != 0);
}

fn testDiskErrRetry(info: *const DiskErrorInfo, server_node: u16) u8 {
    _ = server_node;
    return if (info.err_type == 1 and info.drive == 2 and info.track == 10 and info.sector == 5) 'R' else 'A';
}

test "netreq GETREP handles 11-byte SVABRT abort and 20-byte SVERR + 12-byte answer" {
    TestNetMgr.reset();
    TestDspchr.pid = 9;
    TestLink.node = 0x0120;
    init();

    var sess = Session.initFromConfig(9, sysgen_par.SysConfig.defaultConfig());
    var req: [19]u8 = @splat(0);
    req[0] = 19;
    writeLe16(req[1..3], 0x0101);
    req[3] = 9;
    writeLe16(req[4..6], 0x0120);
    req[8] = 9;

    // 1. 11-byte SVABRT -> error.ServerAbort
    var abrt: [11]u8 = @splat(0);
    abrt[0] = 11;
    abrt[10] = msgfmt.FCD_REPLY;
    TestNetMgr.pushReply(&abrt);

    var regs: Regs = .{};
    try std.testing.expectError(error.ServerAbort, exchangeRaw(&sess, 0x0101, &req, &regs, null, null));

    // 2. 20-byte SVERR -> invokes callback ('R' -> 0x00), sends 12-byte answer, then receives real reply.
    TestNetMgr.reset();
    setDiskErrorHandler(testDiskErrRetry);
    defer setDiskErrorHandler(null);

    var sverr: [20]u8 = @splat(0);
    sverr[0] = 20;
    writeLe16(sverr[1..3], 0x0120); // did = client
    sverr[3] = 9; // pid
    writeLe16(sverr[4..6], 0x0101); // sid = server
    writeLe16(sverr[6..8], 0x0120); // oid
    sverr[8] = 9; // opr
    sverr[9] = 0; // lvl
    sverr[10] = msgfmt.FCD_REPLY;
    sverr[11] = 1; // err_type = Write
    sverr[12] = 2; // drive = 2
    writeLe16(sverr[13..15], 10); // track = 10
    writeLe16(sverr[15..17], 5); // sector = 5
    writeLe16(sverr[17..19], 1); // count = 1
    sverr[19] = 42; // server_pid

    var final_rep: [19]u8 = @splat(0);
    final_rep[0] = 19;
    final_rep[10] = msgfmt.FCD_REPLY;
    final_rep[11] = 0x7E; // real AL result
    final_rep[16] = 0x33; // BL

    TestNetMgr.pushReply(&sverr);
    TestNetMgr.pushReply(&final_rep);

    try exchangeRaw(&sess, 0x0101, &req, &regs, null, null);
    try std.testing.expectEqual(@as(u8, 0x7E), regs.al);
    try std.testing.expectEqual(@as(u8, 0x33), regs.bl);

    // Verify 2 messages were sent: original req + 12-byte SVERR answer.
    try std.testing.expectEqual(@as(usize, 2), TestNetMgr.sent_count);
    try std.testing.expectEqual(@as(usize, 12), TestNetMgr.sent_lens[1]);
    const ans = TestNetMgr.sent_msgs[1][0..12];
    try std.testing.expectEqual(@as(u8, 12), ans[0]);
    try std.testing.expectEqual(@as(u16, 0x0101), readLe16(ans[1..3])); // did = server
    try std.testing.expectEqual(@as(u8, 42), ans[3]); // pid = server_pid
    try std.testing.expectEqual(@as(u16, 0x0120), readLe16(ans[4..6])); // sid = client
    try std.testing.expectEqual(msgfmt.FCD_REPLY, ans[10]);
    try std.testing.expectEqual(@as(u8, 0x00), ans[11]); // 'R' -> 0x00
}

test "netreq Session table full, exit-hook release, and 20 short-lived processes" {
    TestNetMgr.reset();
    TestLink.node = 0x0120;
    init();
    try std.testing.expect(TestDspchr.exit_hook != null);

    // 1. Fill all 16 slots; 17th must return error.SessionTableFull without clobbering slot 0.
    const s1 = try sessionForPid(1);
    s1.user = 5;
    s1.current_drive = 3;
    _ = s1.noteServer(.{ .did = 0x0101, .oid = 0x0120, .opr = 1, .lvl = 0 });

    var p: u8 = 2;
    while (p <= MAX_SESSIONS) : (p += 1) {
        const sp = try sessionForPid(p);
        sp.user = p;
    }
    try std.testing.expectEqual(@as(usize, MAX_SESSIONS), activeSessionCount());
    try std.testing.expectError(error.SessionTableFull, sessionForPid(99));

    // Slot 0 (PID 1) must remain intact.
    try std.testing.expectEqual(@as(u8, 5), s1.user);
    try std.testing.expectEqual(@as(u8, 3), s1.current_drive);
    try std.testing.expectEqual(@as(usize, 1), s1.server_count);

    // 2. Release PIDs 2..16 via exit hook; verify PID reuse never inherits stale state.
    p = 2;
    while (p <= MAX_SESSIONS) : (p += 1) {
        TestDspchr.exit_hook.?(p);
    }
    try std.testing.expectEqual(@as(usize, 1), activeSessionCount());

    // 3. Process 1 has 1 server; 20 short-lived processes each run T-10 and exit cleanly.
    var i: u8 = 0;
    while (i < 20) : (i += 1) {
        const child_pid: u8 = 10 + i;
        TestDspchr.pid = child_pid;
        try setUser(12);
        try setCurrentDrive(4);

        var t10_rep: [19]u8 = @splat(0);
        t10_rep[0] = 19;
        t10_rep[10] = msgfmt.FCD_REPLY;
        TestNetMgr.pushReply(&t10_rep);

        var regs: Regs = .{ .cl = 10 };
        try callTFunction(&regs, null, null, null);
        TestDspchr.exit_hook.?(child_pid);
        TestNetMgr.reset();
    }

    // Reusing PID 10 must yield a completely fresh session (not user=12 / drive=4 / old servers).
    const reused = try sessionForPid(10);
    try std.testing.expectEqual(@as(u8, 0), reused.user);
    try std.testing.expectEqual(@as(u8, 0), reused.current_drive);
    try std.testing.expectEqual(@as(usize, 0), reused.server_count);
    TestDspchr.exit_hook.?(10);

    // Process 1 still has its 1 server and sends T-0 cleanly.
    TestDspchr.pid = 1;
    try std.testing.expectEqual(@as(usize, 1), (try currentSession()).server_count);
    var t0_rep: [19]u8 = @splat(0);
    t0_rep[0] = 19;
    t0_rep[10] = msgfmt.FCD_REPLY;
    TestNetMgr.pushReply(&t0_rep);
    try resetSession();
    try std.testing.expectEqual(@as(usize, 0), (try currentSession()).server_count);
    try std.testing.expectEqual(@as(usize, 1), TestNetMgr.sent_count);
    try std.testing.expectEqual(msgfmt.FCD_LAST, TestNetMgr.sent_msgs[0][10]);
}

test "netreq resetSession visits all servers even when first returns PeerCrashed" {
    TestNetMgr.reset();
    TestDspchr.pid = 7;
    TestLink.node = 0x0120;
    init();

    const sess = try currentSession();
    try std.testing.expect(sess.noteServer(.{ .did = 0x0101, .oid = 0x0120, .opr = 7, .lvl = 0 }));
    try std.testing.expect(sess.noteServer(.{ .did = 0x0102, .oid = 0x0120, .opr = 7, .lvl = 0 }));
    try std.testing.expectEqual(@as(usize, 2), sess.server_count);

    // First server fails with PeerCrashed; second server replies cleanly.
    TestNetMgr.pushError(error.PeerCrashed);
    var ok_rep: [19]u8 = @splat(0);
    ok_rep[0] = 19;
    ok_rep[10] = msgfmt.FCD_REPLY;
    TestNetMgr.pushReply(&ok_rep);

    try std.testing.expectError(error.PeerCrashed, resetSession());
    try std.testing.expectEqual(@as(usize, 0), sess.server_count);
    try std.testing.expectEqual(@as(usize, 2), TestNetMgr.sent_count);
    try std.testing.expectEqual(@as(u16, 0x0101), readLe16(TestNetMgr.sent_msgs[0][1..3]));
    try std.testing.expectEqual(msgfmt.FCD_LAST, TestNetMgr.sent_msgs[0][10]);
    try std.testing.expectEqual(@as(u8, 0), TestNetMgr.sent_msgs[0][12]);
    try std.testing.expectEqual(@as(u16, 0x0102), readLe16(TestNetMgr.sent_msgs[1][1..3]));
    try std.testing.expectEqual(msgfmt.FCD_LAST, TestNetMgr.sent_msgs[1][10]);
    try std.testing.expectEqual(@as(u8, 0), TestNetMgr.sent_msgs[1][12]);
}

test "netreq T-15, T-29, T-30 return error.NotImplemented" {
    TestNetMgr.reset();
    TestDspchr.pid = 7;
    init();

    var fcb: [36]u8 = @splat(0);
    fcb[0] = 1;
    for ([_]u8{ 15, 29, 30 }) |fn_num| {
        var regs: Regs = .{ .cl = fn_num };
        try std.testing.expectError(error.NotImplemented, callTFunction(&regs, &fcb, null, null));
    }
    try std.testing.expectEqual(@as(usize, 0), TestNetMgr.sent_count);
}

test "netreq C-42/43 CH count, T-21 BX zeroing, PRCREP DX preservation, and 9th server noteServer" {
    TestNetMgr.reset();
    TestDspchr.pid = 7;
    TestLink.node = 0x0120;
    const saved_cfg = sysgen_par.sys_config;
    defer sysgen_par.sys_config = saved_cfg;
    sysgen_par.sys_config.defdid = 0x0101;
    sysgen_par.sys_config.dskast[0] = .{ .flag = 0x80, .target = 0x0101 };
    init();

    // 1. C-42 / C-43 preserve multi-sector count in CH.
    var fcb: [36]u8 = @splat(0);
    fcb[0] = 1;
    @memcpy(fcb[1..12], "LOCK    DAT");

    for ([_]u8{ 42, 43 }) |fn_num| {
        var rep: [56]u8 = @splat(0);
        rep[0] = 56;
        rep[10] = msgfmt.FCD_REPLY | msgfmt.FCD_REP_FCB;
        TestNetMgr.pushReply(&rep);

        var regs: Regs = .{ .cl = fn_num, .ch = 5, .dl = 0x11, .dh = 0x22 };
        try callCFunction(&regs, &fcb, null, null);
        // DX must be preserved because reply has FCD_REP_FCB.
        try std.testing.expectEqual(@as(u8, 0x11), regs.dl);
        try std.testing.expectEqual(@as(u8, 0x22), regs.dh);
    }
    try std.testing.expectEqual(@as(usize, 2), TestNetMgr.sent_count);
    try std.testing.expectEqual(@as(u8, 42), TestNetMgr.sent_msgs[0][12]);
    try std.testing.expectEqual(@as(u8, 5), TestNetMgr.sent_msgs[0][13]); // CH = 5
    try std.testing.expectEqual(@as(u8, 43), TestNetMgr.sent_msgs[1][12]);
    try std.testing.expectEqual(@as(u8, 5), TestNetMgr.sent_msgs[1][13]); // CH = 5

    // 2. T-21 clears tx_regs.bl and tx_regs.bh before sending.
    TestNetMgr.reset();
    var t21_rep: [19]u8 = @splat(0);
    t21_rep[0] = 19;
    t21_rep[10] = msgfmt.FCD_REPLY;
    t21_rep[14] = 0x77; // DL in reply (no FCD_REP_FCB -> should overwrite regs.dl)
    t21_rep[15] = 0x88; // DH in reply
    TestNetMgr.pushReply(&t21_rep);

    var t21_regs: Regs = .{ .cl = 21, .dl = 0, .bl = 0xAA, .bh = 0xBB };
    try callTFunction(&t21_regs, null, null, null);
    try std.testing.expectEqual(@as(u8, 0), TestNetMgr.sent_msgs[0][16]); // BL = 0 on wire
    try std.testing.expectEqual(@as(u8, 0), TestNetMgr.sent_msgs[0][17]); // BH = 0 on wire
    try std.testing.expectEqual(@as(u8, 0x77), t21_regs.dl); // updated without FCD_REP_FCB
    try std.testing.expectEqual(@as(u8, 0x88), t21_regs.dh);

    // 3. noteServer returns false on 9th server and buildRequest does not set FCD_FIRST.
    var sess = Session.initFromConfig(8, sysgen_par.SysConfig.defaultConfig());
    for (0..MAX_SERVERS) |idx| {
        const did: u16 = 0x0200 + @as(u16, @intCast(idx));
        try std.testing.expect(sess.noteServer(.{ .did = did, .oid = 0x0120, .opr = 8, .lvl = 0 }));
    }
    try std.testing.expectEqual(MAX_SERVERS, sess.server_count);
    try std.testing.expect(!sess.noteServer(.{ .did = 0x0299, .oid = 0x0120, .opr = 8, .lvl = 0 }));

    var wire9: [msgfmt.MSG_MAX_LEN]u8 = undefined;
    _ = try buildRequest(&sess, 0x0120, 0x02AA, false, .{ .cl = 10 }, null, 0, null, &wire9);
    try std.testing.expect((wire9[10] & msgfmt.FCD_FIRST) == 0);
}

const TestAsk = struct {
    var asked: u32 = 0;
    var retries: u32 = 0;
    var last_info: DiskErrorInfo = undefined;
    var last_node: u16 = 0;

    fn answer(info: *const DiskErrorInfo, server_node: u16) u8 {
        asked += 1;
        last_info = info.*;
        last_node = server_node;
        if (retries == 0) return 'A';
        retries -= 1;
        return 'R';
    }

    /// B: is drive A: of the server.
    fn begin(answers: u32) void {
        TestNetMgr.reset();
        TestDspchr.pid = 7;
        TestLink.node = 0x0120;
        sysgen_par.sys_config.dskast[1] = .{ .flag = 0x80, .target = 0x0101 };
        init();
        setDiskErrorHandler(answer);
        asked = 0;
        retries = answers;
    }

    /// The reply to C-17 or C-18: a file with the one-letter name `name`, or no more.
    fn pushFound(name: ?u8) void {
        var msg: [184]u8 = @splat(0);
        msg[0] = 184;
        msg[10] = msgfmt.FCD_REPLY | msgfmt.FCD_REP_FCB | msgfmt.FCD_REP_REC;
        msg[11] = if (name == null) 0xFF else 1;
        const rec = msg[184 - 128 ..];
        @memset(rec, 0xE5);
        if (name) |c| {
            rec[32] = 0;
            @memcpy(rec[33..44], "           ");
            rec[33] = c;
        }
        TestNetMgr.pushReply(&msg);
    }

    fn search(func: u8, fcb: *[36]u8) Error!?u8 {
        var regs: Regs = .{ .cl = func };
        var rec: [128]u8 = undefined;
        try callCFunction(&regs, fcb, null, &rec);
        return if (regs.al > 3) null else rec[@as(usize, regs.al) * 32 + 1];
    }

    fn sentFunctions(expected: []const u8) !void {
        try std.testing.expectEqual(expected.len, TestNetMgr.sent_count);
        for (expected, 0..) |func, i| try std.testing.expectEqual(func, TestNetMgr.sent_msgs[i][12]);
    }
};

test "a server that stops answering is a drive that isn't ready, for programs only" {
    const saved_cfg = sysgen_par.sys_config;
    defer sysgen_par.sys_config = saved_cfg;
    defer setDiskErrorHandler(null);

    var fcb: [36]u8 = @splat(0);
    fcb[0] = 2;
    @memcpy(fcb[1..12], "???????????");

    // The kernel's own call: the error, and no question.
    TestAsk.begin(0);
    TestNetMgr.pushError(error.PeerCrashed);
    try std.testing.expectError(error.PeerCrashed, TestAsk.search(17, &fcb));
    try std.testing.expectEqual(@as(u32, 0), TestAsk.asked);

    // A program's call: Retry sends it again, Abort ends the program.
    TestAsk.begin(1);
    setInProgramCall(true);
    TestNetMgr.pushError(error.PeerCrashed);
    TestNetMgr.pushError(error.LinkDown);
    try std.testing.expectError(error.ServerAbort, TestAsk.search(17, &fcb));
    try std.testing.expectEqual(@as(u32, 2), TestAsk.asked);
    try std.testing.expectEqual(@as(u8, 2), TestAsk.last_info.err_type);
    try std.testing.expectEqual(@as(u8, 1), TestAsk.last_info.drive);
    try std.testing.expectEqual(@as(u16, 0x0101), TestAsk.last_node);
    try TestAsk.sentFunctions(&.{ 17, 17 });

    // T-41 for drive B is asked about, T-19 reports the error itself.
    TestAsk.begin(0);
    setInProgramCall(true);
    TestNetMgr.pushError(error.LinkDown);
    var regs: Regs = .{ .cl = 41, .ch = 0x11, .bl = 1 };
    var rec: [128]u8 = @splat(0);
    try std.testing.expectError(error.ServerAbort, callTFunction(&regs, null, &rec, &rec));
    TestNetMgr.pushError(error.LinkDown);
    regs = .{ .cl = 19, .dl = 1 };
    try std.testing.expectError(error.LinkDown, callTFunction(&regs, null, null, null));
    try std.testing.expectEqual(@as(u32, 1), TestAsk.asked);
}

test "C-18 repeats a search that the server has lost" {
    const saved_cfg = sysgen_par.sys_config;
    defer sysgen_par.sys_config = saved_cfg;
    defer setDiskErrorHandler(null);
    defer TestLink.epoch = 0;

    var fcb: [36]u8 = @splat(0);
    fcb[0] = 2;
    @memcpy(fcb[1..12], "???????????");

    // The link breaks on the third call. Retry begins again and goes on after B.
    TestAsk.begin(1);
    setInProgramCall(true);
    TestAsk.pushFound('A');
    TestAsk.pushFound('B');
    try std.testing.expectEqual(@as(?u8, 'A'), try TestAsk.search(17, &fcb));
    try std.testing.expectEqual(@as(?u8, 'B'), try TestAsk.search(18, &fcb));
    TestNetMgr.pushError(error.PeerCrashed);
    for ("ABC") |c| TestAsk.pushFound(c);
    try std.testing.expectEqual(@as(?u8, 'C'), try TestAsk.search(18, &fcb));
    try std.testing.expectEqual(@as(u32, 1), TestAsk.asked);
    try TestAsk.sentFunctions(&.{ 17, 18, 18, 17, 18, 18 });

    // The server restarts between two calls: nobody needs to be asked.
    TestNetMgr.reset();
    TestLink.epoch += 1;
    for ("ABC") |c| TestAsk.pushFound(c);
    TestAsk.pushFound(null);
    try std.testing.expectEqual(@as(?u8, null), try TestAsk.search(18, &fcb));
    try TestAsk.sentFunctions(&.{ 17, 18, 18, 18 });

    // A file before the last one has gone meanwhile: no silent gap.
    TestNetMgr.reset();
    TestLink.epoch += 1;
    for ("ACD") |c| TestAsk.pushFound(c);
    try std.testing.expectError(error.ServerAbort, TestAsk.search(18, &fcb));
    try std.testing.expectEqual(@as(u32, 2), TestAsk.asked);
}

test "the directory on a server drive is set again after the link was lost" {
    const saved_cfg = sysgen_par.sys_config;
    defer sysgen_par.sys_config = saved_cfg;
    defer setDiskErrorHandler(null);
    defer TestLink.epoch = 0;
    netdir.testReset();
    defer netdir.testReset();

    var fcb: [36]u8 = @splat(0);
    fcb[0] = 2;
    @memcpy(fcb[1..12], "ONE     TXT");
    var done: [56]u8 = @splat(0);
    done[0] = 56;
    done[10] = msgfmt.FCD_REPLY | msgfmt.FCD_REP_FCB;

    TestAsk.begin(0);
    setInProgramCall(true);
    netdir.note(7, 1, 0x0101, "SUB", 0);
    TestLink.epoch = 1;
    TestNetMgr.pushReply(done[0..56]); // CHDIR
    TestNetMgr.pushReply(&done);
    TestNetMgr.pushReply(&done);
    for (0..2) |_| {
        var regs: Regs = .{ .cl = 19 };
        try callCFunction(&regs, &fcb, null, null);
    }
    try TestAsk.sentFunctions(&.{ 41, 19, 19 });
    try std.testing.expect(std.mem.indexOf(u8, TestNetMgr.sent_msgs[0][0..TestNetMgr.sent_lens[0]], "/SUB\x00") != null);

    // It has gone: nothing is deleted in the root. After that the program has ended.
    TestNetMgr.reset();
    TestLink.epoch = 2;
    done[11] = 3;
    TestNetMgr.pushReply(&done);
    var regs: Regs = .{ .cl = 19 };
    try std.testing.expectError(error.ServerAbort, callCFunction(&regs, &fcb, null, null));
    try TestAsk.sentFunctions(&.{41});
    try std.testing.expect(!netdir.isAway(7, 1));
}
