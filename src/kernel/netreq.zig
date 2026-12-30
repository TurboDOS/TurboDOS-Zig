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

const std = @import("std");
const builtin = @import("builtin");

const hal = if (builtin.is_test) TestHal else @import("hal");
const dspchr = if (builtin.is_test) TestDspchr else @import("dspchr.zig");
const sysgen_par = @import("sysgen_par.zig");
const link_v3 = if (builtin.is_test) TestLink else @import("link_v3.zig");
const msgfmt = @import("msgfmt.zig");
const netmgr = if (builtin.is_test) TestNetMgr else @import("netmgr.zig");

pub const Error = error{
    InvalidDrive,
    InvalidDevice,
    LocalDevice,
    NotRemoteFunction,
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
    privileged: bool = true,
    compat: u8 = 0x80,
    current_drive: u8 = 0,
    servers: [MAX_SERVERS]ServerEntry = @splat(.{}),
    server_count: usize = 0,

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
        };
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
        }
        return true; // first message to this server
    }

    pub fn forgetServer(self: *Session, did: u16) void {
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

var sessions: [MAX_SESSIONS]Session = @splat(.{});
var disk_error_handler: ?DiskErrorHandler = null;

pub fn init() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    sessions = @splat(.{});
    disk_error_handler = null;
}

pub fn setDiskErrorHandler(handler: ?DiskErrorHandler) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    disk_error_handler = handler;
}

pub fn currentSession() *Session {
    const pid = dspchr.currentPid();
    return sessionForPid(pid);
}

pub fn sessionForPid(pid: u8) *Session {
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
    // Fallback: reuse slot 0 if all slots occupied
    sessions[0] = Session.initFromConfig(pid, cfg);
    return &sessions[0];
}

pub fn setCurrentDrive(drv: u8) void {
    currentSession().current_drive = drv & 0x0F;
}

pub fn setUser(user: u8) void {
    currentSession().user = user & msgfmt.USR_NUM_MASK;
}

pub fn setCompat(compat: u8) void {
    currentSession().compat = compat;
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
    cfg: sysgen_par.SysConfig,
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

    return switch (resolveTableEntry(cfg.dskast, drv_idx)) {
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

    const rptr: *const msgfmt.MsgRegs = @ptrCast(reply[msgfmt.MSG_HDR_LEN..msgfmt.MSG_BASE_LEN]);
    regs.al = rptr.al;
    regs.cl = rptr.cl;
    regs.ch = rptr.ch;
    regs.dl = rptr.dl;
    regs.dh = rptr.dh;
    regs.bl = rptr.bl;
    regs.bh = rptr.bh;

    const fcd = reply[10];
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
    if (req.len < msgfmt.MSG_HDR_LEN) return error.InvalidLength;

    const local_node = readLe16(req[4..6]);
    const opr = req[8];

    const mbx = netmgr.openMailbox(opr, local_node, dest_did) catch |err| return mapNetmgrError(err);
    defer netmgr.closeMailbox(mbx);

    netmgr.sendNoWait(req) catch |err| {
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

/// High-level helper for Step 1.5 (`vfs.zig` / `tdfsd_fs.zig`): sends a C-function over the network.
pub fn callCFunction(
    regs: *Regs,
    fcb: ?*[36]u8,
    dma_in: ?*const [128]u8,
    dma_out: ?*[128]u8,
) Error!void {
    const fcd = msgfmt.cFnFmt(regs.cl);
    if (fcd == 0) return error.NotRemoteFunction;

    const cfg = sysgen_par.readConfig();
    const session = currentSession();
    const local_node = link_v3.myNode();

    var dest_did: u16 = cfg.defdid;
    var remote_drive: u8 = 0;

    if ((fcd & msgfmt.FCD_REQ_FCB) != 0) {
        const fcb_ptr = fcb orelse return error.MissingFcb;
        const resolved = try resolveFcbDrive(cfg, fcb_ptr[0], session.current_drive);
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

    try exchangeRaw(session, dest_did, req_buf[0..req_len], regs, fcb, dma_out);
}

/// High-level helper for Step 1.5 (`vfs.zig` / `tdfsd_fs.zig`): sends a T-function over the network.
pub fn callTFunction(
    regs: *Regs,
    fcb: ?*[36]u8,
    dma_in: ?*const [128]u8,
    dma_out: ?*[128]u8,
) Error!void {
    if (regs.cl == 0) {
        try resetSession();
        regs.al = 0;
        return;
    }

    const cfg = sysgen_par.readConfig();
    const session = currentSession();
    const local_node = link_v3.myNode();

    var tx_regs = regs.*;
    var dest_did: u16 = cfg.defdid;
    var remote_drive: u8 = 0;

    const fcd = msgfmt.tFnFmt(tx_regs.cl);
    if ((fcd & msgfmt.FCD_REQ_FCB) != 0) {
        const fcb_ptr = fcb orelse return error.MissingFcb;
        const resolved = try resolveFcbDrive(cfg, fcb_ptr[0], session.current_drive);
        dest_did = resolved.did;
        remote_drive = resolved.unit;
    } else switch (tx_regs.cl) {
        // Drive in DL: T-11, 19, 20, 21, 25, 26, 42
        11, 19, 20, 21, 25, 26, 42 => {
            switch (resolveTableEntry(cfg.dskast, tx_regs.dl)) {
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
                    1 => switch (resolveTableEntry(cfg.dskast, ch)) {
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

    try exchangeRaw(session, dest_did, req_buf[0..req_len], regs, fcb, dma_out);
}

/// `RSTFCN` (`T-0`): sends a `FCD_LAST` logoff message to every contacted server
/// in the current process's session and clears the contacted server list.
pub fn resetSession() Error!void {
    const session = currentSession();
    const local_node = link_v3.myNode();

    var first_err: ?Error = null;
    var i: usize = 0;
    while (i < session.server_count) : (i += 1) {
        const srv = session.servers[i];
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

    session.server_count = 0;
    if (first_err) |e| return e;
}

// --- Host unit tests ---

const TestHal = struct {
    pub fn disableInterrupts() usize {
        return 1;
    }

    pub fn restoreInterrupts(_: usize) void {}
};

const TestDspchr = struct {
    var pid: u8 = 7;

    pub fn currentPid() u8 {
        return pid;
    }
};

const TestLink = struct {
    var node: u16 = 0x0120;

    pub fn myNode() u16 {
        return node;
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
        queued_count += 1;
    }

    pub fn openMailbox(opr: u8, local_node: u16, remote_node: u16) TestNetMgr.Error!*Mailbox {
        mbx_inst = .{ .opr = opr, .local_node = local_node, .remote_node = remote_node };
        return &mbx_inst;
    }

    pub fn closeMailbox(_: *Mailbox) void {}

    pub fn sendNoWait(msg: []const u8) TestNetMgr.Error!void {
        if (sent_count >= sent_msgs.len) return error.TxFailed;
        @memcpy(sent_msgs[sent_count][0..msg.len], msg);
        sent_lens[sent_count] = msg.len;
        sent_count += 1;
    }

    pub fn receiveMailbox(_: *Mailbox, reply_out: []u8) TestNetMgr.Error!usize {
        if (queued_count == 0) return error.PeerCrashed;
        const n = queued_lens[queued_head];
        @memcpy(reply_out[0..n], queued_replies[queued_head][0..n]);
        queued_head = (queued_head + 1) % queued_replies.len;
        queued_count -= 1;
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

    var out_regs: Regs = .{};
    var out_dma: [128]u8 = undefined;
    try unpackReply(&rep, &out_regs, &caller_fcb, &out_dma);
    try std.testing.expectEqual(@as(u8, 0x00), out_regs.al);
    try std.testing.expectEqual(@as(u8, 0x11), out_regs.cl);
    try std.testing.expectEqual(@as(u8, 0x22), out_regs.ch);
    try std.testing.expectEqual(@as(u8, 0x33), out_regs.dl);
    try std.testing.expectEqual(@as(u8, 0x44), out_regs.dh);
    try std.testing.expectEqual(@as(u8, 0x55), out_regs.bl);
    try std.testing.expectEqual(@as(u8, 0x66), out_regs.bh);
    try std.testing.expectEqual(@as(u8, 0), caller_fcb[0]); // preserved!
    try std.testing.expectEqualSlices(u8, "NEWNAME BIN", caller_fcb[1..12]);
    try std.testing.expectEqual(@as(u8, 0x77), caller_fcb[16]);
    try std.testing.expectEqual(@as(u8, 0x99), caller_fcb[35]);
    try std.testing.expectEqualSlices(u8, rep[56..184], &out_dma);

    // 6. T-0 (resetSession) sends FCD_LAST to every contacted server and clears list.
    const cur_sess = currentSession();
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
