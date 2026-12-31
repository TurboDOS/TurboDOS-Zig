//! Comm channels: T-functions 34 to 40, which programs call with function 248.
//! A channel with bit 7 is one of the server's. The others are here, with a
//! driver (`COMDRV` in the 8086 Implementor's Guide) behind `hal`.

const std = @import("std");
const builtin = @import("builtin");
const has_comm = builtin.is_test or @import("build_options").has_comm;
const hal = if (builtin.is_test) Fake else @import("hal");
const dspchr = if (builtin.is_test) Fake else @import("dspchr.zig");
const netreq = if (builtin.is_test) Fake else @import("netreq.zig");
const osntry = if (builtin.is_test) Fake else @import("osntry.zig");

const REMOTE = 0x80;
/// How long output waits for room before it is lost: 10 seconds.
const OUTPUT_TICKS = 500;
/// How often to look if the program should end.
const LOOK_TICKS = 50;
/// How often the server is asked for input.
const REMOTE_TICKS = 5;

/// Processes that wait for a channel. All look when something has changed.
var waiting: [4]?*dspchr.Process = @splat(null);

/// Before any program runs.
pub fn init() void {
    if (!has_comm) return;
    hal.setInterruptHandler(.comm, changed);
    hal.commSetPlaces(@import("sysgen_par.zig").readConfig().usbcom);
}

fn changed() void {
    for (waiting) |w| if (w) |p| dspchr.wakeDelayed(p);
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
            const s = hal.commState(channel);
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

fn local(func: u8, channel: u8, value: u8) osntry.Error!u8 {
    const s = hal.commState(channel);
    switch (func) {
        34 => return if (s.input) 0xFF else 0,
        35 => {
            while (try waitFor(channel, .input, null)) {
                if (hal.commRead(channel)) |b| return b;
            }
            return 0;
        },
        36 => while (try waitFor(channel, .room, OUTPUT_TICKS)) {
            if (hal.commWrite(channel, value)) break;
        },
        // What was sent before has to go out with the old setting.
        37, 39 => {
            if (!try waitFor(channel, .quiet, OUTPUT_TICKS) and !hal.commState(channel).present) return 0;
            if (func == 37) hal.commSetRate(channel, value) else hal.commSetControls(channel, value);
            const start = hal.ticks50Hz();
            while (!hal.commState(channel).settled and hal.ticks50Hz() -% start < OUTPUT_TICKS) try pause(1);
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
        s = .{};
        on_wait = f;
        written = null;
        abort = false;
        waiting = @splat(null);
    }
    pub fn setInterruptHandler(_: anytype, _: anytype) void {}
    pub fn ticks50Hz() u64 {
        return now;
    }
    pub fn disableInterrupts() usize {
        return 0;
    }
    pub fn restoreInterrupts(_: usize) void {}
    pub fn commState(channel: usize) CommState {
        return if (channel == 0) s else .{ .present = false, .room = false };
    }
    pub fn commRead(_: usize) ?u8 {
        s.input = false;
        return 'r';
    }
    pub fn commWrite(_: usize, b: u8) bool {
        written = b;
        return true;
    }
    pub fn commSetRate(_: usize, rate: u8) void {
        std.debug.assert(s.unsent == 0);
        s.rate = rate;
        s.settled = false;
    }
    pub fn commSetPlaces(_: [2]u16) void {}
    pub fn commSetControls(_: usize, _: u8) void {}
    pub fn currentProcess() ?*Process {
        return &process;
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
