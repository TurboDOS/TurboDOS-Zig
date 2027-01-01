//! USB devices that no driver in the kernel has taken, for drivers with the interface of
//! `driver_abi.zig` (`LODDRV`). One of them can have a driver: there is one circuit.
//!
//! Everything that waits for the bus has to happen in its process. So `run` has the
//! start of a driver done there.

const std = @import("std");
const usb = @import("usb_bus.zig");
pub const abi = @import("driver_abi.zig");

/// For one driver. A network adapter needs two.
const PIPES = 4;
/// How long `run` waits for the process of the bus, in ticks: that can be busy with other
/// devices.
const LONGEST_WAIT = 500;

pub const Ops = struct {
    irq: usb.IrqOps,
    /// A transfer has ended. Interrupts are off for this and for `gone`.
    done: *const fn (packet: *abi.Done) void,
    gone: *const fn () void,
    /// The driver's time to wait for the bus.
    look: *const fn () void,
};

pub const Device = struct {
    /// For the interface. Each time that something is plugged in, it gets another one.
    place: u32,
    target: usb.Target,
    vendor: u16,
    product: u16,
    class: u32,
};

const Pipe = struct {
    open: bool = false,
    slot: u8 = 0,
    bulk: usb.Bulk = undefined,
    data: [*]u8 = undefined,
};

var ops: Ops = undefined;
var devices: [usb.MAX_DEVICES]?Device = @splat(null);
var plugged: u32 = 0;
/// The device that has a driver, or is being offered to one.
var current: ?u8 = null;
var enabled = false;
var pipes: [PIPES]Pipe = @splat(.{});

pub const driver: usb.Driver = .{ .rest = true, .attach = attach, .detach = detach, .look = look };

/// Before the bus runs.
pub fn init(o: Ops) void {
    ops = o;
}

fn attach(at: u8, t: usb.Target, _: []const u8) usb.Error!bool {
    var d: [18]u8 = undefined;
    if (try usb.request(t, 0x80, 6, 0x0100, 0, &d) != d.len) return error.Failed;
    plugged +%= 1;
    devices[at] = .{
        .place = plugged << 8 | at,
        .target = t,
        .vendor = std.mem.readInt(u16, d[8..10], .little),
        .product = std.mem.readInt(u16, d[10..12], .little),
        .class = @as(u32, d[4]) << 16 | @as(u32, d[5]) << 8 | d[6],
    };
    return true;
}

fn detach(at: u8) void {
    devices[at] = null;
    if (current != at) return;
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    release();
    ops.gone();
}

/// The device that is plugged in at place `i` of the bus, if it has no driver.
pub fn get(i: usize) ?Device {
    if (current) |c| if (c == i) return null;
    return devices[i];
}

fn release() void {
    for (&pipes) |*p| {
        if (p.open) usb.host.closeBulk(p.slot);
        p.open = false;
    }
    current = null;
    enabled = false;
}

// Work for the process of the bus

var job: ?*const fn () void = null;
var job_runs = false;

fn look() void {
    if (job) |f| {
        job_runs = true;
        f();
        job = null;
        job_runs = false;
    } else if (enabled) ops.look();
}

/// Lets the process of the bus do `f`, and waits for it. False: it has no time.
pub fn run(f: *const fn () void, delay: usb.DelayFn) bool {
    const seen: *const volatile ?*const fn () void = &job;
    while (seen.* != null) delay(1);
    job = f;
    var ticks: usize = 0;
    while (seen.* != null) : (ticks += 1) {
        if (ticks >= LONGEST_WAIT and !job_runs) {
            job = null;
            return false;
        }
        delay(1);
    }
    return true;
}

/// In the process of the bus: from now on a driver can use the device. False: it is gone.
pub fn offer(place: u32) bool {
    const at: u8 = @truncate(place);
    if (current != null or at >= devices.len) return false;
    const d = devices[at] orelse return false;
    if (d.place != place) return false;
    current = at;
    return true;
}

/// The driver hasn't taken it.
pub fn takeBack() void {
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    release();
}

/// The driver has taken it: transfers can begin.
pub fn enable() void {
    enabled = true;
}

// For the driver

pub const functions: abi.Usb = .{
    .max_transfer = usb.MAX_BULK,
    .max_control = usb.MAX_CONTROL,
    .control = control,
    .openPipe = openPipe,
    .startPipe = startPipe,
    .clearPipe = clearPipe,
};

fn targetOf(place: u32) ?usb.Target {
    const d = devices[current orelse return null] orelse return null;
    return if (d.place == place) d.target else null;
}

fn errorCode(err: usb.Error) i32 {
    return if (err == error.Stalled) abi.ERR_STALLED else abi.ERR_USB;
}

fn control(place: u32, setup: *const [8]u8, data: ?[*]u8) callconv(.c) i32 {
    const t = targetOf(place) orelse return abi.ERR_USB;
    const len = std.mem.readInt(u16, setup[6..8], .little);
    if (len > usb.MAX_CONTROL or (len > 0 and data == null)) return abi.ERR_USB;
    const buf: []u8 = if (data) |p| p[0..len] else &.{};
    const got = usb.host.control(t, setup.*, buf, usb.delay) catch |err| return errorCode(err);
    return @intCast(got);
}

fn openPipe(place: u32, address: u32, max_packet: u32) callconv(.c) i32 {
    var t = targetOf(place) orelse return abi.ERR_USB;
    if (enabled or max_packet == 0 or max_packet > 1024 or address & 0x0F == 0) return abi.ERR_USB;
    t.max_packet = @intCast(max_packet);
    const i = for (&pipes, 0..) |*p, i| {
        if (!p.open) break i;
    } else return abi.ERR_USB;
    const p = &pipes[i];
    p.bulk = .{ .target = t, .endpoint = @truncate(address), .in = address & 0x80 != 0, .on_done = ended[i] };
    p.slot = usb.openBulk(&.{&p.bulk}) orelse return abi.ERR_USB;
    p.open = true;
    return @intCast(i);
}

fn startPipe(number: u32, data: [*]u8, len: u32) callconv(.c) i32 {
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    if (!enabled or number >= PIPES or len > usb.MAX_BULK) return abi.ERR_USB;
    const p = &pipes[number];
    if (!p.open or p.bulk.state == .busy) return abi.ERR_USB;
    p.data = data;
    usb.host.startBulk(p.slot, &p.bulk, if (p.bulk.in) &.{} else data[0..len], len);
    return if (p.bulk.state == .failed) abi.ERR_USB else 0;
}

fn clearPipe(number: u32) callconv(.c) i32 {
    if (number >= PIPES or !pipes[number].open) return abi.ERR_USB;
    usb.clearHalt(pipes[number].slot, &pipes[number].bulk) catch |err| return errorCode(err);
    return 0;
}

/// A transfer has no place for a number, so each pipe has its own function.
const ended = blk: {
    var list: [PIPES]*const fn () void = undefined;
    for (&list, 0..) |*f, i| f.* = struct {
        fn done() void {
            const p = &pipes[i];
            var packet: abi.Done = .{ .pipe = i, .result = switch (p.bulk.state) {
                .done => @intCast(p.bulk.len),
                .stalled => abi.ERR_STALLED,
                else => abi.ERR_USB,
            } };
            if (p.bulk.in and p.bulk.state == .done) usb.host.readBulk(p.slot, p.data[0..p.bulk.len]);
            ops.done(&packet);
        }
    }.done;
    break :blk list;
};

// --- Host unit tests ---

const Fake = struct {
    var step: usize = 0;
    var script: *const fn (step: usize) void = undefined;
    var transfer: ?*usb.Bulk = null;
    var closed: usize = 0;
    var gone: usize = 0;
    var last: abi.Done = undefined;

    fn off() usize {
        return 0;
    }
    fn on(_: usize) void {}
    fn isDone(p: *abi.Done) void {
        last = p.*;
    }
    fn isGone() void {
        gone += 1;
    }
    fn nothing() void {}
    fn wait(_: u64) void {
        step += 1;
        script(step);
    }
    fn control(_: usb.Target, s: [8]u8, data: []u8, _: usb.DelayFn) usb.Error!usize {
        if (s[1] != 6) return error.Stalled;
        const d = [_]u8{ 18, 1, 0x10, 2, 0xFF, 0xFE, 0, 64, 0x95, 0x0B, 0x90, 0x17, 0, 1, 1, 2, 3, 1 };
        const n = @min(data.len, d.len);
        @memcpy(data[0..n], d[0..n]);
        return n;
    }
    fn open(_: []const *const usb.Bulk, _: usb.DelayFn) ?u8 {
        return 5;
    }
    fn close(_: u8) void {
        closed += 1;
    }
    fn start(_: u8, b: *usb.Bulk, _: []const u8, len: usize) void {
        b.state = .busy;
        b.len = len;
        transfer = b;
    }
    fn readBulk(_: u8, out: []u8) void {
        @memset(out, 7);
    }
    fn none(_: usb.DelayFn) usb.Error!void {}
    fn noInterrupt(_: usb.Target, _: u4, _: u8, _: usb.DataFn, _: usb.DelayFn) ?u8 {
        return null;
    }
    const host: usb.Host = .{
        .start = none,
        .stop = nothing,
        .control = Fake.control,
        .openInterrupt = noInterrupt,
        .closeInterrupt = close,
        .openBulk = open,
        .cancelBulk = close,
        .closeBulk = close,
        .startBulk = start,
        .readBulk = readBulk,
    };
};

test "a device is offered, used, and pulled out" {
    usb.host = &Fake.host;
    usb.delay = Fake.wait;
    init(.{ .irq = .{ .disable = Fake.off, .restore = Fake.on }, .done = Fake.isDone, .gone = Fake.isGone, .look = Fake.nothing });
    try std.testing.expect(try attach(3, .{ .addr = 4 }, &.{}));
    const d = get(3).?;
    try std.testing.expect(d.vendor == 0x0B95 and d.product == 0x1790 and d.class == 0xFFFE00);

    var buf: [64]u8 = @splat(0);
    const setup = [8]u8{ 0x80, 6, 0, 1, 0, 0, 18, 0 };
    try std.testing.expectEqual(abi.ERR_USB, control(d.place, &setup, &buf)); // not offered
    try std.testing.expect(!offer(d.place + 0x100));
    try std.testing.expect(offer(d.place));
    try std.testing.expectEqual(null, get(3));
    try std.testing.expectEqual(18, control(d.place, &setup, &buf));
    try std.testing.expectEqual(abi.ERR_STALLED, control(d.place, &.{ 0x40, 1, 0, 0, 0, 0, 0, 0 }, null));
    try std.testing.expectEqual(abi.ERR_USB, control(d.place, &.{ 0x80, 6, 0, 1, 0, 0, 1, 1 }, &buf)); // 257
    try std.testing.expectEqual(abi.ERR_USB, control(d.place, &setup, null));
    try std.testing.expectEqual(0, openPipe(d.place, 0x82, 512));
    try std.testing.expectEqual(1, openPipe(d.place, 0x03, 512));
    try std.testing.expectEqual(abi.ERR_USB, startPipe(0, &buf, 64)); // too early
    enable();
    try std.testing.expectEqual(0, startPipe(0, &buf, 64));
    try std.testing.expectEqual(abi.ERR_USB, startPipe(0, &buf, 64)); // one at a time
    try std.testing.expectEqual(abi.ERR_USB, startPipe(2, &buf, 64));
    const b = Fake.transfer.?;
    b.len = 20;
    b.state = .done;
    b.on_done();
    try std.testing.expect(Fake.last.pipe == 0 and Fake.last.result == 20);
    try std.testing.expect(buf[19] == 7 and buf[20] != 7);
    try std.testing.expectEqual(0, startPipe(1, &buf, 9));
    Fake.transfer.?.state = .stalled;
    Fake.transfer.?.on_done();
    try std.testing.expect(Fake.last.pipe == 1 and Fake.last.result == abi.ERR_STALLED);

    detach(3);
    try std.testing.expect(Fake.gone == 1 and Fake.closed == 2);
    try std.testing.expectEqual(abi.ERR_USB, control(d.place, &setup, &buf));
    try std.testing.expectEqual(abi.ERR_USB, startPipe(0, &buf, 64));
    // The same plug again is another device.
    try std.testing.expect(try attach(3, .{ .addr = 4 }, &.{}));
    try std.testing.expect(!offer(d.place) and get(3).?.place != d.place);
    detach(3);
    try std.testing.expectEqual(1, Fake.gone);
}

test "work is done in the process of the bus, or not at all" {
    const S = struct {
        var n: usize = 0;
        fn work() void {
            n += 1;
        }
        fn bus(step: usize) void {
            if (step % 5 == 0) look();
        }
        fn dead(_: usize) void {}
    };
    Fake.script = S.bus;
    try std.testing.expect(run(S.work, Fake.wait));
    try std.testing.expectEqual(1, S.n);
    Fake.script = S.dead;
    try std.testing.expect(!run(S.work, Fake.wait));
    look();
    try std.testing.expectEqual(1, S.n);
}
