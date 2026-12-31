//! Connections for other programs: moves data between the sockets of zmoltcp and
//! those of the kernel (function 264, `src/kernel/socmgr.zig`).
//!
//! `sync` compares the kernel's table with our sockets each time, and does what is
//! missing. So no message can get lost between the two.

const std = @import("std");
const tdos = @import("libtdos");
const zmoltcp = @import("zmoltcp");

const sys = tdos.sys;
const Duration = zmoltcp.time.Duration;
pub const Tcp = zmoltcp.socket.tcp.Socket(zmoltcp.wire.ipv4, 8);

/// As in `src/kernel/socmgr.zig`.
const MAX_SOCKETS = 40;
const MAX_CONNECTIONS = 32;
/// Sockets that wait for a connection, for each listener.
const SPARE = 8;
const POOL = MAX_CONNECTIONS + SPARE * (MAX_SOCKETS - MAX_CONNECTIONS) + 16;
/// Frames that zmoltcp may take between two calls of `sync`.
pub const FRAMES = SPARE;

/// How long a connection may take to open, in ms.
const OPEN_TIME = 30_000;
/// The same for one that others are waiting for.
const SHORT_OPEN_TIME = 3_000;
/// How long the last data may take after a program has closed its socket.
const CLOSE_TIME = 60_000;
/// How long to try to tell the other side that it is over.
const ABORT_TIME = 2_000;
/// A silent machine is asked if it is still there.
const KEEP_ALIVE = 60;
const SILENCE = 180;

const RX_SIZE = 16 * 1024;
const TX_SIZE = 8 * 1024;

const Kind = enum(u8) { free = 0, listener = 1, connecting = 2, open = 3, _ };

const Entry = extern struct {
    kind: Kind,
    closing: bool,
    aborting: bool,
    released: bool,
    addr: [4]u8,
    port: u16,
    generation: u16,
    tx_count: u16,
    rx_room: u16,
};

const Request = extern struct {
    op: u16,
    slot: u16 = 0,
    len: u32 = 0,
    buf: usize = 0,
    addr: [4]u8 = @splat(0),
    port: u16 = 0,
    reserved: u16 = 0,
    reason: i32 = 0,
    seed: [2]u32 = @splat(0),
    reserved2: u32 = 0,
};

const RESET: i32 = -9;
const REFUSED: i32 = -10;
const TIMED_OUT: i32 = -11;

fn call(req: *Request) tdos.socket.Error!u31 {
    return tdos.socket.check(sys.ecall(264, @intFromPtr(req), 0, 0));
}

fn tell(req: Request) void {
    var r = req;
    _ = call(&r) catch {};
}

const Use = enum {
    free,
    /// Waits for a connection to listener `slot`, or opens one.
    listening,
    /// Belongs to the program's socket `slot`.
    bound,
    /// The program has closed it. It sends the rest.
    closing,
    /// It only tells the other side that it is over.
    aborting,
};

const Conn = struct {
    tcp: Tcp,
    use: Use,
    slot: u16,
    end_told: bool,
    /// The program has closed it, at `since`.
    close_seen: bool,
    /// When the present step began, in ms.
    since: i64,

    fn begin(self: *Conn, use: Use, now: i64) void {
        self.use = use;
        self.since = now;
    }

    fn abort(self: *Conn, now: i64) void {
        // A socket without a connection has nobody to tell.
        self.tcp.abort();
        self.begin(if (self.tcp.tuple == null) .free else .aborting, now);
    }
};

var conns: [POOL]Conn = undefined;
var tcp_pointers: [POOL]*Tcp = undefined;
var rx_storage: [POOL][RX_SIZE]u8 = undefined;
var tx_storage: [POOL][TX_SIZE]u8 = undefined;
var table: [MAX_SOCKETS]Entry = @splat(std.mem.zeroes(Entry));
var data: [4096]u8 = undefined;
var secret: u64 = 0;
var next_port: u16 = 0;
var local: [4]u8 = undefined;
var active = false;

pub const Sockets = struct { tcp4_sockets: []*Tcp };

pub fn sockets() Sockets {
    for (&conns, &tcp_pointers, 0..) |*c, *p, i| {
        renew(i);
        p.* = &c.tcp;
    }
    return .{ .tcp4_sockets = &tcp_pointers };
}

/// Tells the kernel that programs can use TCP/IP now. False on a system without
/// `SOCMGR`.
pub fn attach(address: [4]u8) bool {
    var req: Request = .{ .op = 0, .addr = address };
    _ = call(&req) catch return false;
    local = address;
    secret = @as(u64, req.seed[0]) << 32 | req.seed[1];
    next_port = @truncate(req.seed[0] ^ req.seed[1] >> 7);
    for (0..POOL) |i| renew(i);
    active = true;
    return true;
}

fn renew(i: usize) void {
    const c = &conns[i];
    c.* = .{
        .tcp = .initWithInitialSequenceSecret(&rx_storage[i], &tx_storage[i], secret +% @as(u64, i) *% 0x9E37_79B9_7F4A_7C15),
        .use = .free,
        .slot = 0,
        .end_told = false,
        .close_seen = false,
        .since = 0,
    };
    c.tcp.setTimeout(Duration.fromSecs(SILENCE));
    c.tcp.setKeepAlive(Duration.fromSecs(KEEP_ALIVE));
}

/// A socket for a new connection. If all are in use, it takes the oldest of those
/// that only wait for late packets of an old connection.
fn allocate(use: Use, slot: usize, now: i64) ?*Conn {
    var found: ?usize = null;
    for (&conns, 0..) |*c, i| {
        if (c.use == .free) {
            found = i;
            break;
        }
        if (c.use != .closing or c.tcp.state != .time_wait) continue;
        if (found == null or c.since < conns[found.?].since) found = i;
    }
    const i = found orelse return null;
    renew(i);
    conns[i].slot = @intCast(slot);
    conns[i].begin(use, now);
    return &conns[i];
}

fn ofSlot(slot: usize) ?*Conn {
    for (&conns) |*c| if (c.use == .bound and c.slot == slot) return c;
    return null;
}

/// Brings both sides up to date.
pub fn sync(now: i64) void {
    if (!active) return;
    var req: Request = .{ .op = 1, .buf = @intFromPtr(&table), .len = @sizeOf(@TypeOf(table)) };
    _ = call(&req) catch return;
    for (&conns) |*c| switch (c.use) {
        .free, .bound => {},
        .listening => syncListening(c, now),
        .closing => {
            discard(c);
            if (c.tcp.state == .closed) {
                c.abort(now);
            } else if (c.tcp.state != .time_wait and now - c.since > CLOSE_TIME) c.abort(now);
        },
        .aborting => if (c.tcp.tuple == null or now - c.since > ABORT_TIME) {
            renew((@intFromPtr(c) - @intFromPtr(&conns)) / @sizeOf(Conn));
        },
    };
    for (&table, 0..) |*e, slot| {
        if (e.released) continue;
        switch (e.kind) {
            .listener => syncListener(e, slot, now),
            .connecting, .open => syncConnection(e, slot, now),
            else => {},
        }
    }
}

fn isListener(slot: u16) bool {
    const e = &table[slot];
    return e.kind == .listener and !e.closing and !e.released;
}

fn syncListening(c: *Conn, now: i64) void {
    if (!isListener(c.slot)) return c.abort(now);
    switch (c.tcp.state) {
        .listen => c.since = now,
        .closed => c.abort(now),
        .syn_received => if (now - c.since > OPEN_TIME) c.abort(now),
        else => {
            const peer = c.tcp.remoteEndpoint() orelse return c.abort(now);
            var req: Request = .{ .op = 2, .slot = c.slot, .addr = peer.addr, .port = peer.port };
            const slot: u16 = @intCast(call(&req) catch return c.abort(now)); // its queue is full
            c.slot = slot;
            c.begin(.bound, now);
            table[slot] = .{
                .kind = .open,
                .closing = false,
                .aborting = false,
                .released = false,
                .addr = peer.addr,
                .port = peer.port,
                .generation = 0,
                .tx_count = 0,
                .rx_room = data.len,
            };
        },
    }
}

fn syncListener(e: *const Entry, slot: usize, now: i64) void {
    if (e.closing) return tell(.{ .op = 8, .slot = @intCast(slot) });
    var spare: usize = 0;
    var used: usize = 0;
    for (&conns) |*c| if (c.use == .listening and c.slot == slot) {
        used += 1;
        if (c.tcp.state == .listen) spare += 1;
    };
    // Someone may send requests and never answer: keep places for the others.
    if (spare < SPARE / 2) for (&conns) |*c| {
        if (c.use != .listening or c.slot != slot or c.tcp.state == .listen) continue;
        if (now - c.since <= SHORT_OPEN_TIME) continue;
        c.abort(now);
        used -= 1;
    };
    while (spare < SPARE and used < 2 * SPARE) : (spare += 1) {
        const c = allocate(.listening, slot, now) orelse return;
        c.tcp.listen(.{ .port = e.port }) catch return c.abort(now);
        used += 1;
    }
}

/// The port that a frame asks for a connection to, if it does.
fn requestedPort(frame: []const u8) ?u16 {
    if (!active or frame.len < 14 + 20 or frame[12] != 0x08 or frame[13] != 0x00 or frame[23] != 6) return null;
    const segment = frame[@min(frame.len, 14 + @as(usize, frame[14] & 15) * 4)..];
    if (segment.len < 20 or segment[13] & 0x17 != 0x02) return null; // SYN, but not ACK, RST or FIN
    return std.mem.readInt(u16, segment[2..4], .big);
}

/// True for a request to a port without a listener. A program can have begun to
/// listen there since the last `sync`.
pub fn mayBeForNewListener(frame: []const u8) bool {
    const port = requestedPort(frame) orelse return false;
    for (&table, 0..) |*e, slot| if (e.port == port and isListener(@intCast(slot))) return false;
    return true;
}

/// A request can come from the same port as a connection that is over and only waits
/// for late packets. If its sequence number is higher it is a new one (RFC 9293, 3.6.1),
/// and the old one gives way. zmoltcp would let the other side wait for 10 seconds.
fn forgetOld(frame: []const u8, port: u16) void {
    const segment = frame[14 + @as(usize, frame[14] & 15) * 4 ..];
    const from = std.mem.readInt(u16, segment[0..2], .big);
    const seq: zmoltcp.wire.tcp.SeqNumber = .fromU32(std.mem.readInt(u32, segment[4..8], .big));
    for (&conns, 0..) |*c, i| {
        const t = c.tcp.tuple orelse continue;
        if (c.use != .closing or c.tcp.state != .time_wait or t.local.port != port or t.remote.port != from) continue;
        if (!std.mem.eql(u8, &t.remote.addr, frame[26..30])) continue;
        if (seq.greaterThan(c.tcp.remote_seq_no)) renew(i);
    }
}

/// False for a request to a listener that has no socket for it now. It must not
/// reach zmoltcp, which would refuse it. The other side asks again after a second.
pub fn admits(frame: []const u8) bool {
    const port = requestedPort(frame) orelse return true;
    forgetOld(frame, port);
    var listens = false;
    for (&table, 0..) |*e, slot| {
        if (e.kind != .listener or e.port != port or !isListener(@intCast(slot))) continue;
        listens = true;
        for (&conns) |*c| if (c.use == .listening and c.slot == slot and c.tcp.state == .listen) return true;
    }
    return !listens;
}

/// A local port that no other connection to the same place uses.
fn freePort(addr: [4]u8, port: u16) u16 {
    while (true) {
        next_port +%= 1;
        const p = next_port | 0xC000;
        const taken = for (&conns) |*c| {
            const t = c.tcp.tuple orelse continue;
            if (t.local.port == p and t.remote.port == port and std.mem.eql(u8, &t.remote.addr, &addr)) break true;
        } else false;
        if (!taken) return p;
    }
}

fn syncConnection(e: *Entry, slot: usize, now: i64) void {
    const s: u16 = @intCast(slot);
    const c = ofSlot(slot) orelse {
        if (e.kind != .connecting or e.closing) return tell(.{ .op = 8, .slot = s });
        const new = allocate(.bound, slot, now) orelse return; // later
        const port = freePort(e.addr, e.port);
        new.tcp.connect(e.addr, e.port, local, port) catch return finish(new, s, REFUSED, now);
        return;
    };
    if (e.aborting) return finish(c, s, RESET, now);
    if (e.closing and !c.close_seen) {
        c.close_seen = true;
        c.since = now;
    }

    if (e.kind == .connecting) {
        switch (c.tcp.state) {
            .closed => return finish(c, s, REFUSED, now),
            .syn_sent, .syn_received => {
                if (e.closing) return finish(c, s, RESET, now);
                if (now - c.since > OPEN_TIME) finish(c, s, TIMED_OUT, now);
                return;
            },
            else => {
                tell(.{ .op = 3, .slot = s });
                e.kind = .open;
            },
        }
    }

    if (e.closing) {
        discard(c);
    } else while (e.rx_room > 0) {
        const n = c.tcp.recvSlice(data[0..e.rx_room]) catch |err| {
            if (err == error.Finished and !c.end_told) {
                c.end_told = true;
                tell(.{ .op = 6, .slot = s });
            }
            break;
        };
        if (n == 0) break;
        tell(.{ .op = 4, .slot = s, .buf = @intFromPtr(&data), .len = @intCast(n) });
        e.rx_room -= @intCast(n);
    }
    if (c.tcp.maySend()) while (e.tx_count > 0) {
        const n = @min(e.tx_count, c.tcp.sendCapacity() - c.tcp.sendQueue());
        if (n == 0) break;
        tell(.{ .op = 5, .slot = s, .buf = @intFromPtr(&data), .len = @intCast(n) });
        _ = c.tcp.sendSlice(data[0..n]) catch break;
        e.tx_count -= @intCast(n);
    };
    if (c.tcp.state == .closed) {
        // Its last data first. The program may take its time to read it.
        if (!c.tcp.canRecv()) finish(c, s, RESET, now);
    } else if (e.closing and e.tx_count == 0) {
        c.tcp.close();
        c.begin(.closing, now);
        tell(.{ .op = 8, .slot = s });
    } else if (e.closing and now - c.since > CLOSE_TIME) finish(c, s, RESET, now);
}

/// The program has closed it: nobody wants the data any more.
fn discard(c: *Conn) void {
    while ((c.tcp.recvSlice(&data) catch 0) > 0) {}
}

/// The connection is over: tells both sides.
fn finish(c: *Conn, slot: u16, reason: i32, now: i64) void {
    tell(.{ .op = 7, .slot = slot, .reason = reason });
    tell(.{ .op = 8, .slot = slot });
    c.abort(now);
}

/// Before `TCPIP` ends: the next `poll` tells the other machines.
pub fn abortAll() void {
    for (&conns) |*c| if (c.use != .free) c.abort(0);
}
