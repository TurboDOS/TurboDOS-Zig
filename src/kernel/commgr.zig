//! Comm channels: T-functions 34 to 40, which programs call with function 248.
//! A channel with bit 7 is one of the server's. The others are here, with a
//! driver (`COMDRV` in the 8086 Implementor's Guide) behind `hal`.
//!
//! Function 270 is not in TurboDOS 86: a program claims a channel, so that no other can
//! read what is typed there, and moves whole blocks without waiting. It waits with
//! function 265 (`waitmgr`).

const std = @import("std");
const builtin = @import("builtin");
const has_comm = builtin.is_test or @import("build_options").has_comm;
pub const enabled = has_comm;
const hal = if (builtin.is_test) Fake else @import("hal");
const dspchr = if (builtin.is_test) Fake else @import("dspchr.zig");
const netreq = if (builtin.is_test) Fake else @import("netreq.zig");
const cpucon = if (builtin.is_test) struct {
    const enabled = false;
} else @import("cpucon.zig");
const sysgen_par = @import("sysgen_par.zig");
const osntry = if (builtin.is_test) Fake else @import("osntry.zig");

const REMOTE = 0x80;
/// How long output waits for room before it is lost: 10 seconds.
const OUTPUT_TICKS = 500;
/// How often to look if the program should end.
const LOOK_TICKS = 50;
/// How often the server is asked for input.
const REMOTE_TICKS = 5;

/// Processes that wait for a channel. All look when something has changed.
var waiting: [8]?*dspchr.Process = @splat(null);

/// Channels that can be claimed.
pub const CHANNELS = sysgen_par.COM_CHANNELS;
var owners: [CHANNELS]?*dspchr.Process = @splat(null);
/// Counts what `changed` has seen, for `waitmgr`.
var changes: usize = 0;

/// The numbers are those of `ptymgr.Result`.
pub const Result = enum(i32) {
    ok = 0,
    busy = -2,
    not_owner = -3,
    bad_parameter = -4,
    /// There is no port, or its adapter has been taken out.
    gone = -6,
    not_privileged = -13,

    fn value(self: Result) isize {
        return @backingInt(self);
    }
};

const Operation = enum(u8) {
    release = 0,
    claim = 1,
    read = 2,
    write = 3,
    /// Milliseconds since the start of the system, 32 bits. They begin again after 49 days.
    clock = 4,
    /// How many characters are not on the line yet.
    unsent = 5,
    _,
};

/// `COMAST` of the `.PAR` file: which port each channel is.
var table: [CHANNELS]u8 = @splat(0);

/// Before any program runs.
pub fn init() void {
    if (!has_comm) return;
    const cfg = sysgen_par.readConfig();
    table = cfg.comast;
    for (&table) |*port| if (hal.isSecondCpuConsole(port.*)) {
        port.* = 0;
    };
    hal.setInterruptHandler(.comm, changed);
    hal.commSetPlaces(cfg.usbcom);
}

fn portOf(channel: usize) u8 {
    return if (channel < CHANNELS) table[channel] else 0;
}

fn changed() void {
    changes +%= 1;
    for (waiting) |w| if (w) |p| dspchr.wakeDelayed(p);
    if (cpucon.enabled) cpucon.wake();
}

/// `func` is a T-function. Null: not one of these.
pub fn call(func: u8, channel: u8, value: u8) osntry.Error!?u8 {
    if (func < 34 or func > 40) return null;
    try osntry.checkAbort();
    if (channel & REMOTE != 0) {
        if (func == 35) {
            // Waits here: the server has other things to do.
            while (true) : (try pause(REMOTE_TICKS)) {
                if (try remote(34, channel, 0) == 0) continue;
                if (!try isThere(channel)) return none(func);
                break;
            }
        }
        const al = try remote(func, channel, value);
        // Yes to everything can also be a server that doesn't know the function.
        if ((func == 34 or func == 40) and al == 0xFF and !try isThere(channel)) return none(func);
        return al;
    }
    if (!has_comm) return none(func);
    return try local(func, channel, value);
}

/// There is no such channel.
fn none(func: u8) u8 {
    return if (func == 38) 0xFF else 0;
}

/// Whether the server has this channel.
fn isThere(channel: u8) osntry.Error!bool {
    return try remote(38, channel, 0) != 0xFF;
}

fn remote(func: u8, channel: u8, value: u8) osntry.Error!u8 {
    var regs: netreq.Regs = .{ .cl = func, .dh = channel, .dl = value };
    try netreq.callTFunction(&regs, null, null, null);
    return regs.al;
}

fn pause(ticks: u64) osntry.Error!void {
    dspchr.delay(ticks);
    try osntry.checkAbort();
}

/// Until something about a channel has changed, or it is time to look again.
/// Interrupts are off since the caller has looked.
fn wait() void {
    const slot = for (&waiting) |*w| {
        if (w.* == null) break w;
    } else return dspchr.delay(1);
    slot.* = dspchr.currentProcess();
    dspchr.delay(LOOK_TICKS);
    slot.* = null;
}

/// The other side stops the output with CTS, perhaps until it sees RTS.
fn held(s: hal.CommState) bool {
    return s.rate & 0x40 != 0 and s.signals & 0x80 == 0;
}

const Want = enum { input, room, quiet };

/// Waits until the channel is ready. False: it has no adapter, or `ticks` are
/// over; those start again whenever output that has to go out gets less.
fn waitFor(channel: u8, want: Want, ticks: ?u64) osntry.Error!bool {
    var start = hal.ticks50Hz();
    var unsent: usize = std.math.maxInt(usize);
    while (true) {
        {
            const irq = hal.disableInterrupts();
            defer hal.restoreInterrupts(irq);
            if (isOthers(channel)) return false;
            const s = hal.commState(portOf(channel));
            if (switch (want) {
                .input => s.input,
                .room => s.room and s.settled,
                .quiet => (s.unsent == 0 or held(s)) and s.settled and s.present,
            }) return true;
            if (!s.present) return false;
            if (want == .quiet and s.unsent < unsent) {
                unsent = s.unsent;
                start = hal.ticks50Hz();
            }
            if (ticks) |t| if (hal.ticks50Hz() -% start >= t) return false;
            wait();
        }
        try osntry.checkAbort();
    }
}

fn isOthers(channel: u8) bool {
    if (channel >= CHANNELS) return false;
    const owner = owners[channel] orelse return false;
    return owner != dspchr.currentProcess();
}

fn isMine(channel: usize) bool {
    return channel < CHANNELS and owners[channel] != null and owners[channel] == dspchr.currentProcess();
}

/// At the end of every program.
pub fn endProgram() void {
    if (!has_comm) return;
    const me = dspchr.currentProcess() orelse return;
    for (owners, 0..) |owner, i| if (owner == me) giveBack(i);
}

fn giveBack(channel: usize) void {
    dropInput(channel);
    owners[channel] = null;
}

/// What was typed for one program is not for the next. It can be a password.
fn dropInput(channel: usize) void {
    // More can come in meanwhile, but not for ever.
    for (0..4096) |_| if (hal.commRead(portOf(channel)) == null) return;
}

/// Function 270: `what` is the operation, and the channel in the lowest byte. `read` and
/// `write` return how many bytes, 0 when there is nothing or no room.
pub noinline fn control(what: usize, buf: usize, len: usize, privileged: bool, mem: anytype) isize {
    if (!has_comm) return -1;
    const channel: u8 = @truncate(what);
    const op: Operation = @fromBackingInt(@as(u8, @truncate(what >> 8)));
    if (op == .clock) return @as(i32, @bitCast(@as(u32, @truncate(hal.ticks50Hz() *% 20))));
    if (channel >= CHANNELS) return Result.bad_parameter.value();
    switch (op) {
        .claim => {
            if (!privileged) return Result.not_privileged.value();
            if (isOthers(channel)) return Result.busy.value();
            owners[channel] = dspchr.currentProcess();
            dropInput(channel);
            return 0;
        },
        .release, .read, .write, .unsent => if (!isMine(channel)) return Result.not_owner.value(),
        else => return Result.bad_parameter.value(),
    }
    if (op == .release) {
        giveBack(channel);
        return 0;
    }
    if (op == .unsent) {
        const s = hal.commState(portOf(channel));
        return if (s.present) @intCast(s.unsent) else Result.gone.value();
    }
    var part: [128]u8 = undefined;
    var done: usize = 0;
    while (done < len) {
        const want = @min(part.len, len - done);
        var n: usize = 0;
        if (op == .read) {
            while (n < want) : (n += 1) part[n] = hal.commRead(portOf(channel)) orelse break;
            if (!mem.copyToUser(buf +% done, part[0..n])) return Result.bad_parameter.value();
        } else {
            if (!mem.copyFromUser(part[0..want], buf +% done)) return Result.bad_parameter.value();
            // A new rate first.
            if (hal.commState(portOf(channel)).settled) {
                while (n < want and hal.commWrite(portOf(channel), part[n])) n += 1;
            }
        }
        done += n;
        if (n < want) break;
    }
    if (done == 0 and !hal.commState(portOf(channel)).present) return Result.gone.value();
    return @intCast(done);
}

// For `waitmgr`, which waits for several channels at once: bit n of `mask` is channel n.

/// 1: one of them has input. 2: one has room. Null: they are not all the caller's.
pub fn ready(mask: u32) ?u8 {
    if (mask >> CHANNELS != 0) return null;
    var got: u8 = 0;
    for (0..CHANNELS) |i| if (mask >> @intCast(i) & 1 != 0) {
        if (!isMine(i)) return null;
        const s = hal.commState(portOf(i));
        if (s.input) got |= 1;
        if (s.room and s.settled) got |= 2;
    };
    return got;
}

pub fn changeCount() usize {
    return @as(*const volatile usize, &changes).*;
}

/// As `dspchr.delay`, but a change since `seen` or during it ends it.
pub fn delay(ticks: u64, seen: usize) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    if (changeCount() != seen) return;
    const slot = for (&waiting) |*w| {
        if (w.* == null) break w;
    } else return dspchr.delay(1);
    slot.* = dspchr.currentProcess();
    dspchr.delay(ticks);
    slot.* = null;
}

fn local(func: u8, channel: u8, value: u8) osntry.Error!u8 {
    if (isOthers(channel)) return none(func);
    const s = hal.commState(portOf(channel));
    switch (func) {
        34 => return if (s.input) 0xFF else 0,
        35 => {
            while (try waitFor(channel, .input, null)) {
                if (hal.commRead(portOf(channel))) |b| return b;
            }
            return 0;
        },
        36 => while (try waitFor(channel, .room, OUTPUT_TICKS)) {
            if (hal.commWrite(portOf(channel), value)) break;
        },
        // What was sent before has to go out with the old setting.
        37, 39 => {
            if (!try waitFor(channel, .quiet, OUTPUT_TICKS) and !hal.commState(portOf(channel)).present) return 0;
            if (func == 37) hal.commSetRate(portOf(channel), value) else hal.commSetControls(portOf(channel), value);
            const start = hal.ticks50Hz();
            while (!hal.commState(portOf(channel)).settled and hal.ticks50Hz() -% start < OUTPUT_TICKS) try pause(1);
        },
        38 => return if (s.present) s.rate else none(func),
        // Bit 0 is an extension of MON32: there is room for output.
        else => return if (s.present) s.signals | @intFromBool(s.room and s.settled) else 0,
    }
    return 0;
}

/// A channel for the tests that changes a step at each wait.
const Fake = struct {
    pub const Error = error{Aborted};
    pub const Process = u8;
    pub const Regs = struct { al: u8 = 0, cl: u8, dh: u8 = 0, dl: u8 = 0 };
    pub const CommState = struct {
        present: bool = true,
        settled: bool = true,
        input: bool = false,
        room: bool = true,
        unsent: usize = 0,
        rate: u8 = 14,
        signals: u8 = 0x80,
    };
    var process: Process = 1;
    var now: u64 = 0;
    var s: CommState = .{};
    var on_wait: *const fn () void = nothing;
    var written: ?u8 = null;
    var abort = false;
    var remote_polls: usize = 0;
    /// A server that doesn't know these functions, such as tdfsd.
    var no_function = false;

    fn nothing() void {}
    fn setUp(f: *const fn () void) void {
        owners = @splat(null);
        process = 1;
        current = &process;
        s = .{};
        on_wait = f;
        written = null;
        abort = false;
        waiting = @splat(null);
        table = .{ 0x11, 0x20 } ++ @as([CHANNELS - 2]u8, @splat(0));
    }
    pub fn setInterruptHandler(_: anytype, _: anytype) void {}
    pub fn ticks50Hz() u64 {
        return now;
    }
    pub fn disableInterrupts() usize {
        return 0;
    }
    pub fn restoreInterrupts(_: usize) void {}
    pub fn commState(port: u8) CommState {
        return if (port == 0x11) s else .{ .present = false, .room = false };
    }
    pub fn isSecondCpuConsole(_: u8) bool {
        return false;
    }
    pub fn commRead(_: u8) ?u8 {
        s.input = false;
        return 'r';
    }
    pub fn commWrite(_: u8, b: u8) bool {
        written = b;
        return true;
    }
    pub fn commSetRate(_: u8, rate: u8) void {
        std.debug.assert(s.unsent == 0);
        s.rate = rate;
        s.settled = false;
    }
    pub fn commSetPlaces(_: [2]u16) void {}
    pub fn commSetControls(_: u8, _: u8) void {}
    var other: Process = 2;
    var current: *Process = &process;
    var memory: [300]u8 = undefined;
    pub fn copyToUser(_: Fake, at: usize, bytes: []const u8) bool {
        @memcpy(memory[at..][0..bytes.len], bytes);
        return true;
    }
    pub fn copyFromUser(_: Fake, bytes: []u8, at: usize) bool {
        @memcpy(bytes, memory[at..][0..bytes.len]);
        return true;
    }
    pub fn currentProcess() ?*Process {
        return current;
    }
    pub fn wakeDelayed(_: *Process) void {}
    pub fn delay(ticks: u64) void {
        now += ticks;
        on_wait();
    }
    pub fn checkAbort() Error!void {
        if (abort) return error.Aborted;
    }
    pub fn callTFunction(r: *Regs, _: ?*u8, _: ?*u8, _: ?*u8) Error!void {
        std.debug.assert(r.dh == 0x81);
        remote_polls += 1;
        if (no_function) {
            r.al = 0xFF;
            return;
        }
        r.al = if (r.cl == 34) (if (remote_polls < 4) 0 else 0xFF) else 'q';
    }
};

test "input waits for a character, and ends when the adapter goes or the program is stopped" {
    Fake.setUp(struct {
        fn f() void {
            Fake.s.input = true;
        }
    }.f);
    try std.testing.expectEqual(0, (try call(34, 0, 0)).?);
    try std.testing.expectEqual('r', (try call(35, 0, 0)).?);
    Fake.setUp(struct {
        fn f() void {
            Fake.s.present = false;
        }
    }.f);
    try std.testing.expectEqual(0, (try call(35, 0, 0)).?);
    Fake.setUp(struct {
        fn f() void {
            Fake.abort = true;
        }
    }.f);
    try std.testing.expectError(error.Aborted, call(35, 0, 0));
    try std.testing.expectEqual(null, waiting[0]);
}

test "output is lost after ten seconds without room" {
    Fake.setUp(Fake.nothing);
    _ = try call(36, 0, 'a');
    try std.testing.expectEqual('a', Fake.written.?);
    Fake.setUp(Fake.nothing);
    Fake.s.room = false;
    const start = Fake.now;
    _ = try call(36, 0, 'b');
    try std.testing.expectEqual(null, Fake.written);
    try std.testing.expectEqual(500, Fake.now - start);
}

test "the rate changes after the output, and is there when the call returns" {
    Fake.setUp(struct {
        fn f() void {
            if (Fake.s.unsent > 0) Fake.s.unsent -= 1 else Fake.s.settled = true;
        }
    }.f);
    // At a low rate that takes longer than 10 seconds.
    Fake.s.unsent = 100;
    _ = try call(37, 0, 15);
    try std.testing.expect(Fake.s.settled);
    try std.testing.expectEqual(15, (try call(38, 0, 0)).?);
    try std.testing.expectEqual(0x81, (try call(40, 0, 0)).?);
}

test "RTS can change while CTS holds the output back" {
    Fake.setUp(Fake.nothing);
    Fake.s.unsent = 5;
    Fake.s.rate = 0x4E;
    Fake.s.signals = 0;
    const start = Fake.now;
    _ = try call(39, 0, 0xC0);
    try std.testing.expectEqual(start, Fake.now);
}

test "no such channel, no such function, and the server's channel" {
    Fake.setUp(Fake.nothing);
    try std.testing.expectEqual(0xFF, (try call(38, 1, 0)).?);
    for ([_]u8{ 34, 35, 36, 37, 39, 40 }) |f| try std.testing.expectEqual(0, (try call(f, 1, 0)).?);
    try std.testing.expectEqual(null, try call(41, 0, 0));
    try std.testing.expectEqual(null, try call(33, 0, 0));
    Fake.remote_polls = 0;
    try std.testing.expectEqual('q', (try call(35, 0x81, 0)).?);
    try std.testing.expectEqual(6, Fake.remote_polls);
    Fake.no_function = true;
    defer Fake.no_function = false;
    for ([_]u8{ 34, 35, 40 }) |f| try std.testing.expectEqual(0, (try call(f, 0x81, 0)).?);
}

test "a claimed channel is there for its owner only" {
    Fake.setUp(Fake.nothing);
    const mem: Fake = .{};
    try std.testing.expectEqual(-13, control(0x100, 0, 0, false, mem));
    try std.testing.expectEqual(-3, control(0x200, 0, 10, true, mem));
    Fake.s.input = true;
    try std.testing.expectEqual(0, control(0x100, 0, 0, true, mem));
    try std.testing.expect(!Fake.s.input);
    Fake.s.unsent = 7;
    try std.testing.expectEqual(7, control(0x500, 0, 0, true, mem));
    Fake.memory[0] = 'z';
    try std.testing.expectEqual(200, control(0x300, 0, 200, true, mem));
    try std.testing.expectEqual(2, ready(1).?);
    try std.testing.expectEqual(null, ready(3));
    try std.testing.expectEqual(-6, blk: {
        _ = control(0x101, 0, 0, true, mem);
        break :blk control(0x201, 0, 0, true, mem);
    });
    Fake.current = &Fake.other;
    try std.testing.expectEqual(-2, control(0x100, 0, 0, true, mem));
    try std.testing.expectEqual(-3, control(0x000, 0, 0, true, mem));
    Fake.s.input = true;
    try std.testing.expectEqual(0, (try call(34, 0, 0)).?);
    try std.testing.expectEqual(0, (try call(35, 0, 0)).?);
    try std.testing.expectEqual(0xFF, (try call(38, 0, 0)).?);
    endProgram();
    try std.testing.expectEqual(-2, control(0x100, 0, 0, true, mem));
    Fake.current = &Fake.process;
    Fake.s.input = true;
    endProgram();
    try std.testing.expect(!Fake.s.input);
    Fake.current = &Fake.other;
    Fake.s.input = true;
    try std.testing.expectEqual('r', (try call(35, 0, 0)).?);
    try std.testing.expectEqual(-4, control(0x110, 0, 0, true, mem));
}
