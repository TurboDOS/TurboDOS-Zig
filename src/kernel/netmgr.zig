//! TurboDOS Network Message Manager (`NETMGR`)
//!
//! Strictly CPU- and board-independent: relies only on `hal`, `dspchr`,
//! `link_v3`, and `msgfmt`.
//!
//! Responsibilities (matching `TurboDOS86/NETMGR.A`):
//! - Background circuit receive process (`netmgrRxProc`) pulling events from `link_v3`.
//! - Reply delivery: matches `FCD_REPLY` messages to waiting mailboxes by
//!   `opr` (unique process ID) and `did == myNode()`, waking the waiter's semaphore.
//! - `NOSVC`: incoming requests (`FCD_REPLY` clear) that `request_hook` doesn't serve are bounced with `did`/`sid`
//!   swapped, `FCD_REPLY` set, `FCD_CONT` clear, and `AL = 0xFF`.
//! - Crash/restart/unreachable notifications wake all affected waiting mailboxes.

const std = @import("std");
const builtin = @import("builtin");

const hal = if (builtin.is_test) TestHal else @import("hal");
const dspchr = if (builtin.is_test) TestDspchr else @import("dspchr.zig");
const link_v3 = if (builtin.is_test) TestLink else @import("link_v3.zig");
const msgfmt = @import("msgfmt.zig");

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

pub const Stats = struct {
    rx_replies: u64 = 0,
    rx_requests_nosvc: u64 = 0,
    unmatched_replies: u64 = 0,
    crash_wakeups: u64 = 0,
    restart_wakeups: u64 = 0,
    unreach_wakeups: u64 = 0,
    dropped_full: u64 = 0,
};

const MAX_MAILBOXES: usize = 16;
const MAX_QUEUED_REPLIES: usize = 32;

const ReplyItem = struct {
    next: ?*ReplyItem = null,
    len: u16 = 0,
    data: [msgfmt.MSG_MAX_LEN]u8 = @splat(0),
};

pub const Mailbox = struct {
    in_use: bool = false,
    opr: u8 = 0,
    local_node: u16 = 0,
    remote_node: u16 = 0,
    opened_epoch: u64 = 0,
    sem: dspchr.Semaphore = dspchr.Semaphore.init(0),
    head: ?*ReplyItem = null,
    tail: ?*ReplyItem = null,
    abort_err: ?Error = null,
};

var initialized: bool = false;
var started: bool = false;
var mailboxes: [MAX_MAILBOXES]Mailbox = @splat(.{});
var reply_pool_storage: [MAX_QUEUED_REPLIES]ReplyItem = @splat(.{});
var reply_free_head: ?*ReplyItem = null;
var stat_counters: Stats = .{};
/// Serves requests from other machines (`usrsup`). False: this one is not served.
pub var request_hook: ?*const fn (msg: []const u8) bool = null;

inline fn readLe16(bytes: []const u8) u16 {
    return @as(u16, bytes[0]) | (@as(u16, bytes[1]) << 8);
}

inline fn writeLe16(bytes: []u8, val: u16) void {
    bytes[0] = @truncate(val);
    bytes[1] = @truncate(val >> 8);
}

fn resetPoolsLocked() void {
    mailboxes = @splat(.{});
    reply_free_head = null;
    for (0..MAX_QUEUED_REPLIES) |i| {
        reply_pool_storage[i] = .{};
        reply_pool_storage[i].next = reply_free_head;
        reply_free_head = &reply_pool_storage[i];
    }
}

fn allocReplyItemLocked() ?*ReplyItem {
    const item = reply_free_head orelse return null;
    reply_free_head = item.next;
    item.next = null;
    return item;
}

fn freeReplyItemLocked(item: *ReplyItem) void {
    item.next = reply_free_head;
    reply_free_head = item;
}

pub fn init() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    resetPoolsLocked();
    stat_counters = .{};
    initialized = true;
    started = false;
}

pub fn start() void {
    if (!initialized or started) return;
    started = true;
    _ = dspchr.createProcess("netmgr_rx", netmgrRxProc, 0) catch
        @panic("netmgr: failed to create netmgr_rx process");
}

/// Registers a reply mailbox before sending a request so fast replies cannot race.
pub fn openMailbox(opr: u8, local_node: u16, remote_node: u16) Error!*Mailbox {
    if (!initialized) return error.NotInitialized;

    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    const epoch = link_v3.crashEpoch();
    for (&mailboxes) |*mbx| {
        if (!mbx.in_use) {
            mbx.* = .{
                .in_use = true,
                .opr = opr,
                .local_node = local_node,
                .remote_node = remote_node,
                .opened_epoch = epoch,
                .sem = dspchr.Semaphore.init(0),
                .head = null,
                .tail = null,
                .abort_err = null,
            };
            return mbx;
        }
    }
    return error.MailboxFull;
}

/// Releases a mailbox and returns any unread reply buffers to the pool.
pub fn closeMailbox(mbx: *Mailbox) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    var cur = mbx.head;
    while (cur) |item| {
        const next = item.next;
        freeReplyItemLocked(item);
        cur = next;
    }
    mbx.head = null;
    mbx.tail = null;
    mbx.abort_err = null;
    mbx.in_use = false;
}

/// Waits on `mbx` for the next reply message or peer crash/restart error.
pub fn receiveMailbox(mbx: *Mailbox, reply_out: []u8) Error!usize {
    mbx.sem.wait();

    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    if (mbx.head) |item| {
        mbx.head = item.next;
        if (mbx.head == null) {
            mbx.tail = null;
        }
        const n: usize = item.len;
        if (reply_out.len < n) {
            freeReplyItemLocked(item);
            return error.BufferTooSmall;
        }
        @memcpy(reply_out[0..n], item.data[0..n]);
        freeReplyItemLocked(item);
        return n;
    }

    if (mbx.abort_err) |err| {
        return err;
    }
    return error.PeerCrashed;
}

fn mapSendError(err: link_v3.SendError) Error {
    return switch (err) {
        error.NotInitialized => error.NotInitialized,
        error.LinkDown => error.LinkDown,
        error.InvalidLength => error.InvalidLength,
        error.PeerCrashed => error.PeerCrashed,
        error.PeerRestarted => error.PeerRestarted,
        error.TxFailed => error.TxFailed,
        error.EpochOver => error.EpochOver,
    };
}

/// Sends a message without registering a reply mailbox (e.g. `NOSVC` or 12-byte `SVERR` answer).
pub fn sendNoWait(msg: []const u8) Error!void {
    return sendNoWaitIn(msg, null);
}

/// The same, but only in the link epoch `epoch` (`link_v3.sendDataIn`).
pub fn sendNoWaitIn(msg: []const u8, epoch: ?u64) Error!void {
    if (!initialized) return error.NotInitialized;
    if (msg.len < msgfmt.MSG_HDR_LEN or msg.len > msgfmt.MSG_MAX_LEN) {
        return error.InvalidLength;
    }
    link_v3.sendDataIn(msg, epoch) catch |err| return mapSendError(err);
}

/// Sends a request and waits for its matching reply (or peer crash/restart).
pub fn sendAndWaitReply(req: []const u8, reply_out: []u8) Error!usize {
    if (!initialized) return error.NotInitialized;
    if (req.len < msgfmt.MSG_HDR_LEN or req.len > msgfmt.MSG_MAX_LEN) {
        return error.InvalidLength;
    }

    const did = readLe16(req[1..3]);
    const sid = readLe16(req[4..6]);
    const opr = req[8];

    const mbx = try openMailbox(opr, sid, did);
    defer closeMailbox(mbx);

    try sendNoWait(req);
    return try receiveMailbox(mbx, reply_out);
}

/// Builds a `NOSVC` error reply matching `TurboDOS86/NETMGR.A`:
/// swaps `MSGDID`/`MSGSID`, clears `FCD_CONT`, sets `FCD_REPLY`, sets `AL = 0xFF`.
pub fn buildNosvcReply(req: []const u8, out: *[msgfmt.MSG_MAX_LEN]u8) Error!usize {
    if (req.len < msgfmt.MSG_HDR_LEN or req.len > msgfmt.MSG_MAX_LEN) {
        return error.InvalidLength;
    }
    const out_len: usize = @max(req.len, msgfmt.MSG_BASE_LEN);
    @memset(out[0..out_len], 0);
    @memcpy(out[0..req.len], req);

    // MSGLEN (preserved for >= 19-byte requests, raised to 19 if request lacked AL byte)
    out[0] = @intCast(out_len);
    // XCHGSD: swap MSGDID (bytes 1..2) and MSGSID (bytes 4..5)
    const orig_did = readLe16(req[1..3]);
    const orig_sid = readLe16(req[4..6]);
    writeLe16(out[1..3], orig_sid);
    writeLe16(out[4..6], orig_did);
    // Clear FCD_CONT (bit 2), set FCD_REPLY (bit 7)
    out[10] = (req[10] & ~msgfmt.FCD_CONT) | msgfmt.FCD_REPLY;
    // AL = 0xFF (-1 error)
    out[11] = 0xFF;
    return out_len;
}

fn deliverReply(msg: []const u8, my_node: u16) void {
    if (msg.len < msgfmt.MSG_HDR_LEN) return;
    const did = readLe16(msg[1..3]);
    const opr = msg[8];

    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    if (did != my_node) {
        stat_counters.unmatched_replies += 1;
        return;
    }

    for (&mailboxes) |*mbx| {
        if (mbx.in_use and mbx.opr == opr and mbx.local_node == did) {
            const item = allocReplyItemLocked() orelse {
                stat_counters.dropped_full += 1;
                return;
            };
            item.len = @intCast(msg.len);
            @memcpy(item.data[0..msg.len], msg);
            if (mbx.tail) |t| {
                t.next = item;
            } else {
                mbx.head = item;
            }
            mbx.tail = item;
            stat_counters.rx_replies += 1;
            mbx.sem.signal();
            return;
        }
    }

    stat_counters.unmatched_replies += 1;
}

fn abortMailboxesInternal(node: u16, wake_all_on_peer: bool, err: Error, event_epoch: ?u64) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    for (&mailboxes) |*mbx| {
        if (!mbx.in_use) continue;
        if (event_epoch) |ep| {
            if (mbx.opened_epoch >= ep) continue;
        }
        if (mbx.remote_node == node or (wake_all_on_peer and node == link_v3.peerNode())) {
            if (mbx.abort_err == null) {
                mbx.abort_err = err;
                switch (err) {
                    error.PeerRestarted => stat_counters.restart_wakeups += 1,
                    else => stat_counters.crash_wakeups += 1,
                }
                mbx.sem.signal();
            }
        }
    }
}

pub fn abortMailboxesForNode(node: u16, err: Error, event_epoch: u64) void {
    abortMailboxesInternal(node, true, err, event_epoch);
}

fn handleEvent(ev: link_v3.Event, my_node: u16, nosvc_capture: ?*[msgfmt.MSG_MAX_LEN]u8) ?usize {
    switch (ev) {
        .data => |d| {
            const msg = d.slice();
            if (msg.len < msgfmt.MSG_HDR_LEN) return null;
            const fcd = msg[10];
            if ((fcd & msgfmt.FCD_REPLY) != 0) {
                deliverReply(msg, my_node);
                return null;
            }
            if (request_hook) |serve| {
                if (readLe16(msg[1..3]) == my_node and serve(msg)) return null;
            }
            // Incoming request from another machine: reply with NOSVC.
            var nosvc_buf: [msgfmt.MSG_MAX_LEN]u8 = undefined;
            const n = buildNosvcReply(msg, &nosvc_buf) catch return null;
            if (nosvc_capture) |cap| {
                @memcpy(cap[0..n], nosvc_buf[0..n]);
            }
            stat_counters.rx_requests_nosvc += 1;
            sendNoWait(nosvc_buf[0..n]) catch {};
            return n;
        },
        .peer_crashed => |ne| {
            abortMailboxesForNode(ne.node, error.PeerCrashed, ne.epoch);
            return null;
        },
        .peer_restarted => |ne| {
            abortMailboxesForNode(ne.node, error.PeerRestarted, ne.epoch);
            return null;
        },
        .unreach => |node| {
            const irq = hal.disableInterrupts();
            stat_counters.unreach_wakeups += 1;
            hal.restoreInterrupts(irq);
            abortMailboxesInternal(node, false, error.PeerCrashed, null);
            return null;
        },
    }
}

fn netmgrRxProc(_: usize) callconv(.c) void {
    while (true) {
        const ev = link_v3.nextEvent();
        _ = handleEvent(ev, link_v3.myNode(), null);
    }
}

/// Test hook allowing unit and live tests to inject simulated link events directly
/// through `netmgr`'s event dispatcher and optionally inspect the generated `NOSVC` reply.
pub fn handleIncomingForTest(
    ev: link_v3.Event,
    my_node_override: ?u16,
    nosvc_out: ?*[msgfmt.MSG_MAX_LEN]u8,
) ?usize {
    const my_node = my_node_override orelse link_v3.myNode();
    return handleEvent(ev, my_node, nosvc_out);
}

pub fn stats() Stats {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return stat_counters;
}

// --- Host unit tests ---

const TestHal = struct {
    pub fn disableInterrupts() usize {
        return 1;
    }

    pub fn restoreInterrupts(_: usize) void {}
};

const TestDspchr = struct {
    pub const Semaphore = struct {
        count: isize = 0,

        pub fn init(initial: isize) Semaphore {
            return .{ .count = initial };
        }

        pub fn wait(self: *Semaphore) void {
            self.count -= 1;
        }

        pub fn signal(self: *Semaphore) void {
            self.count += 1;
        }
    };

    pub fn createProcess(_: []const u8, _: anytype, _: usize) !*u8 {
        unreachable;
    }
};

const TestLink = struct {
    pub const SendError = error{
        NotInitialized,
        LinkDown,
        InvalidLength,
        PeerCrashed,
        PeerRestarted,
        TxFailed,
        EpochOver,
    };

    pub const DataMsg = struct {
        len: u16 = 0,
        data: [msgfmt.MSG_MAX_LEN]u8 = @splat(0),

        pub fn slice(self: *const DataMsg) []const u8 {
            return self.data[0..self.len];
        }
    };

    pub const NodeEvent = struct {
        node: u16,
        epoch: u64,
    };

    pub const Event = union(enum) {
        data: DataMsg,
        peer_crashed: NodeEvent,
        peer_restarted: NodeEvent,
        unreach: u16,
    };

    var cur_my_node: u16 = 0x0120;
    var cur_peer_node: u16 = 0x0101;
    var cur_crash_epoch: u64 = 0;
    var tx_capture: [8][msgfmt.MSG_MAX_LEN]u8 = undefined;
    var tx_lens: [8]usize = @splat(0);
    var tx_count: usize = 0;

    fn reset() void {
        cur_my_node = 0x0120;
        cur_peer_node = 0x0101;
        cur_crash_epoch = 0;
        tx_count = 0;
    }

    pub fn crashEpoch() u64 {
        return cur_crash_epoch;
    }

    pub fn myNode() u16 {
        return cur_my_node;
    }

    pub fn peerNode() u16 {
        return cur_peer_node;
    }

    pub fn sendDataIn(payload: []const u8, epoch: ?u64) SendError!void {
        if (epoch) |e| if (e != cur_crash_epoch) return error.EpochOver;
        if (tx_count >= tx_capture.len) return error.TxFailed;
        @memcpy(tx_capture[tx_count][0..payload.len], payload);
        tx_lens[tx_count] = payload.len;
        tx_count += 1;
    }

    pub fn nextEvent() Event {
        unreachable;
    }
};

test "netmgr NOSVC reply matches NETMGR.A byte-for-byte" {
    TestLink.reset();
    init();

    // Simulated incoming 19-byte request from node 0x0101 to 0x0120 with FCD_CONT set.
    var req: TestLink.DataMsg = .{ .len = 19 };
    req.data[0] = 19; // MSGLEN
    req.data[1] = 0x20; // MSGDID lo = 0x0120
    req.data[2] = 0x01; // MSGDID hi
    req.data[3] = 5; // MSGPID
    req.data[4] = 0x01; // MSGSID lo = 0x0101
    req.data[5] = 0x01; // MSGSID hi
    req.data[6] = 0x01; // MSGOID lo
    req.data[7] = 0x01; // MSGOID hi
    req.data[8] = 5; // MSGOPR
    req.data[9] = 1; // MSGLVL
    req.data[10] = msgfmt.FCD_FIRST | msgfmt.FCD_CONT; // 0x05 (no FCD_REPLY)
    req.data[11] = 0x00; // AL
    req.data[12] = 10; // CL (T-10)
    req.data[18] = msgfmt.USR_TFN;

    var nosvc_out: [msgfmt.MSG_MAX_LEN]u8 = undefined;
    const n = handleIncomingForTest(.{ .data = req }, 0x0120, &nosvc_out).?;
    try std.testing.expectEqual(@as(usize, 19), n);
    try std.testing.expectEqual(@as(usize, 1), TestLink.tx_count);
    try std.testing.expectEqualSlices(u8, nosvc_out[0..19], TestLink.tx_capture[0][0..19]);

    // Exact byte verification:
    try std.testing.expectEqual(@as(u8, 19), nosvc_out[0]); // MSGLEN
    try std.testing.expectEqual(@as(u8, 0x01), nosvc_out[1]); // swapped MSGDID = 0x0101
    try std.testing.expectEqual(@as(u8, 0x01), nosvc_out[2]);
    try std.testing.expectEqual(@as(u8, 5), nosvc_out[3]); // MSGPID preserved
    try std.testing.expectEqual(@as(u8, 0x20), nosvc_out[4]); // swapped MSGSID = 0x0120
    try std.testing.expectEqual(@as(u8, 0x01), nosvc_out[5]);
    try std.testing.expectEqual(@as(u8, 0x01), nosvc_out[6]); // MSGOID preserved
    try std.testing.expectEqual(@as(u8, 0x01), nosvc_out[7]);
    try std.testing.expectEqual(@as(u8, 5), nosvc_out[8]); // MSGOPR preserved
    try std.testing.expectEqual(@as(u8, 1), nosvc_out[9]); // MSGLVL preserved
    try std.testing.expectEqual(msgfmt.FCD_FIRST | msgfmt.FCD_REPLY, nosvc_out[10]); // FCD_CONT cleared, FCD_REPLY set
    try std.testing.expectEqual(@as(u8, 0xFF), nosvc_out[11]); // AL = 0xFF
    try std.testing.expectEqual(@as(u8, 10), nosvc_out[12]); // CL preserved
    try std.testing.expectEqual(msgfmt.USR_TFN, nosvc_out[18]);
}

test "netmgr reply matching by opr + did and crash/restart/unreach wakeups" {
    TestLink.reset();
    init();

    const mbx_a = try openMailbox(3, 0x0120, 0x0101);
    defer closeMailbox(mbx_a);
    const mbx_b = try openMailbox(4, 0x0120, 0x0201);
    defer closeMailbox(mbx_b);

    // Reply for wrong DID is ignored.
    var wrong_did: TestLink.DataMsg = .{ .len = 19 };
    wrong_did.data[0] = 19;
    wrong_did.data[1] = 0x21; // 0x0121 != 0x0120
    wrong_did.data[2] = 0x01;
    wrong_did.data[8] = 3; // opr
    wrong_did.data[10] = msgfmt.FCD_REPLY;
    _ = handleIncomingForTest(.{ .data = wrong_did }, 0x0120, null);
    try std.testing.expectEqual(@as(isize, 0), mbx_a.sem.count);

    // Matching reply for opr=3, did=0x0120 delivers and wakes mbx_a.
    var good_rep: TestLink.DataMsg = .{ .len = 19 };
    good_rep.data[0] = 19;
    good_rep.data[1] = 0x20;
    good_rep.data[2] = 0x01;
    good_rep.data[4] = 0x01;
    good_rep.data[5] = 0x01;
    good_rep.data[8] = 3; // opr
    good_rep.data[10] = msgfmt.FCD_REPLY;
    good_rep.data[11] = 0x42;
    _ = handleIncomingForTest(.{ .data = good_rep }, 0x0120, null);
    try std.testing.expectEqual(@as(isize, 1), mbx_a.sem.count);

    var out: [msgfmt.MSG_MAX_LEN]u8 = undefined;
    const got = try receiveMailbox(mbx_a, &out);
    try std.testing.expectEqual(@as(usize, 19), got);
    try std.testing.expectEqual(@as(u8, 0x42), out[11]);

    // .unreach 0x0201 wakes mbx_b with error.PeerCrashed without waking mbx_a.
    _ = handleIncomingForTest(.{ .unreach = 0x0201 }, 0x0120, null);
    try std.testing.expectEqual(@as(isize, 0), mbx_a.sem.count);
    try std.testing.expectEqual(@as(isize, 1), mbx_b.sem.count);
    try std.testing.expectError(error.PeerCrashed, receiveMailbox(mbx_b, &out));

    // .peer_restarted 0x0101 with epoch=1 wakes mbx_a (opened_epoch=0 < 1) with error.PeerRestarted.
    TestLink.cur_crash_epoch = 1;
    _ = handleIncomingForTest(.{ .peer_restarted = .{ .node = 0x0101, .epoch = 1 } }, 0x0120, null);
    try std.testing.expectEqual(@as(isize, 1), mbx_a.sem.count);
    try std.testing.expectError(error.PeerRestarted, receiveMailbox(mbx_a, &out));
}

test "netmgr stale peer_crashed does not abort mailbox opened at or after crash epoch" {
    TestLink.reset();
    init();

    // Mailbox opened BEFORE crash (epoch 0).
    const pre_crash_mbx = try openMailbox(10, 0x0120, 0x0101);
    defer closeMailbox(pre_crash_mbx);
    try std.testing.expectEqual(@as(u64, 0), pre_crash_mbx.opened_epoch);

    // Crash happens: epoch advances to 1 before netmgrRxProc consumes the event.
    TestLink.cur_crash_epoch = 1;

    // Caller immediately opens retry mailbox at epoch 1.
    const retry_mbx = try openMailbox(11, 0x0120, 0x0101);
    defer closeMailbox(retry_mbx);
    try std.testing.expectEqual(@as(u64, 1), retry_mbx.opened_epoch);

    // Stale peer_crashed(epoch=1) arrives: must abort pre_crash_mbx (0 < 1), NOT retry_mbx (1 < 1 false).
    _ = handleIncomingForTest(.{ .peer_crashed = .{ .node = 0x0101, .epoch = 1 } }, 0x0120, null);
    try std.testing.expectEqual(@as(isize, 1), pre_crash_mbx.sem.count);
    try std.testing.expectEqual(@as(isize, 0), retry_mbx.sem.count);
    try std.testing.expect(retry_mbx.abort_err == null);

    var out: [msgfmt.MSG_MAX_LEN]u8 = undefined;
    try std.testing.expectError(error.PeerCrashed, receiveMailbox(pre_crash_mbx, &out));

    // Real reply arrives for retry_mbx: delivered cleanly with unmatched_replies == 0.
    var rep: TestLink.DataMsg = .{ .len = 19 };
    rep.data[0] = 19;
    rep.data[1] = 0x20;
    rep.data[2] = 0x01;
    rep.data[4] = 0x01;
    rep.data[5] = 0x01;
    rep.data[8] = 11;
    rep.data[10] = msgfmt.FCD_REPLY;
    rep.data[11] = 0x00;
    _ = handleIncomingForTest(.{ .data = rep }, 0x0120, null);

    try std.testing.expectEqual(@as(isize, 1), retry_mbx.sem.count);
    const got = try receiveMailbox(retry_mbx, &out);
    try std.testing.expectEqual(@as(usize, 19), got);
    try std.testing.expectEqual(@as(u64, 0), stats().unmatched_replies);
}
