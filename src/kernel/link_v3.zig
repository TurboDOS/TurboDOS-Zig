//! Portable `tdfsd` Link Protocol v3 over Ethernet `0x88B5` (`CKTVIO`).
//!
//! Strictly CPU- and board-independent: uses only `hal` and `dspchr`.
//! Wire format matches `tdfsd/src/link.c` & `tdfsd/docs/link-protocol.md`:
//!   dst[6] + src[6] + 0x88 0xB5 + plen_le16 + type + seq + payload[0..plen]
//!   (zero-padded to 60 bytes minimum on TX; no byte stuffing, no CRC-16).

const std = @import("std");
const builtin = @import("builtin");

const hal = if (builtin.is_test) TestHal else @import("hal");
const dspchr = if (builtin.is_test) TestDspchr else @import("dspchr.zig");
const enable_debug_hooks: bool = if (builtin.is_test) true else (@import("build_options").test_link or @import("build_options").test_netreq);

pub const ETH_TDFS: u16 = 0x88B5;
pub const ETH_HDR_LEN: usize = 14;
pub const LINK_HDR_LEN: usize = 4; // plen_le16 (2) + type (1) + seq (1)
pub const FRAME_HDR_LEN: usize = ETH_HDR_LEN + LINK_HDR_LEN; // 18 bytes
pub const MIN_ETH_FRAME: usize = 60;
pub const MAX_MSG_LEN: usize = 184;
pub const MAX_ETH_FRAME: usize = FRAME_HDR_LEN + MAX_MSG_LEN; // 202 bytes
pub const MIN_TURBODOS_HDR: usize = 11;

pub const FT_DATA: u8 = 0x01;
pub const FT_ACK: u8 = 0x02;
pub const FT_HELLO: u8 = 0x03;
pub const FT_PING: u8 = 0x04;
pub const FT_PONG: u8 = 0x05;
pub const FT_UNREACH: u8 = 0x06;

pub const LK_VERSION: u8 = 3;

pub const SEQ_BIT: u8 = 0x01;
pub const SEQ_ACKNOW: u8 = 0x20;
pub const SEQ_PIGGY_SEQ: u8 = 0x40;
pub const SEQ_PIGGY: u8 = 0x80;

pub const HF_POLLED: u8 = 0x01;
pub const HF_ASSIGN: u8 = 0x02;
pub const HF_SERVER: u8 = 0x04;
pub const HF_CTRL: u8 = 0x08;

pub const NODE_ANY: u16 = 0x0100;
pub const BROADCAST_MAC: [6]u8 = .{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };

// Timers in 50 Hz ticks (1 tick = 20 ms).
pub const ACK_HOLD_TICKS: u64 = 2; // 40 ms
pub const RETRY_TICKS: u64 = 25; // 500 ms
pub const MAX_TX_SENDS: u8 = 6; // 6 sends = 3.0 s
pub const HELLO_TICKS: u64 = 50; // 1000 ms
pub const PING_IDLE_TICKS: u64 = 100; // 2000 ms
pub const MAX_SILENCE_PINGS: u8 = 3; // ~8 s total before peer timeout

/// Wire layout of the 18-byte Ethernet + link header.
pub const EthLinkHeader = extern struct {
    dst: [6]u8,
    src: [6]u8,
    ethertype_hi: u8,
    ethertype_lo: u8,
    len_lo: u8,
    len_hi: u8,
    frame_type: u8,
    seq: u8,
};

/// Wire layout of the 10-byte HELLO v3 payload.
pub const HelloWireV3 = extern struct {
    version: u8,
    flags: u8,
    node: u16 align(1),
    boot_id: u32 align(1),
    assigned_node: u16 align(1),
};

comptime {
    if (@sizeOf(EthLinkHeader) != FRAME_HDR_LEN) @compileError("EthLinkHeader must be 18 bytes");
    if (@offsetOf(EthLinkHeader, "ethertype_hi") != 12) @compileError("EthLinkHeader ethertype offset");
    if (@offsetOf(EthLinkHeader, "len_lo") != 14) @compileError("EthLinkHeader len offset");
    if (@offsetOf(EthLinkHeader, "frame_type") != 16) @compileError("EthLinkHeader frame_type offset");
    if (@offsetOf(EthLinkHeader, "seq") != 17) @compileError("EthLinkHeader seq offset");
    if (@sizeOf(HelloWireV3) != 10) @compileError("HelloWireV3 must be 10 bytes");
    if (@offsetOf(HelloWireV3, "boot_id") != 4) @compileError("HelloWireV3 boot_id offset");
    if (@offsetOf(HelloWireV3, "assigned_node") != 8) @compileError("HelloWireV3 assigned_node offset");
}

pub const Config = struct {
    par_node: u16 = NODE_ANY,
    default_peer_node: u16 = 0x0101,
};

pub const SendError = error{
    NotInitialized,
    LinkDown,
    InvalidLength,
    PeerCrashed,
    PeerRestarted,
    TxFailed,
    /// Not sent: the link has been lost since the epoch the caller meant.
    EpochOver,
};

pub const DataMsg = struct {
    len: u16 = 0,
    data: [MAX_MSG_LEN]u8 = @splat(0),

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

pub const Stats = struct {
    tx_frames: u64 = 0,
    rx_frames: u64 = 0,
    tx_data: u64 = 0,
    rx_data: u64 = 0,
    tx_retries: u64 = 0,
    rx_dups: u64 = 0,
    piggy_acks_sent: u64 = 0,
    piggy_acks_recv: u64 = 0,
    bad_frames: u64 = 0,
    peer_restarts: u64 = 0,
    peer_crashes: u64 = 0,
    pings_sent: u64 = 0,
    pongs_sent: u64 = 0,
    debug_dropped_tx: u64 = 0,
    debug_dropped_rx: u64 = 0,
};

const EVENT_QUEUE_CAP: usize = 8;

/// Deterministic test hooks (only active in `-Dtest_link=true` or host unit tests).
pub var debug_drop_next_tx_count: u32 = 0;
pub var debug_drop_next_rx_count: u32 = 0;

const LinkState = struct {
    initialized: bool = false,
    started: bool = false,
    cfg: Config = .{},
    my_mac: [6]u8 = @splat(0),
    my_boot_id: u32 = 0,
    my_node: u16 = NODE_ANY,

    peer_mac: [6]u8 = BROADCAST_MAC,
    peer_node: u16 = 0x0101,
    peer_version: u8 = 1,
    peer_flags: u8 = 0,
    peer_boot_id: u32 = 0,
    peer_boot_known: bool = false,
    peer_known: bool = false,
    hello_ok: bool = false,

    tx_seq: u1 = 0,
    last_rx_seq: ?u1 = null,
    ack_pending: ?u1 = null,
    ack_deadline_tick: u64 = 0,

    tx_awaiting_ack: bool = false,
    tx_kick_pending: bool = false,
    tx_buf: [MAX_MSG_LEN]u8 = @splat(0),
    tx_len: u16 = 0,
    tx_sends: u8 = 0,
    tx_retry_tick: u64 = 0,
    tx_result: ?SendError = null,

    hello_tick: u64 = 0,
    last_rx_tick: u64 = 0,
    ping_tick: u64 = 0,
    pings_sent: u8 = 0,

    event_ring: [EVENT_QUEUE_CAP]DataMsg = undefined,
    event_head: usize = 0,
    event_count: usize = 0,

    // Sticky control notifications (never dropped even when event_ring is full).
    pending_peer_restarted: ?NodeEvent = null,
    pending_peer_crashed: ?NodeEvent = null,
    pending_unreach: ?u16 = null,
    crash_epoch: u64 = 0,

    stats: Stats = .{},
};

var st: LinkState = .{};
var tx_mutex: dspchr.Semaphore = dspchr.Semaphore.init(1);
var tx_done_sem: dspchr.Semaphore = dspchr.Semaphore.init(0);
var event_sem: dspchr.Semaphore = dspchr.Semaphore.init(0);
var work_sem: dspchr.Semaphore = dspchr.Semaphore.init(0);
var work_pending: bool = false;

inline fn le16Read(bytes: []const u8) u16 {
    return @as(u16, bytes[0]) | (@as(u16, bytes[1]) << 8);
}

inline fn le32Read(bytes: []const u8) u32 {
    return @as(u32, bytes[0]) |
        (@as(u32, bytes[1]) << 8) |
        (@as(u32, bytes[2]) << 16) |
        (@as(u32, bytes[3]) << 24);
}

inline fn le16Write(bytes: []u8, val: u16) void {
    bytes[0] = @truncate(val);
    bytes[1] = @truncate(val >> 8);
}

inline fn le32Write(bytes: []u8, val: u32) void {
    bytes[0] = @truncate(val);
    bytes[1] = @truncate(val >> 8);
    bytes[2] = @truncate(val >> 16);
    bytes[3] = @truncate(val >> 24);
}

fn signalWork() void {
    if (!@atomicRmw(bool, &work_pending, .Xchg, true, .acq_rel)) {
        work_sem.signal();
    }
}

fn onLinkIrq() void {
    signalWork();
}

/// Encodes one `0x88B5` Ethernet frame into `out`, returning the slice to transmit
/// (minimum 60 bytes zero-padded).
pub fn encodeFrame(
    out: *[MAX_ETH_FRAME]u8,
    dst: [6]u8,
    src: [6]u8,
    frame_type: u8,
    seq: u8,
    payload: []const u8,
) []const u8 {
    std.debug.assert(payload.len <= MAX_MSG_LEN);

    const wire_len = @max(MIN_ETH_FRAME, FRAME_HDR_LEN + payload.len);
    @memset(out[0..wire_len], 0);

    @memcpy(out[0..6], &dst);
    @memcpy(out[6..12], &src);
    out[12] = @truncate(ETH_TDFS >> 8);
    out[13] = @truncate(ETH_TDFS & 0xFF);
    le16Write(out[14..16], @intCast(payload.len));
    out[16] = frame_type;
    out[17] = seq;
    if (payload.len > 0) {
        @memcpy(out[FRAME_HDR_LEN .. FRAME_HDR_LEN + payload.len], payload);
    }
    return out[0..wire_len];
}

pub const DecodedFrame = struct {
    src: [6]u8,
    frame_type: u8,
    seq: u8,
    payload: []const u8,
};

fn isLinkFrame(raw: []const u8) bool {
    return raw.len >= ETH_HDR_LEN and std.mem.readInt(u16, raw[12..14], .big) == ETH_TDFS;
}

/// Decodes and validates an incoming `0x88B5` Ethernet frame addressed to `my_mac`.
/// Ignores broadcasts and frames sent by `my_mac` (per `link-protocol.md` "Ethernet").
pub fn decodeFrame(raw: []const u8, my_mac: [6]u8) ?DecodedFrame {
    if (raw.len < FRAME_HDR_LEN or !isLinkFrame(raw)) return null;

    // Accept only unicast frames addressed directly to our MAC; ignore broadcasts
    // so another slave's broadcast HELLO cannot be mistaken for tdfsd.
    if (!std.mem.eql(u8, raw[0..6], &my_mac)) return null;
    if (std.mem.eql(u8, raw[6..12], &my_mac)) return null;

    const plen: usize = le16Read(raw[14..16]);
    if (plen > MAX_MSG_LEN or FRAME_HDR_LEN + plen > raw.len) return null;

    return .{
        .src = raw[6..12].*,
        .frame_type = raw[16],
        .seq = raw[17],
        .payload = raw[FRAME_HDR_LEN .. FRAME_HDR_LEN + plen],
    };
}

fn pushDataEventLocked(msg: DataMsg) bool {
    if (st.event_count >= EVENT_QUEUE_CAP) return false;

    const tail = (st.event_head + st.event_count) % EVENT_QUEUE_CAP;
    st.event_ring[tail] = msg;
    st.event_count += 1;
    event_sem.signal();
    return true;
}

fn recordPeerRestartedLocked(node: u16) void {
    st.crash_epoch += 1;
    const was_pending = (st.pending_peer_restarted != null);
    st.pending_peer_restarted = .{ .node = node, .epoch = st.crash_epoch };
    if (!was_pending) event_sem.signal();
}

fn recordPeerCrashedLocked(node: u16) void {
    st.crash_epoch += 1;
    const was_pending = (st.pending_peer_crashed != null);
    st.pending_peer_crashed = .{ .node = node, .epoch = st.crash_epoch };
    if (!was_pending) event_sem.signal();
}

fn recordUnreachLocked(node: u16) void {
    const was_pending = (st.pending_unreach != null);
    st.pending_unreach = node;
    if (!was_pending) event_sem.signal();
}

fn hasPendingEventLocked() bool {
    return st.pending_peer_restarted != null or
        st.pending_peer_crashed != null or
        st.pending_unreach != null or
        st.event_count > 0;
}

fn popEventLocked() Event {
    if (st.pending_peer_restarted) |node| {
        st.pending_peer_restarted = null;
        return .{ .peer_restarted = node };
    }
    if (st.pending_peer_crashed) |node| {
        st.pending_peer_crashed = null;
        return .{ .peer_crashed = node };
    }
    if (st.pending_unreach) |node| {
        st.pending_unreach = null;
        return .{ .unreach = node };
    }
    std.debug.assert(st.event_count > 0);
    const msg = st.event_ring[st.event_head];
    st.event_head = (st.event_head + 1) % EVENT_QUEUE_CAP;
    st.event_count -= 1;
    return .{ .data = msg };
}

fn sendRawFrame(dst: [6]u8, frame_type: u8, seq: u8, payload: []const u8) bool {
    if (enable_debug_hooks and frame_type == FT_DATA) {
        const drop = @atomicLoad(u32, &debug_drop_next_tx_count, .monotonic);
        if (drop > 0) {
            @atomicStore(u32, &debug_drop_next_tx_count, drop - 1, .monotonic);
            st.stats.debug_dropped_tx += 1;
            return true;
        }
    }

    var buf: [MAX_ETH_FRAME]u8 = undefined;
    const wire = encodeFrame(&buf, dst, st.my_mac, frame_type, seq, payload);
    if (!hal.linkSend(wire)) return false;
    st.stats.tx_frames += 1;
    return true;
}

fn sendHello(seq: u8) void {
    // A USB adapter can come after the start, or another one in its place.
    if (!st.hello_ok) st.my_mac = hal.linkMac();
    var payload: [8]u8 = undefined;
    payload[0] = LK_VERSION;
    payload[1] = if (st.cfg.par_node == NODE_ANY) HF_ASSIGN else 0;
    le16Write(payload[2..4], st.cfg.par_node);
    le32Write(payload[4..8], st.my_boot_id);
    const dst = if (st.peer_known) st.peer_mac else BROADCAST_MAC;
    _ = sendRawFrame(dst, FT_HELLO, seq, &payload);
}

fn sendPlainAck(seq: u1) void {
    if (!st.peer_known) return;
    _ = sendRawFrame(st.peer_mac, FT_ACK, seq, &.{});
    st.ack_pending = null;
}

fn transmitData(now: u64) void {
    var seq: u8 = @as(u8, st.tx_seq);
    if (st.ack_pending) |ack_seq| {
        if (st.peer_version >= 2) {
            seq |= SEQ_PIGGY | (if (ack_seq == 1) SEQ_PIGGY_SEQ else 0);
            st.ack_pending = null;
            st.stats.piggy_acks_sent += 1;
        }
    }
    _ = sendRawFrame(st.peer_mac, FT_DATA, seq, st.tx_buf[0..st.tx_len]);
    if (st.tx_sends == 0) {
        st.stats.tx_data += 1;
    } else {
        st.stats.tx_retries += 1;
    }
    st.tx_sends +%= 1;
    st.tx_retry_tick = now + RETRY_TICKS;
}

fn finishTxLocked(err: ?SendError) void {
    st.tx_awaiting_ack = false;
    st.tx_kick_pending = false;
    st.tx_result = err;
    tx_done_sem.signal();
}

fn handleAck(seq_byte: u8) void {
    const ack_seq: u1 = @truncate(seq_byte & SEQ_BIT);
    if (st.tx_awaiting_ack and ack_seq == st.tx_seq) {
        st.tx_seq ^= 1;
        finishTxLocked(null);
    }
}

fn handleHello(src_mac: [6]u8, seq: u8, payload: []const u8, now: u64) void {
    if (payload.len < 8) {
        st.stats.bad_frames += 1;
        return;
    }
    // Ignore broadcasts from non-peer stations once paired.
    if (st.peer_known and !std.mem.eql(u8, &src_mac, &st.peer_mac)) {
        return;
    }

    const peer_ver = payload[0];
    const peer_flags = payload[1];
    const peer_node = le16Read(payload[2..4]);
    const peer_boot = le32Read(payload[4..8]);
    const assigned_opt: ?u16 = if (payload.len >= 10) le16Read(payload[8..10]) else null;

    const was_up = st.hello_ok;
    const restarted = st.peer_boot_known and peer_boot != st.peer_boot_id;

    if (restarted) {
        st.stats.peer_restarts += 1;
        st.tx_seq = 0;
        st.last_rx_seq = null;
        st.ack_pending = null;
        st.hello_ok = false;
        if (st.tx_awaiting_ack) {
            finishTxLocked(error.PeerRestarted);
        }
        recordPeerRestartedLocked(peer_node);
    }

    st.peer_known = true;
    st.peer_mac = src_mac;
    st.peer_boot_known = true;
    st.peer_boot_id = peer_boot;
    st.peer_node = peer_node;
    st.peer_version = peer_ver;
    st.peer_flags = peer_flags;

    const wants_assign = (st.cfg.par_node == NODE_ANY);
    if (assigned_opt) |assigned| {
        if (assigned != 0) {
            st.my_node = assigned;
            st.hello_ok = true;
        } else if (!wants_assign) {
            st.my_node = st.cfg.par_node;
            st.hello_ok = true;
        } else {
            st.my_node = NODE_ANY;
            st.hello_ok = false;
        }
    } else {
        st.my_node = st.cfg.par_node;
        st.hello_ok = true;
    }

    if (seq == 0 or (!st.hello_ok and !was_up)) {
        sendHello(1);
        st.hello_tick = now + HELLO_TICKS;
    }
}

fn handleData(seq_byte: u8, payload: []const u8, now: u64) void {
    if (!st.hello_ok) return;

    if ((seq_byte & SEQ_PIGGY) != 0 and st.peer_version >= 2) {
        const piggy_seq: u1 = @truncate((seq_byte & SEQ_PIGGY_SEQ) >> 6);
        if (st.tx_awaiting_ack and piggy_seq == st.tx_seq) {
            st.stats.piggy_acks_recv += 1;
            handleAck(piggy_seq);
        }
    }

    if (payload.len < MIN_TURBODOS_HDR or payload[0] != payload.len) {
        st.stats.bad_frames += 1;
        return;
    }

    const rx_seq: u1 = @truncate(seq_byte & SEQ_BIT);
    if (st.last_rx_seq) |last_seq| {
        if (last_seq == rx_seq) {
            st.stats.rx_dups += 1;
            sendPlainAck(rx_seq);
            return;
        }
    }

    var msg: DataMsg = .{ .len = @intCast(payload.len) };
    @memcpy(msg.data[0..payload.len], payload);

    // Acknowledge only after storing in the event queue (backpressure via retry).
    if (!pushDataEventLocked(msg)) {
        return;
    }

    st.last_rx_seq = rx_seq;
    st.stats.rx_data += 1;

    if ((seq_byte & SEQ_ACKNOW) != 0 or st.peer_version < 2) {
        sendPlainAck(rx_seq);
    } else {
        st.ack_pending = rx_seq;
        st.ack_deadline_tick = now + ACK_HOLD_TICKS;
    }
}

fn handleUnreach(payload: []const u8) void {
    if (!st.hello_ok or payload.len < 2) {
        st.stats.bad_frames += 1;
        return;
    }
    const lost_node = le16Read(payload[0..2]);
    recordUnreachLocked(lost_node);
}

fn processRxFrame(raw: []const u8, now: u64) void {
    const f = decodeFrame(raw, st.my_mac) orelse return;

    if (enable_debug_hooks and (f.frame_type == FT_DATA or f.frame_type == FT_ACK)) {
        const drop = @atomicLoad(u32, &debug_drop_next_rx_count, .monotonic);
        if (drop > 0) {
            @atomicStore(u32, &debug_drop_next_rx_count, drop - 1, .monotonic);
            st.stats.debug_dropped_rx += 1;
            return;
        }
    }

    // Ignore non-HELLO frames from non-peer stations once paired, or before pairing.
    if (f.frame_type != FT_HELLO) {
        if (!st.peer_known or !std.mem.eql(u8, &f.src, &st.peer_mac)) {
            return;
        }
    }

    st.stats.rx_frames += 1;
    st.last_rx_tick = now;
    st.pings_sent = 0;
    st.ping_tick = now + PING_IDLE_TICKS;

    switch (f.frame_type) {
        FT_DATA => handleData(f.seq, f.payload, now),
        FT_ACK => handleAck(f.seq),
        FT_HELLO => handleHello(f.src, f.seq, f.payload, now),
        FT_PING => {
            if (st.peer_known) {
                _ = sendRawFrame(st.peer_mac, FT_PONG, 0, &.{});
                st.stats.pongs_sent += 1;
            }
        },
        FT_PONG => {},
        FT_UNREACH => handleUnreach(f.payload),
        else => {},
    }
}

/// Gets the frames that are not for the link (`netfrm`).
pub var other_frame_hook: ?*const fn (frame: []const u8) void = null;

/// Used only by the worker process. Long enough for any frame.
var rx_buf: [1514]u8 = undefined;
/// After this many frames the link's own work comes first again.
const RX_BURST: usize = 32;

fn processStep(now: u64) void {
    for (0..RX_BURST) |_| {
        const frame = rx_buf[0 .. hal.linkTryReceive(&rx_buf) orelse break];
        if (isLinkFrame(frame)) processRxFrame(frame, now) else if (other_frame_hook) |f| f(frame);
    } else signalWork();

    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    // 1. Kick pending new DATA transmission if queued by sendData().
    if (st.tx_awaiting_ack and st.tx_kick_pending) {
        st.tx_kick_pending = false;
        if (st.hello_ok) {
            transmitData(now);
        } else {
            finishTxLocked(error.LinkDown);
        }
    }

    // 2. Check DATA retransmission / 6-send crash timeout.
    if (st.tx_awaiting_ack and now >= st.tx_retry_tick) {
        if (st.tx_sends >= MAX_TX_SENDS) {
            const crashed_node = st.peer_node;
            st.stats.peer_crashes += 1;
            st.ack_pending = null;
            finishTxLocked(error.PeerCrashed);
            recordPeerCrashedLocked(crashed_node);
        } else if (st.hello_ok) {
            transmitData(now);
        }
    }

    // 3. Flush held plain ACK after 2 ticks (40 ms).
    if (st.ack_pending) |ack_seq| {
        if (now >= st.ack_deadline_tick) {
            sendPlainAck(ack_seq);
        }
    }

    // 4. Periodic HELLO broadcast/query every 1 s until paired & assigned.
    if (!st.hello_ok and now >= st.hello_tick) {
        sendHello(0);
        st.hello_tick = now + HELLO_TICKS;
    }

    // 5. Idle PING keepalive (every 2 s) and silence timeout (~8 s).
    if (st.peer_known and st.hello_ok and now >= st.ping_tick) {
        if (st.pings_sent >= MAX_SILENCE_PINGS) {
            const crashed_node = st.peer_node;
            st.stats.peer_crashes += 1;
            st.ack_pending = null;
            if (st.tx_awaiting_ack) {
                finishTxLocked(error.PeerCrashed);
            }
            recordPeerCrashedLocked(crashed_node);
            st.peer_known = false;
            st.hello_ok = false;
            st.peer_mac = BROADCAST_MAC;
            st.my_node = st.cfg.par_node;
            st.pings_sent = 0;
            sendHello(0);
            st.hello_tick = now + HELLO_TICKS;
        } else {
            _ = sendRawFrame(st.peer_mac, FT_PING, 0, &.{});
            st.stats.pings_sent += 1;
            st.pings_sent += 1;
            st.ping_tick = now + PING_IDLE_TICKS;
        }
    }
}

fn hasExpiredDeadline(now: u64) bool {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    if (st.tx_awaiting_ack and (st.tx_kick_pending or now >= st.tx_retry_tick)) return true;
    if (st.ack_pending != null and now >= st.ack_deadline_tick) return true;
    if (!st.hello_ok and now >= st.hello_tick) return true;
    if (st.peer_known and st.hello_ok and now >= st.ping_tick) return true;
    return false;
}

fn linkWorkerProc(_: usize) callconv(.c) void {
    {
        const irq = hal.disableInterrupts();
        const now = hal.ticks50Hz();
        sendHello(0);
        st.hello_tick = now + HELLO_TICKS;
        st.last_rx_tick = now;
        st.ping_tick = now + PING_IDLE_TICKS;
        hal.restoreInterrupts(irq);
    }

    while (true) {
        work_sem.wait();
        @atomicStore(bool, &work_pending, false, .release);
        processStep(hal.ticks50Hz());
    }
}

fn linkTimerProc(_: usize) callconv(.c) void {
    while (true) {
        dspchr.delay(1);
        if (hasExpiredDeadline(hal.ticks50Hz())) {
            signalWork();
        }
    }
}

pub fn init(cfg: Config) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    st = .{
        .initialized = true,
        .cfg = cfg,
        .my_mac = hal.linkMac(),
        .my_boot_id = hal.bootEntropy(),
        .my_node = cfg.par_node,
        .peer_node = cfg.default_peer_node,
    };
    tx_mutex = dspchr.Semaphore.init(1);
    tx_done_sem = dspchr.Semaphore.init(0);
    event_sem = dspchr.Semaphore.init(0);
    work_sem = dspchr.Semaphore.init(0);
    work_pending = false;
    debug_drop_next_tx_count = 0;
    debug_drop_next_rx_count = 0;
}

pub fn start() void {
    if (!st.initialized or st.started) return;
    if (!hal.linkAvailable()) return;

    st.started = true;
    hal.setInterruptHandler(.link, onLinkIrq);
    _ = dspchr.createProcess("link_rx", linkWorkerProc, 0) catch
        @panic("link_v3: failed to create link_rx process");
    _ = dspchr.createProcess("link_tmr", linkTimerProc, 0) catch
        @panic("link_v3: failed to create link_tmr process");
}

pub fn isUp() bool {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return st.started and st.hello_ok;
}

pub fn myNode() u16 {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return st.my_node;
}

pub fn peerNode() u16 {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return st.peer_node;
}

pub fn peerMac() [6]u8 {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return st.peer_mac;
}

pub fn crashEpoch() u64 {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return st.crash_epoch;
}

pub fn sendData(payload: []const u8) SendError!void {
    return sendDataIn(payload, null);
}

/// Sends only while `crashEpoch()` is still `epoch`. The server forgets a process with
/// the link, and a request that waited for its turn meanwhile may not be for it any more.
pub fn sendDataIn(payload: []const u8, epoch: ?u64) SendError!void {
    if (!st.initialized or !st.started) return error.NotInitialized;
    if (payload.len < MIN_TURBODOS_HDR or payload.len > MAX_MSG_LEN) return error.InvalidLength;

    tx_mutex.wait();
    defer tx_mutex.signal();

    {
        const irq = hal.disableInterrupts();
        defer hal.restoreInterrupts(irq);

        if (!st.hello_ok) return error.LinkDown;
        if (epoch) |e| if (e != st.crash_epoch) return error.EpochOver;

        @memcpy(st.tx_buf[0..payload.len], payload);
        st.tx_len = @intCast(payload.len);
        st.tx_sends = 0;
        st.tx_awaiting_ack = true;
        st.tx_kick_pending = true;
        st.tx_result = null;
    }

    signalWork();
    tx_done_sem.wait();

    const irq = hal.disableInterrupts();
    const res = st.tx_result;
    hal.restoreInterrupts(irq);
    if (res) |err| return err;
}

pub fn nextEvent() Event {
    event_sem.wait();
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    return popEventLocked();
}

pub fn tryNextEvent() ?Event {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    if (!hasPendingEventLocked()) return null;
    // Drain one count from event_sem without blocking.
    event_sem.wait();
    return popEventLocked();
}

pub fn stats() Stats {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return st.stats;
}

// --- Host unit tests ---

const TestHal = struct {
    var available: bool = true;
    var mac: [6]u8 = .{ 0x52, 0x54, 0x00, 0x00, 0x04, 0x01 };
    var ticks: u64 = 0;
    var entropy: u32 = 0xCAFE_BABE;

    var tx_frames: [16][MAX_ETH_FRAME]u8 = undefined;
    var tx_lens: [16]usize = @splat(0);
    var tx_count: usize = 0;

    var rx_frames: [16][MAX_ETH_FRAME]u8 = undefined;
    var rx_lens: [16]usize = @splat(0);
    var rx_head: usize = 0;
    var rx_count: usize = 0;

    fn reset() void {
        available = true;
        mac = .{ 0x52, 0x54, 0x00, 0x00, 0x04, 0x01 };
        ticks = 0;
        entropy = 0xCAFE_BABE;
        tx_count = 0;
        rx_head = 0;
        rx_count = 0;
    }

    fn pushRx(frame: []const u8) void {
        std.debug.assert(rx_count < rx_frames.len);
        const idx = (rx_head + rx_count) % rx_frames.len;
        @memcpy(rx_frames[idx][0..frame.len], frame);
        rx_lens[idx] = frame.len;
        rx_count += 1;
    }

    pub fn linkAvailable() bool {
        return available;
    }

    pub fn linkMac() [6]u8 {
        return mac;
    }

    pub fn linkSend(frame: []const u8) bool {
        if (tx_count >= tx_frames.len) return false;
        @memcpy(tx_frames[tx_count][0..frame.len], frame);
        tx_lens[tx_count] = frame.len;
        tx_count += 1;
        return true;
    }

    pub fn linkTryReceive(buf: []u8) ?usize {
        if (rx_count == 0) return null;
        const n = rx_lens[rx_head];
        @memcpy(buf[0..n], rx_frames[rx_head][0..n]);
        rx_head = (rx_head + 1) % rx_frames.len;
        rx_count -= 1;
        return n;
    }

    pub fn bootEntropy() u32 {
        return entropy;
    }

    pub fn ticks50Hz() u64 {
        return ticks;
    }

    pub fn disableInterrupts() usize {
        return 1;
    }

    pub fn restoreInterrupts(_: usize) void {}

    pub fn setInterruptHandler(_: anytype, _: ?*const fn () void) void {}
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

    pub fn delay(_: u64) void {}
    pub fn createProcess(_: []const u8, _: anytype, _: usize) !*u8 {
        unreachable;
    }
};

test "link_v3 Ethernet 0x88B5 framing matches tdfsd bit-for-bit" {
    const my_mac = [6]u8{ 0x52, 0x54, 0x00, 0x00, 0x04, 0x01 };
    const peer_mac = [6]u8{ 0x02, 0x00, 0x54, 0x44, 0x46, 0x53 };

    var buf: [MAX_ETH_FRAME]u8 = undefined;
    const hello_pl = [_]u8{ 3, HF_ASSIGN, 0x00, 0x01, 0x78, 0x56, 0x34, 0x12 };
    const wire = encodeFrame(&buf, BROADCAST_MAC, my_mac, FT_HELLO, 0, &hello_pl);

    try std.testing.expectEqual(@as(usize, 60), wire.len);
    try std.testing.expectEqualSlices(u8, &BROADCAST_MAC, wire[0..6]);
    try std.testing.expectEqualSlices(u8, &my_mac, wire[6..12]);
    try std.testing.expectEqual(@as(u8, 0x88), wire[12]);
    try std.testing.expectEqual(@as(u8, 0xB5), wire[13]);
    // len_le16 MUST be payload length only (8), NOT 10.
    try std.testing.expectEqual(@as(u8, 8), wire[14]);
    try std.testing.expectEqual(@as(u8, 0), wire[15]);
    try std.testing.expectEqual(FT_HELLO, wire[16]);
    try std.testing.expectEqual(@as(u8, 0), wire[17]);
    try std.testing.expectEqualSlices(u8, &hello_pl, wire[18..26]);

    // Broadcast frame must be rejected by decodeFrame.
    try std.testing.expect(decodeFrame(wire, my_mac) == null);

    // Unicast frame from peer to my_mac must decode cleanly.
    const reply = encodeFrame(&buf, my_mac, peer_mac, FT_HELLO, 1, &hello_pl);
    const dec = decodeFrame(reply, my_mac).?;
    try std.testing.expectEqualSlices(u8, &peer_mac, &dec.src);
    try std.testing.expectEqual(FT_HELLO, dec.frame_type);
    try std.testing.expectEqual(@as(u8, 1), dec.seq);
    try std.testing.expectEqualSlices(u8, &hello_pl, dec.payload);
}

test "link_v3 HELLO v3 dynamic node assignment, piggyback ACK, retries, and restart" {
    TestHal.reset();
    init(.{ .par_node = NODE_ANY, .default_peer_node = 0x0101 });
    st.started = true;

    const peer_mac = [6]u8{ 0x02, 0x00, 0x54, 0x44, 0x46, 0x53 };
    var rx_wire: [MAX_ETH_FRAME]u8 = undefined;

    // 1. Initial HELLO broadcast sent at t=0.
    processStep(0);
    try std.testing.expectEqual(@as(usize, 1), TestHal.tx_count);
    try std.testing.expect(!isUp());

    // 2. Peer replies with HELLO v3 assigning node 0x0120 and boot_id 0x11223344.
    const srv_hello = [_]u8{ 3, HF_SERVER | HF_CTRL, 0x01, 0x01, 0x44, 0x33, 0x22, 0x11, 0x20, 0x01 };
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_HELLO, 1, &srv_hello));
    processStep(1);
    try std.testing.expect(isUp());
    try std.testing.expectEqual(@as(u16, 0x0120), myNode());
    try std.testing.expectEqual(@as(u16, 0x0101), peerNode());

    // 3. Receive DATA seq=0 without bit 5 -> ACK held for 2 ticks, then piggybacked on TX DATA.
    var msg_in: [19]u8 = @splat(0);
    msg_in[0] = 19;
    msg_in[10] = 0x80;
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_DATA, 0, &msg_in));
    processStep(2);
    const ev = tryNextEvent().?;
    try std.testing.expectEqual(@as(u16, 19), ev.data.len);
    try std.testing.expectEqual(@as(?u1, 0), st.ack_pending);

    // Queue a TX DATA before 2 ticks elapse -> must carry piggybacked ACK (bits 7=1, 6=0).
    @memcpy(st.tx_buf[0..19], &msg_in);
    st.tx_len = 19;
    st.tx_sends = 0;
    st.tx_awaiting_ack = true;
    st.tx_kick_pending = true;
    processStep(3);
    try std.testing.expectEqual(@as(usize, 2), TestHal.tx_count);
    try std.testing.expectEqual(FT_DATA, TestHal.tx_frames[1][16]);
    try std.testing.expectEqual(@as(u8, SEQ_PIGGY | 0), TestHal.tx_frames[1][17]);
    try std.testing.expect(st.ack_pending == null);

    // 4. Advance 500 ms (25 ticks) x 5 retries -> 6 total sends -> PeerCrashed at +150 ticks.
    var tick: u64 = 3;
    for (0..5) |_| {
        tick += RETRY_TICKS;
        processStep(tick);
        try std.testing.expect(st.tx_awaiting_ack);
    }
    try std.testing.expectEqual(@as(u8, 6), st.tx_sends);
    tick += RETRY_TICKS;
    processStep(tick);
    try std.testing.expect(!st.tx_awaiting_ack);
    try std.testing.expectEqual(error.PeerCrashed, st.tx_result.?);
    const crash_ev = tryNextEvent().?;
    try std.testing.expectEqual(@as(u16, 0x0101), crash_ev.peer_crashed.node);
    try std.testing.expectEqual(@as(u64, 1), crash_ev.peer_crashed.epoch);
    try std.testing.expectEqual(@as(u64, 1), crashEpoch());

    // 5. Peer restarts with new boot_id 0x55667788 -> emits peer_restarted and re-handshakes.
    const srv_hello2 = [_]u8{ 3, HF_SERVER | HF_CTRL, 0x01, 0x01, 0x88, 0x77, 0x66, 0x55, 0x00, 0x00 };
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_HELLO, 0, &srv_hello2));
    processStep(tick + 1);
    const rst_ev = tryNextEvent().?;
    try std.testing.expectEqual(@as(u16, 0x0101), rst_ev.peer_restarted.node);
    try std.testing.expectEqual(@as(u64, 2), rst_ev.peer_restarted.epoch);
    try std.testing.expectEqual(@as(u64, 2), crashEpoch());
    try std.testing.expect(!isUp()); // waiting for assigned node

    const srv_hello2_assign = [_]u8{ 3, HF_SERVER | HF_CTRL, 0x01, 0x01, 0x88, 0x77, 0x66, 0x55, 0x21, 0x01 };
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_HELLO, 1, &srv_hello2_assign));
    processStep(tick + 2);
    try std.testing.expect(isUp());
    try std.testing.expectEqual(@as(u16, 0x0121), myNode());

    // 6. UNREACH frame emits .unreach event.
    const unreach_pl = [_]u8{ 0x22, 0x01 };
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_UNREACH, 0, &unreach_pl));
    processStep(tick + 3);
    const unreach_ev = tryNextEvent().?;
    try std.testing.expectEqual(@as(u16, 0x0122), unreach_ev.unreach);
}

test "link_v3 6-send TX timeout and silence timeout preserve sequence state" {
    TestHal.reset();
    init(.{ .par_node = NODE_ANY, .default_peer_node = 0x0101 });
    st.started = true;

    const peer_mac = [6]u8{ 0x02, 0x00, 0x54, 0x44, 0x46, 0x53 };
    var rx_wire: [MAX_ETH_FRAME]u8 = undefined;

    const srv_hello = [_]u8{ 3, HF_SERVER | HF_CTRL, 0x01, 0x01, 0x44, 0x33, 0x22, 0x11, 0x20, 0x01 };
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_HELLO, 1, &srv_hello));
    processStep(1);
    try std.testing.expect(isUp());

    // Complete one TX DATA and one RX DATA so tx_seq == 1 and last_rx_seq == 1.
    var msg: [19]u8 = @splat(0);
    msg[0] = 19;
    msg[10] = 0x01;
    @memcpy(st.tx_buf[0..19], &msg);
    st.tx_len = 19;
    st.tx_sends = 0;
    st.tx_awaiting_ack = true;
    st.tx_kick_pending = true;
    processStep(2);
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_ACK, 0, &.{}));
    processStep(3);
    try std.testing.expectEqual(@as(u1, 1), st.tx_seq);

    msg[10] = 0x80;
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_DATA, 0 | SEQ_ACKNOW, &msg));
    processStep(4);
    _ = tryNextEvent().?;
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_DATA, 1, &msg));
    processStep(5);
    _ = tryNextEvent().?;
    try std.testing.expectEqual(@as(?u1, 1), st.last_rx_seq);
    try std.testing.expectEqual(@as(?u1, 1), st.ack_pending);

    // 1. 6-send TX timeout preserves tx_seq == 1 and last_rx_seq == 1, clears ack_pending.
    st.tx_len = 19;
    st.tx_sends = 0;
    st.tx_awaiting_ack = true;
    st.tx_kick_pending = true;
    processStep(6);
    var tick: u64 = 6;
    for (0..6) |_| {
        tick += RETRY_TICKS;
        processStep(tick);
    }
    try std.testing.expectEqual(error.PeerCrashed, st.tx_result.?);
    try std.testing.expectEqual(@as(u1, 1), st.tx_seq);
    try std.testing.expectEqual(@as(?u1, 1), st.last_rx_seq);
    try std.testing.expect(st.ack_pending == null);
    try std.testing.expectEqual(@as(u16, 0x0101), tryNextEvent().?.peer_crashed.node);

    // 2. Silence timeout preserves tx_seq, last_rx_seq, peer_boot_known, peer_boot_id.
    tick += PING_IDLE_TICKS;
    for (0..MAX_SILENCE_PINGS) |_| {
        processStep(tick);
        tick += PING_IDLE_TICKS;
    }
    processStep(tick); // 4th ping_tick triggers silence timeout
    try std.testing.expect(!isUp());
    try std.testing.expectEqual(@as(u1, 1), st.tx_seq);
    try std.testing.expectEqual(@as(?u1, 1), st.last_rx_seq);
    try std.testing.expect(st.peer_boot_known);
    try std.testing.expectEqual(@as(u32, 0x11223344), st.peer_boot_id);
    try std.testing.expectEqual(@as(u16, 0x0101), tryNextEvent().?.peer_crashed.node);

    // 3. Resuming peer with same boot_id keeps tx_seq == 1 and last_rx_seq == 1.
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_HELLO, 1, &srv_hello));
    processStep(tick + 1);
    try std.testing.expect(isUp());
    try std.testing.expectEqual(@as(u1, 1), st.tx_seq);
    try std.testing.expectEqual(@as(?u1, 1), st.last_rx_seq);
    try std.testing.expect(tryNextEvent() == null);
}

test "link_v3 full event_ring never drops peer_crashed, peer_restarted, or unreach" {
    TestHal.reset();
    init(.{ .par_node = NODE_ANY, .default_peer_node = 0x0101 });
    st.started = true;

    const peer_mac = [6]u8{ 0x02, 0x00, 0x54, 0x44, 0x46, 0x53 };
    var rx_wire: [MAX_ETH_FRAME]u8 = undefined;

    const srv_hello = [_]u8{ 3, HF_SERVER | HF_CTRL, 0x01, 0x01, 0x44, 0x33, 0x22, 0x11, 0x20, 0x01 };
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_HELLO, 1, &srv_hello));
    processStep(1);
    try std.testing.expect(isUp());

    // Fill event_ring 100% (EVENT_QUEUE_CAP = 8) with DATA messages.
    var msg: [19]u8 = @splat(0);
    msg[0] = 19;
    msg[10] = 0x80;
    for (0..EVENT_QUEUE_CAP) |i| {
        msg[11] = @intCast(i);
        const seq_bit: u8 = @intCast(i & 1);
        TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_DATA, seq_bit | SEQ_ACKNOW, &msg));
        processStep(2 + i);
    }
    try std.testing.expectEqual(EVENT_QUEUE_CAP, st.event_count);
    try std.testing.expectEqual(@as(isize, EVENT_QUEUE_CAP), event_sem.count);

    // A 9th DATA frame must be backpressured without losing anything.
    msg[11] = 99;
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_DATA, 0 | SEQ_ACKNOW, &msg));
    processStep(20);
    try std.testing.expectEqual(EVENT_QUEUE_CAP, st.event_count);

    // While event_ring is 100% full, trigger peer_crashed, unreach, and peer_restarted.
    @memcpy(st.tx_buf[0..19], &msg);
    st.tx_len = 19;
    st.tx_sends = 0;
    st.tx_awaiting_ack = true;
    st.tx_kick_pending = true;
    processStep(21);
    var tick: u64 = 21;
    for (0..6) |_| {
        tick += RETRY_TICKS;
        processStep(tick);
    }

    const unreach_pl = [_]u8{ 0x22, 0x01 };
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_UNREACH, 0, &unreach_pl));
    processStep(tick + 1);

    const srv_hello2 = [_]u8{ 3, HF_SERVER | HF_CTRL, 0x01, 0x01, 0x88, 0x77, 0x66, 0x55, 0x21, 0x01 };
    TestHal.pushRx(encodeFrame(&rx_wire, TestHal.mac, peer_mac, FT_HELLO, 0, &srv_hello2));
    processStep(tick + 2);

    try std.testing.expectEqual(@as(isize, EVENT_QUEUE_CAP + 3), event_sem.count);

    var got_restarted = false;
    var got_crashed = false;
    var got_unreach = false;
    var got_data: usize = 0;

    while (tryNextEvent()) |ev| {
        switch (ev) {
            .peer_restarted => |ne| {
                try std.testing.expectEqual(@as(u16, 0x0101), ne.node);
                try std.testing.expect(ne.epoch > 0);
                got_restarted = true;
            },
            .peer_crashed => |ne| {
                try std.testing.expectEqual(@as(u16, 0x0101), ne.node);
                try std.testing.expect(ne.epoch > 0);
                got_crashed = true;
            },
            .unreach => |n| {
                try std.testing.expectEqual(@as(u16, 0x0122), n);
                got_unreach = true;
            },
            .data => |d| {
                try std.testing.expectEqual(@as(u8, @intCast(got_data)), d.data[11]);
                got_data += 1;
            },
        }
    }

    try std.testing.expect(got_restarted);
    try std.testing.expect(got_crashed);
    try std.testing.expect(got_unreach);
    try std.testing.expectEqual(EVENT_QUEUE_CAP, got_data);
    try std.testing.expectEqual(@as(isize, 0), event_sem.count);
}
