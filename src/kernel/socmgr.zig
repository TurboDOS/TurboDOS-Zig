//! TCP connections for programs (`SOCMGR`): functions 263 to 265.
//!
//! The kernel knows nothing about TCP. For each socket it keeps two buffers and
//! a few states. Programs use one side (263, 265). The program that has the
//! network card (`netfrm`) uses the other one (264): it moves the data between
//! these buffers and the network. That is `TCPIP`.
//!
//! So a call never waits for another program to answer. When a program ends, its
//! sockets are closed, and when `TCPIP` ends, all connections are reset.
//!
//! The kernel is not preempted, so nothing here needs a lock.

const std = @import("std");
const builtin = @import("builtin");
const build_options = if (builtin.is_test) struct {
    pub const has_socmgr = true;
} else @import("build_options");
const hal = if (builtin.is_test) TestHal else @import("hal");
const dspchr = if (builtin.is_test) TestDspchr else @import("dspchr.zig");
const memmgr = if (builtin.is_test) TestMem else @import("memmgr.zig");
const netfrm = if (builtin.is_test) TestNetfrm else @import("netfrm.zig");
const osntry = if (builtin.is_test) TestOsntry else @import("osntry.zig");
const netreq = if (builtin.is_test) TestNetreq else @import("netreq.zig");

pub const enabled = build_options.has_socmgr;

pub const MAX_SOCKETS: usize = 40;
pub const MAX_CONNECTIONS: usize = 32;
pub const MAX_LISTENERS: usize = MAX_SOCKETS - MAX_CONNECTIONS;
pub const MAX_WAIT_ITEMS: usize = 40;
/// Connections of one listener that no program has accepted yet.
const MAX_BACKLOG: u32 = 16;
/// Only privileged users may listen below this port.
const FIRST_FREE_PORT: u16 = 1024;
/// How often a waiting call looks if it should end.
const LOOK_TICKS: u64 = 50;
pub const FOREVER: u32 = 0xFFFF_FFFF;

/// Negative results. -1 to -7 are those of functions 242 to 244.
pub const Fail = enum(i32) {
    /// `TCPIP` does not run, or the system has no `SOCMGR`.
    no_network = -1,
    not_owner = -3,
    bad_parameter = -4,
    /// Nothing within the time given: try again.
    again = -5,
    not_privileged = -6,
    no_memory = -7,
    port_in_use = -8,
    /// The other side or `TCPIP` has ended the connection.
    reset = -9,
    refused = -10,
    timed_out = -11,
    too_many = -12,
    _,

    fn value(self: Fail) isize {
        return @backingInt(self);
    }
};

pub const Operation = enum(u16) {
    info = 0x0300,
    listen = 0x0301,
    accept = 0x0302,
    connect = 0x0303,
    send = 0x0304,
    receive = 0x0305,
    close = 0x0306,
    abort = 0x0307,
    _,
};

/// Function 263: `tdos_sock_t`
pub const Request = extern struct {
    op: Operation,
    port: u16 = 0,
    addr: [4]u8 = @splat(0),
    handle: u32 = 0,
    /// Bytes at `buf`, or for `listen` the longest queue.
    len: u32 = 0,
    buf: usize = 0,
    /// Ticks of 20 ms to wait, or `FOREVER`.
    wait: u32 = 0,
    reserved: u32 = 0,
};

/// Function 265: one of the things to wait for.
pub const WaitItem = extern struct {
    handle: u32,
    kind: u8 = KIND_SOCKET,
    want: u8 = 0,
    got: u8 = 0,
    reserved: u8 = 0,
};
pub const KIND_SOCKET: u8 = 1;
/// Data, the end of the data, or a connection to accept.
pub const READABLE: u8 = 1;
/// Room for data. A new connection is open.
pub const WRITABLE: u8 = 2;
/// Always reported: the next call returns the reason.
pub const FAILED: u8 = 4;

pub const ProviderOp = enum(u16) {
    /// Starts the service. `addr` is the machine's address; `seed` comes back.
    attach = 0,
    /// The states of all sockets (`[MAX_SOCKETS]Entry`).
    table = 1,
    /// Listener `slot` has a connection from `addr`, `port`: returns its slot.
    accepted = 2,
    /// A connection of `connect` is open.
    established = 3,
    push = 4,
    pull = 5,
    /// The other side sends no more.
    end_of_data = 6,
    /// The connection is over. `reason` is a value of `Fail`.
    failed = 7,
    /// `TCPIP` does nothing more with this slot.
    release = 8,
    _,
};

/// Function 264.
pub const ProviderRequest = extern struct {
    op: ProviderOp,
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

pub const Kind = enum(u8) { free = 0, listener = 1, connecting = 2, open = 3 };

pub const Entry = extern struct {
    kind: Kind = .free,
    /// The program has closed it: send what is left, then end the connection.
    closing: bool = false,
    /// End the connection at once.
    aborting: bool = false,
    /// `TCPIP` has released it: only the program still has it.
    released: bool = false,
    addr: [4]u8 = @splat(0),
    /// The other side's port, or the one to listen on.
    port: u16 = 0,
    generation: u16 = 0,
    /// Bytes to fetch with `pull`.
    tx_count: u16 = 0,
    /// Bytes that `push` can take.
    rx_room: u16 = 0,
};

comptime {
    if (@sizeOf(Request) != @as(usize, if (@sizeOf(usize) == 8) 32 else 28)) @compileError("Request size");
    if (@offsetOf(Request, "buf") != 16) @compileError("Request.buf offset");
    if (@sizeOf(ProviderRequest) != @as(usize, if (@sizeOf(usize) == 8) 40 else 36)) @compileError("ProviderRequest size");
    if (@sizeOf(WaitItem) != 8) @compileError("WaitItem must be 8 bytes");
    if (@sizeOf(Entry) != 16) @compileError("Entry must be 16 bytes");
}

const Ring = struct {
    buf: ?[*]u8 = null,
    head: u16 = 0,
    count: u16 = 0,

    const SIZE: usize = memmgr.PAGE_SIZE;

    fn room(self: *const Ring) usize {
        return if (self.buf == null) 0 else SIZE - self.count;
    }

    /// The next bytes to read that lie together.
    fn filled(self: *const Ring) []const u8 {
        const b = self.buf orelse return &.{};
        return b[self.head..][0..@min(self.count, SIZE - self.head)];
    }

    /// The next free bytes that lie together.
    fn free(self: *const Ring) []u8 {
        const b = self.buf orelse return &.{};
        const tail = (self.head + self.count) % SIZE;
        return b[tail..][0..@min(SIZE - self.count, SIZE - tail)];
    }

    fn take(self: *Ring, n: usize) void {
        self.head = @intCast((self.head + n) % SIZE);
        self.count -= @intCast(n);
    }

    fn add(self: *Ring, n: usize) void {
        self.count += @intCast(n);
    }

    /// From the ring to a program, or null for a bad address.
    fn copyOut(self: *Ring, mem: anytype, addr: usize, len: usize) ?usize {
        var done: usize = 0;
        while (done < len and self.count > 0) {
            const part = self.filled();
            const n = @min(part.len, len - done);
            if (!mem.copyToUser(addr +% done, part[0..n])) return null;
            self.take(n);
            done += n;
        }
        return done;
    }

    fn copyIn(self: *Ring, mem: anytype, addr: usize, len: usize) ?usize {
        var done: usize = 0;
        while (done < len and self.room() > 0) {
            const part = self.free();
            const n = @min(part.len, len - done);
            if (!mem.copyFromUser(part[0..n], addr +% done)) return null;
            self.add(n);
            done += n;
        }
        return done;
    }
};

const Socket = struct {
    kind: Kind = .free,
    generation: u16 = 0,
    /// The program that has it, or null when it has closed it or not accepted it.
    owner: ?*dspchr.Process = null,
    /// `owner` waits for a change of this socket.
    waited: bool = false,
    closing: bool = false,
    aborting: bool = false,
    released: bool = false,
    end_of_data: bool = false,
    fail: ?Fail = null,
    addr: [4]u8 = @splat(0),
    port: u16 = 0,
    /// A listener: the most connections in its queue.
    backlog: u32 = 0,
    /// In the queue of this listener, since `queued_at`.
    listener: ?u16 = null,
    queued_at: u32 = 0,
    rx: Ring = .{},
    tx: Ring = .{},

    /// Lets the program look at it now.
    fn changed(self: *Socket) void {
        if (self.waited) if (self.owner) |p| dspchr.wakeDelayed(p);
    }

    fn ready(self: *const Socket, index: usize) u8 {
        var got: u8 = 0;
        if (self.kind == .listener) {
            if (firstQueued(index) != null) got |= READABLE;
        } else {
            if (self.rx.count > 0 or self.end_of_data) got |= READABLE;
            if (self.kind == .open and self.fail == null and self.tx.room() > 0) got |= WRITABLE;
        }
        if (self.fail != null) got |= FAILED;
        return got;
    }
};

var sockets: [MAX_SOCKETS]Socket = @splat(.{});
var provider: bool = false;
var address: [4]u8 = @splat(0);
var queue_clock: u32 = 0;

// --- Slots ---

fn allocate(kind: Kind) error{ too_many, no_memory }!u16 {
    var same: usize = 0;
    var free: ?usize = null;
    for (&sockets, 0..) |*s, i| {
        if (s.kind == .free) {
            if (free == null) free = i;
        } else if ((s.kind == .listener) == (kind == .listener)) same += 1;
    }
    if (same >= @as(usize, if (kind == .listener) MAX_LISTENERS else MAX_CONNECTIONS)) return error.too_many;
    const i = free orelse return error.too_many;
    const s = &sockets[i];
    var rx: Ring = .{};
    var tx: Ring = .{};
    if (kind != .listener) {
        const pages = memmgr.allocUserPages(2) orelse return error.no_memory;
        rx.buf = pages;
        tx.buf = pages + Ring.SIZE;
    }
    s.* = .{ .kind = kind, .generation = s.generation +% 1, .rx = rx, .tx = tx };
    return @intCast(i);
}

/// Frees a slot when neither side has it any more.
fn freeIfDone(s: *Socket) void {
    if (s.kind == .free or s.owner != null or s.listener != null or !s.released) return;
    if (s.rx.buf) |b| memmgr.freePages(@ptrCast(@alignCast(b)), 2);
    s.* = .{ .generation = s.generation };
}

fn handleOf(i: usize) isize {
    return @intCast((@as(u32, sockets[i].generation) << 8) | @as(u32, @intCast(i + 1)));
}

/// The caller's own socket, or null.
fn find(handle: u32) ?u16 {
    const i = (handle & 0xFF) -% 1;
    if (i >= MAX_SOCKETS) return null;
    const s = &sockets[i];
    if (s.kind == .free or s.generation != handle >> 8) return null;
    if (s.owner == null or s.owner != dspchr.currentProcess()) return null;
    return @intCast(i);
}

fn firstQueued(listener: usize) ?u16 {
    var first: ?u16 = null;
    for (&sockets, 0..) |*s, i| {
        if (s.listener != @as(u16, @intCast(listener))) continue;
        if (first) |f| if (sockets[f].queued_at -% s.queued_at > 1 << 31) continue;
        first = @intCast(i);
    }
    return first;
}

fn closeSlot(i: usize, at_once: bool) void {
    const s = &sockets[i];
    if (s.kind == .listener) for (&sockets) |*q| {
        if (q.listener != @as(u16, @intCast(i))) continue;
        q.listener = null;
        q.aborting = true;
        freeIfDone(q);
    };
    s.owner = null;
    s.waited = false;
    s.closing = true;
    // Data that came and that nobody has read: the other side should know.
    if (at_once or s.rx.count > 0) s.aborting = true;
    freeIfDone(s);
    netfrm.kick();
}

/// At the end of every program: closes its sockets. When it is `TCPIP`, all
/// connections are over.
pub fn endProgram() void {
    const me = dspchr.currentProcess() orelse return;
    for (&sockets, 0..) |*s, i| if (s.kind != .free and s.owner == me) closeSlot(i, false);
    if (netfrm.isOwner()) providerGone();
}

/// The program that has the network card gives it back.
pub fn providerGone() void {
    if (!provider) return;
    provider = false;
    for (&sockets) |*s| {
        if (s.kind == .free) continue;
        s.released = true;
        s.listener = null; // nobody has accepted it
        if (s.fail == null) s.fail = .reset;
        s.changed();
        freeIfDone(s);
    }
}

// --- Function 263: programs ---

const Error = osntry.Error;

/// Waits for a change of the sockets in `list`, until `deadline`. False when the
/// time is over.
fn waitForChange(list: []const u16, deadline: u64) Error!bool {
    const now = hal.ticks50Hz();
    if (now >= deadline) return false;
    for (list) |i| sockets[i].waited = true;
    dspchr.delay(@min(deadline - now, LOOK_TICKS));
    for (list) |i| sockets[i].waited = false;
    try osntry.checkAbort();
    return true;
}

fn deadlineOf(wait: u32) u64 {
    return if (wait == FOREVER) std.math.maxInt(u64) else hal.ticks50Hz() + wait;
}

pub noinline fn programCall(block: usize, mem: anytype) Error!isize {
    var req: Request = undefined;
    if (!mem.copyFromUser(std.mem.asBytes(&req), block)) return Fail.bad_parameter.value();
    const res: Fail = switch (req.op) {
        .info => blk: {
            if (!provider) break :blk .no_network;
            req.addr = address;
            break :blk @fromBackingInt(@as(i32, 0));
        },
        .listen => return listen(&req),
        .connect => return connect(&req),
        .accept, .send, .receive, .close, .abort => {
            const i = find(req.handle) orelse return Fail.not_owner.value();
            if ((req.op == .accept) != (sockets[i].kind == .listener) and
                req.op != .close and req.op != .abort) return Fail.bad_parameter.value();
            const deadline = deadlineOf(req.wait);
            while (true) {
                const n = switch (req.op) {
                    .accept => accept(i, &req),
                    .send => send(i, &req, mem),
                    .receive => receive(i, &req, mem),
                    else => {
                        closeSlot(i, req.op == .abort);
                        return 0;
                    },
                };
                if (n != Fail.again.value()) {
                    if (req.op != .accept or n < 0) return n;
                    return if (mem.copyToUser(block, std.mem.asBytes(&req))) n else Fail.bad_parameter.value();
                }
                if (!try waitForChange(&.{i}, deadline)) return n;
            }
        },
        _ => .bad_parameter,
    };
    if (res.value() == 0 and !mem.copyToUser(block, std.mem.asBytes(&req))) return Fail.bad_parameter.value();
    return res.value();
}

fn listen(req: *const Request) isize {
    if (!provider) return Fail.no_network.value();
    if (req.port == 0) return Fail.bad_parameter.value();
    if (req.port < FIRST_FREE_PORT and !netreq.isPrivileged()) return Fail.not_privileged.value();
    for (&sockets) |*s| if (s.kind == .listener and !s.closing and s.port == req.port) return Fail.port_in_use.value();
    const i = allocate(.listener) catch |err| return failOf(err);
    const s = &sockets[i];
    s.owner = dspchr.currentProcess();
    s.port = req.port;
    s.backlog = std.math.clamp(req.len, 1, MAX_BACKLOG);
    netfrm.kick();
    return handleOf(i);
}

fn connect(req: *const Request) isize {
    if (!provider) return Fail.no_network.value();
    if (req.port == 0 or req.addr[0] == 0 or req.addr[0] >= 224) return Fail.bad_parameter.value();
    const i = allocate(.connecting) catch |err| return failOf(err);
    const s = &sockets[i];
    s.owner = dspchr.currentProcess();
    s.addr = req.addr;
    s.port = req.port;
    netfrm.kick();
    return handleOf(i);
}

fn failOf(err: error{ too_many, no_memory }) isize {
    return switch (err) {
        error.too_many => Fail.too_many.value(),
        error.no_memory => Fail.no_memory.value(),
    };
}

fn accept(i: u16, req: *Request) isize {
    const q = firstQueued(i) orelse
        return (sockets[i].fail orelse Fail.again).value();
    const s = &sockets[q];
    s.listener = null;
    s.owner = dspchr.currentProcess();
    req.addr = s.addr;
    req.port = s.port;
    return handleOf(q);
}

fn send(i: u16, req: *const Request, mem: anytype) isize {
    const s = &sockets[i];
    if (s.fail) |f| return f.value();
    if (req.len == 0) return 0;
    if (s.kind != .open or s.tx.room() == 0) return Fail.again.value();
    const n = s.tx.copyIn(mem, req.buf, req.len) orelse return Fail.bad_parameter.value();
    netfrm.kick();
    return @intCast(n);
}

fn receive(i: u16, req: *const Request, mem: anytype) isize {
    const s = &sockets[i];
    if (req.len == 0) return Fail.bad_parameter.value(); // 0 means the end of the data
    if (s.rx.count == 0) {
        if (s.end_of_data) return 0;
        return (s.fail orelse Fail.again).value();
    }
    const n = s.rx.copyOut(mem, req.buf, req.len) orelse return Fail.bad_parameter.value();
    netfrm.kick();
    return @intCast(n);
}

// --- Function 265 ---

/// Waits until one of `count` things is ready. Returns how many are.
pub noinline fn waitCall(block: usize, count: usize, wait: usize, mem: anytype) Error!isize {
    var items: [MAX_WAIT_ITEMS]WaitItem = undefined;
    if (count == 0 or count > items.len) return Fail.bad_parameter.value();
    const bytes = std.mem.sliceAsBytes(items[0..count]);
    if (!mem.copyFromUser(bytes, block)) return Fail.bad_parameter.value();
    var list: [MAX_WAIT_ITEMS]u16 = undefined;
    for (items[0..count], list[0..count]) |*item, *i| {
        if (item.kind != KIND_SOCKET) return Fail.bad_parameter.value();
        i.* = find(item.handle) orelse return Fail.not_owner.value();
    }
    const deadline = deadlineOf(@truncate(wait));
    while (true) {
        var n: isize = 0;
        for (items[0..count], list[0..count]) |*item, i| {
            item.got = sockets[i].ready(i) & (item.want | FAILED);
            if (item.got != 0) n += 1;
        }
        if (n > 0 or !try waitForChange(list[0..count], deadline)) {
            return if (mem.copyToUser(block, bytes)) n else Fail.bad_parameter.value();
        }
    }
}

// --- Function 264: TCPIP ---

pub noinline fn providerCall(block: usize, mem: anytype) isize {
    const bad = Fail.bad_parameter.value();
    if (!netfrm.isOwner()) return Fail.not_owner.value();
    var req: ProviderRequest = undefined;
    if (!mem.copyFromUser(std.mem.asBytes(&req), block)) return bad;
    if (req.op == .attach) {
        address = req.addr;
        provider = true;
        for (&req.seed) |*v| v.* = hal.bootEntropy();
        return if (mem.copyToUser(block, std.mem.asBytes(&req))) 0 else bad;
    }
    if (!provider) return Fail.not_owner.value();
    if (req.op == .table) {
        netfrm.clearKick();
        if (req.len != @sizeOf([MAX_SOCKETS]Entry)) return bad;
        for (&sockets, 0..) |*s, i| {
            const e = entryOf(s);
            if (!mem.copyToUser(req.buf +% i * @sizeOf(Entry), std.mem.asBytes(&e))) return bad;
        }
        return 0;
    }
    if (req.slot >= MAX_SOCKETS) return bad;
    const s = &sockets[req.slot];
    if (s.kind == .free or s.released) return bad;
    switch (req.op) {
        .accepted => return accepted(req.slot, req.addr, req.port),
        .established => {
            if (s.kind != .connecting) return bad;
            s.kind = .open;
        },
        .push => {
            const n = s.rx.copyIn(mem, req.buf, req.len) orelse return bad;
            s.changed();
            return @intCast(n);
        },
        .pull => {
            const n = s.tx.copyOut(mem, req.buf, req.len) orelse return bad;
            s.changed();
            return @intCast(n);
        },
        .end_of_data => s.end_of_data = true,
        .failed => if (s.fail == null) {
            if (req.reason >= 0) return bad;
            s.fail = @fromBackingInt(req.reason);
        },
        .release => {
            if (s.kind != .listener and s.fail == null) s.fail = .reset;
            s.released = true;
            s.changed();
            freeIfDone(s);
            return 0;
        },
        else => return bad,
    }
    s.changed();
    return 0;
}

fn entryOf(s: *const Socket) Entry {
    return .{
        .kind = s.kind,
        .closing = s.closing,
        .aborting = s.aborting,
        .released = s.released,
        .addr = s.addr,
        .port = s.port,
        .generation = s.generation,
        .tx_count = s.tx.count,
        .rx_room = @intCast(s.rx.room()),
    };
}

fn accepted(listener: u16, addr: [4]u8, port: u16) isize {
    const l = &sockets[listener];
    if (l.kind != .listener or l.closing) return Fail.bad_parameter.value();
    var queued: u32 = 0;
    for (&sockets) |*s| if (s.listener == listener) {
        queued += 1;
    };
    if (queued >= l.backlog) return Fail.too_many.value();
    const i = allocate(.open) catch |err| return failOf(err);
    const s = &sockets[i];
    s.addr = addr;
    s.port = port;
    s.listener = listener;
    s.queued_at = queue_clock;
    queue_clock +%= 1;
    l.changed();
    return i;
}

// --- Host unit tests ---

const TestHal = struct {
    var ticks: u64 = 100;
    pub fn ticks50Hz() u64 {
        return ticks;
    }
    pub fn bootEntropy() u32 {
        return 7;
    }
};

const TestDspchr = struct {
    pub const Process = struct { id: u8 };
    var procs = [_]Process{ .{ .id = 5 }, .{ .id = 6 }, .{ .id = 7 } };
    var current: usize = 0;
    var woken: usize = 0;
    var while_waiting: ?*const fn () void = null;

    pub fn currentProcess() ?*Process {
        return &procs[current];
    }
    pub fn wakeDelayed(_: *Process) void {
        woken += 1;
    }
    pub fn delay(ticks: u64) void {
        if (while_waiting) |f| f();
        while_waiting = null;
        TestHal.ticks += ticks;
    }
};

const TestMem = struct {
    pub const PAGE_SIZE: usize = 4096;
    var used: usize = 0;
    pub fn allocUserPages(n: usize) ?[*]align(PAGE_SIZE) u8 {
        const m = std.testing.allocator.alignedAlloc(u8, .fromByteUnits(PAGE_SIZE), n * PAGE_SIZE) catch return null;
        used += n;
        return m.ptr;
    }
    pub fn freePages(p: [*]align(PAGE_SIZE) u8, n: usize) void {
        std.testing.allocator.free(p[0 .. n * PAGE_SIZE]);
        used -= n;
    }
};

const TestNetfrm = struct {
    var kicks: usize = 0;
    /// Process 0 of the test is TCPIP.
    pub fn isOwner() bool {
        return TestDspchr.current == 0;
    }
    pub fn kick() void {
        kicks += 1;
    }
    pub fn clearKick() void {}
};

const TestOsntry = struct {
    pub const Error = error{Aborted};
    pub fn checkAbort() TestOsntry.Error!void {}
};

const TestNetreq = struct {
    var privileged = true;
    pub fn isPrivileged() bool {
        return privileged;
    }
};

const TestUser = struct {
    fn copyFromUser(_: TestUser, dst: []u8, addr: usize) bool {
        if (addr == 0) return false;
        @memcpy(dst, @as([*]const u8, @ptrFromInt(addr))[0..dst.len]);
        return true;
    }
    fn copyToUser(_: TestUser, addr: usize, src: []const u8) bool {
        if (addr == 0) return false;
        @memcpy(@as([*]u8, @ptrFromInt(addr))[0..src.len], src);
        return true;
    }
};

fn tcpip(req: ProviderRequest) isize {
    var r = req;
    const was = TestDspchr.current;
    defer TestDspchr.current = was;
    TestDspchr.current = 0;
    return providerCall(@intFromPtr(&r), TestUser{});
}

fn program(req: Request) !isize {
    var r = req;
    return programCall(@intFromPtr(&r), TestUser{});
}

test "a connection from outside, data both ways, and the end of both programs" {
    const expect = std.testing.expect;
    TestDspchr.current = 1;
    try expect(try program(.{ .op = .listen, .port = 23 }) == -1); // no TCPIP
    try expect(tcpip(.{ .op = .attach, .addr = .{ 10, 0, 0, 1 } }) == 0);
    TestNetreq.privileged = false;
    try expect(try program(.{ .op = .listen, .port = 23 }) == -6);
    TestNetreq.privileged = true;
    const l: u32 = @intCast(try program(.{ .op = .listen, .port = 23, .len = 2 }));
    try expect(try program(.{ .op = .listen, .port = 23 }) == -8);
    try expect(try program(.{ .op = .accept, .handle = l, .wait = 5 }) == -5);
    try expect(try program(.{ .op = .send, .handle = l, .len = 1 }) == -4);

    // It arrives while the program waits. The queue has two places.
    TestDspchr.while_waiting = &struct {
        fn f() void {
            std.debug.assert(tcpip(.{ .op = .accepted, .slot = 0, .port = 1111 }) == 1);
        }
    }.f;
    const c: u32 = @intCast(try program(.{ .op = .accept, .handle = l, .wait = 5 }));
    try expect(TestDspchr.woken == 1);
    try expect(tcpip(.{ .op = .accepted, .slot = 0, .port = 2 }) == 2);
    try expect(tcpip(.{ .op = .accepted, .slot = 0, .port = 3 }) == 3);
    try expect(tcpip(.{ .op = .accepted, .slot = 0, .port = 4 }) == -12);

    // Across the end of the ring, in both directions.
    var big: [6000]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i *% 7);
    var out: [6000]u8 = undefined;
    for ([_]usize{ 3000, 3000, 5000 }) |len| {
        const n = @min(len, 4096);
        try expect(tcpip(.{ .op = .push, .slot = 1, .buf = @intFromPtr(&big), .len = @intCast(len) }) == n);
        try expect(try program(.{ .op = .receive, .handle = c, .buf = @intFromPtr(&out), .len = 6000 }) == n);
        try std.testing.expectEqualSlices(u8, big[0..n], out[0..n]);
        try expect(try program(.{ .op = .send, .handle = c, .buf = @intFromPtr(&big), .len = @intCast(len) }) == n);
        try expect(tcpip(.{ .op = .pull, .slot = 1, .buf = @intFromPtr(&out), .len = 6000 }) == n);
        try std.testing.expectEqualSlices(u8, big[0..n], out[0..n]);
    }
    try expect(try program(.{ .op = .receive, .handle = c, .buf = 0, .len = 5 }) == -5);
    try expect(tcpip(.{ .op = .push, .slot = 1, .buf = @intFromPtr(&big), .len = 1 }) == 1);
    try expect(try program(.{ .op = .receive, .handle = c, .buf = 0, .len = 5 }) == -4);

    // Another program has nothing to do with it.
    TestDspchr.current = 2;
    try expect(try program(.{ .op = .close, .handle = c }) == -3);
    try expect(try program(.{ .op = .send, .handle = 0 }) == -3);
    TestDspchr.current = 1;

    var items = [_]WaitItem{ .{ .handle = l, .want = READABLE }, .{ .handle = c, .want = WRITABLE } };
    try expect(try waitCall(@intFromPtr(&items), 2, 0, TestUser{}) == 2);
    try expect(items[0].got == READABLE and items[1].got == WRITABLE);

    // The end of the data comes after the data.
    try expect(tcpip(.{ .op = .end_of_data, .slot = 1 }) == 0);
    try expect(try program(.{ .op = .receive, .handle = c, .buf = @intFromPtr(&out), .len = 5 }) == 1);
    try expect(try program(.{ .op = .receive, .handle = c, .buf = @intFromPtr(&out), .len = 5 }) == 0);

    // The program ends: TCPIP still sends the rest, and the queue is given up.
    try expect(try program(.{ .op = .send, .handle = c, .buf = @intFromPtr(&big), .len = 9 }) == 9);
    endProgram();
    try expect(sockets[1].closing and !sockets[1].aborting and sockets[2].aborting and TestMem.used == 6);
    for ([_]u16{ 1, 2, 3, 0 }) |slot| try expect(tcpip(.{ .op = .release, .slot = slot }) == 0);
    try expect(TestMem.used == 0);
    try expect(try program(.{ .op = .receive, .handle = c, .buf = 1, .len = 1 }) == -3);
}

test "TCPIP ends while programs have connections" {
    const expect = std.testing.expect;
    TestDspchr.current = 1;
    try expect(tcpip(.{ .op = .attach }) == 0);
    try expect(try program(.{ .op = .connect, .port = 1, .addr = .{ 224, 0, 0, 1 } }) == -4);
    const c: u32 = @intCast(try program(.{ .op = .connect, .port = 7, .addr = .{ 10, 0, 0, 2 } }));
    const l: u32 = @intCast(try program(.{ .op = .listen, .port = 2000 }));
    try expect(try program(.{ .op = .send, .handle = c, .buf = 1, .len = 1, .wait = 3 }) == -5); // not open yet
    try expect(tcpip(.{ .op = .established, .slot = 0 }) == 0);
    try expect(tcpip(.{ .op = .accepted, .slot = 1 }) == 2);
    var x: [3]u8 = "abc".*;
    try expect(tcpip(.{ .op = .push, .slot = 0, .buf = @intFromPtr(&x), .len = 3 }) == 3);

    TestDspchr.current = 0;
    endProgram();
    TestDspchr.current = 1;
    try expect(TestMem.used == 2); // the one that nobody accepted is gone
    try expect(try program(.{ .op = .info }) == -1);
    try expect(try program(.{ .op = .accept, .handle = l, .wait = FOREVER }) == -9);
    try expect(try program(.{ .op = .receive, .handle = c, .buf = @intFromPtr(&x), .len = 3 }) == 3);
    try expect(try program(.{ .op = .receive, .handle = c, .buf = @intFromPtr(&x), .len = 3 }) == -9);
    try expect(try program(.{ .op = .abort, .handle = c }) == 0);
    try expect(try program(.{ .op = .close, .handle = l }) == 0);
    try expect(TestMem.used == 0 and sockets[0].kind == .free and sockets[1].kind == .free);

    // No more than there is room for, and all of it comes back.
    try expect(tcpip(.{ .op = .attach }) == 0);
    var n: usize = 0;
    while (try program(.{ .op = .connect, .port = 7, .addr = .{ 10, 0, 0, 2 } }) > 0) n += 1;
    try expect(n == MAX_CONNECTIONS);
    endProgram();
    TestDspchr.current = 0;
    endProgram();
    try expect(TestMem.used == 0);
}
