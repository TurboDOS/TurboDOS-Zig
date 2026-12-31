//! USB serial adapters (`COMUSB`): a class driver of the bus (`usb_bus.zig`),
//! and the comm channels that the kernel sees. The chips are in
//! `usb_serial_chips.zig`.
//!
//! Channel 0 is the first adapter that was plugged in, channel 1 the second. A
//! channel keeps its rate and RTS and DTR when its adapter is taken out, and the
//! next one gets them. Of an adapter with more ports, the first is used.
//!
//! Only the process of the bus can do control transfers, so it sets the rate and
//! the signals (`look`); until then the channel isn't `settled`.

const std = @import("std");
const usb = @import("usb_bus.zig");
const chips = @import("usb_serial_chips.zig");

pub const CHANNELS = 2;
const MAX_PACKET = 512;

/// The codes of T-37. As is usual, 0 to 2 are fast rates; the manual has 50, 75
/// and 110 there. 134.5 baud is 134 here.
const bauds = [16]u32{ 38400, 57600, 115200, 134, 150, 300, 600, 1200, 1800, 2000, 2400, 3600, 4800, 7200, 9600, 19200 };
const RATE_9600 = 14;
/// Options of T-37. Attention is for consoles, and only kept here.
const RATE_CTS = 0x40;
const RATE_NO_INPUT = 0x20;
const RATE_UNUSED = 0x10;

const TICKS = 50; // a second
/// A character has a start bit, 8 data bits and a stop bit.
const CHAR_BITS = 10;

pub const Ops = struct {
    irq: usb.IrqOps,
    /// Something about a channel has changed. Interrupts are off.
    wake: *const fn () void,
};

pub const State = struct {
    present: bool = false,
    /// The rate and the signals are what was asked for last.
    settled: bool = true,
    input: bool = false,
    room: bool = false,
    /// Characters that aren't on the line yet.
    unsent: usize = 0,
    rate: u8 = RATE_9600,
    /// As T-40 has them.
    signals: u8 = 0,
};

fn Ring(comptime size: usize) type {
    return struct {
        data: [size]u8 = undefined,
        /// They count on; the place is the remainder.
        read: usize = 0,
        written: usize = 0,

        const Self = @This();

        fn len(r: *const Self) usize {
            return r.written -% r.read;
        }

        fn room(r: *const Self) usize {
            return size - r.len();
        }

        fn put(r: *Self, byte: u8) void {
            r.data[r.written % size] = byte;
            r.written +%= 1;
        }

        fn get(r: *Self) u8 {
            defer r.read +%= 1;
            return r.data[r.read % size];
        }
    };
}

const Channel = struct {
    /// The device on the bus.
    place: ?u8 = null,
    chip: *const chips.Chip = undefined,
    port: chips.Port = undefined,
    in_slot: u8 = 0,
    out_slot: u8 = 0,
    status_pipe: ?u8 = null,
    in: usb.Bulk = undefined,
    out: usb.Bulk = undefined,
    /// Set after an error, until the process of the bus has cleared it.
    in_broken: bool = false,
    out_broken: bool = false,

    rx: Ring(1024) = .{},
    tx: Ring(512) = .{},
    signals: u8 = 0,
    out_len: usize = 0,
    /// What the adapter has taken, but not sent yet: bits times `TICKS`. It is
    /// reckoned from the rate, as most of the chips can't tell.
    buffered: u32 = 0,

    /// What was asked for last. It is for the next adapter too.
    asked: u8 = RATE_9600,
    /// What this adapter does of it.
    rate: u8 = RATE_9600,
    controls: u8 = chips.RTS | chips.DTR,
    new_rate: ?u8 = null,
    new_controls: bool = false,

    fn line(c: *const Channel, rate: u8) chips.Line {
        return .{ .baud = bauds[rate & 0x0F], .cts = rate & RATE_CTS != 0, .controls = c.controls };
    }

    /// Reads one packet, if all of it has room. Interrupts are off.
    fn startIn(c: *Channel) void {
        if (c.place == null or c.in_broken or c.in.state == .busy or c.rx.room() < c.port.ends.in_packet) return;
        usb.host.startBulk(c.in_slot, &c.in, &.{}, c.port.ends.in_packet);
    }

    /// Interrupts are off.
    fn startOut(c: *Channel) void {
        if (c.place == null or c.out_broken or c.out.state == .busy or c.tx.len() == 0) return;
        const n = @min(c.tx.len(), c.port.ends.out_packet);
        for (packet[0..n]) |*b| b.* = c.tx.get();
        c.out_len = n;
        usb.host.startBulk(c.out_slot, &c.out, packet[0..n], 0);
    }

    fn inDone(c: *Channel) void {
        if (c.in.state != .done) {
            c.in_broken = true;
            return;
        }
        const got = @min(c.in.len, packet.len);
        usb.host.readBulk(c.in_slot, packet[0..got]);
        const header = c.chip.header;
        if (header > 0 and got >= header) c.setSignals(packet[0..header]);
        if (got > header and c.rate & RATE_NO_INPUT == 0) {
            for (packet[header..got]) |b| c.rx.put(b);
            ops.wake();
        }
        c.startIn();
    }

    fn outDone(c: *Channel) void {
        if (c.out.state == .done) {
            // One tick more, as the next one can come at once.
            if (c.buffered == 0) c.buffered = bauds[c.rate & 0x0F];
            c.buffered += @intCast(c.out_len * CHAR_BITS * TICKS);
        } else c.out_broken = true;
        c.startOut();
        ops.wake();
    }

    fn unsent(c: *const Channel) usize {
        const flying = if (c.out.state == .busy) c.out_len else 0;
        return c.tx.len() + flying + (c.buffered + CHAR_BITS * TICKS - 1) / (CHAR_BITS * TICKS);
    }

    fn setSignals(c: *Channel, data: []const u8) void {
        c.signals = c.chip.report(data) orelse return;
    }
};

var ops: Ops = undefined;
var channels: [CHANNELS]Channel = @splat(.{});
/// Interrupts are off while it is used.
var packet: [MAX_PACKET]u8 = undefined;

/// The place on the bus (`usb.Target.path`) that each channel is for. 0: any that
/// isn't here. Without that, two adapters could change channels at the next start.
var places: [CHANNELS]u16 = @splat(0);

/// Before the bus runs.
pub fn setPlaces(p: [CHANNELS]u16) void {
    places = p;
}

fn channelFor(path: u32) ?usize {
    for (places, 0..) |p, i| if (p != 0 and p == path) return if (channels[i].place == null) i else null;
    for (places, &channels, 0..) |p, *c, i| if (p == 0 and c.place == null) return i;
    return null;
}

pub const driver: usb.Driver = .{ .attach = attach, .detach = detach, .look = look, .tick = tick };

/// The options of a rate code that a chip has.
fn possible(chip: *const chips.Chip, rate: u8) u8 {
    return if (chip.cts) rate else rate & ~@as(u8, RATE_CTS);
}

/// Before the bus runs.
pub fn init(platform_ops: Ops) void {
    ops = platform_ops;
}

/// The bus doesn't say whose transfer has ended, so each channel has its own.
const Done = struct { in: *const fn () void, out: *const fn () void, status: usb.DataFn };
const done: [CHANNELS]Done = blk: {
    var d: [CHANNELS]Done = undefined;
    for (&d, 0..) |*slot, i| {
        const F = struct {
            fn in() void {
                channels[i].inDone();
            }
            fn out() void {
                channels[i].outDone();
            }
            fn status(data: []const u8) void {
                channels[i].setSignals(data);
            }
        };
        slot.* = .{ .in = F.in, .out = F.out, .status = F.status };
    }
    break :blk d;
};

fn attach(place: u8, t: usb.Target, config: []const u8) usb.Error!bool {
    var dev: [18]u8 = undefined;
    if (try usb.request(t, 0x80, 6, 0x0100, 0, &dev) != dev.len) return error.Failed;
    const chip, const ends = chips.find(
        std.mem.readInt(u16, dev[8..10], .little),
        std.mem.readInt(u16, dev[10..12], .little),
        config,
    ) orelse return false;
    if (ends.in_packet <= chip.header) return false;
    const n = channelFor(t.path) orelse return false;
    const c = &channels[n];

    c.chip = chip;
    c.port = .{ .target = t, .ends = ends, .release = std.mem.readInt(u16, dev[12..14], .little) };
    c.signals = 0;
    try chip.start(&c.port);
    c.new_rate = null;
    c.new_controls = false;
    c.rate = possible(chip, c.asked);
    chip.set(&c.port, c.line(c.rate)) catch |err| {
        if (err != error.Stalled) return err;
        c.rate = c.rate & 0xF0 | RATE_9600;
        try chip.set(&c.port, c.line(c.rate));
    };
    try chip.setControls(&c.port, c.line(c.rate));

    const in_slot = usb.host.openBulk() orelse return false;
    const out_slot = usb.host.openBulk() orelse {
        usb.host.closeBulk(in_slot);
        return false;
    };
    c.in_slot = in_slot;
    c.out_slot = out_slot;
    c.in = .{ .target = t, .endpoint = ends.in, .in = true, .on_done = done[n].in };
    c.in.target.max_packet = ends.in_packet;
    c.out = .{ .target = t, .endpoint = ends.out, .in = false, .on_done = done[n].out };
    c.out.target.max_packet = ends.out_packet;
    c.in_broken = false;
    c.out_broken = false;
    if (chip.header == 0 and chip.signals == null and ends.status != 0) {
        var st = t;
        st.max_packet = ends.status_packet;
        // Without, the signals stay as they are.
        c.status_pipe = usb.openInterrupt(st, ends.status, done[n].status);
    }
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    // CDC-ACM only tells about changes, and has no CTS.
    if (c.signals == 0) c.setSignals(&.{ 0, 0 });
    c.rx = .{};
    c.tx = .{};
    c.buffered = 0;
    c.place = place;
    c.startIn();
    ops.wake();
    return true;
}

fn detach(place: u8) void {
    const c = for (&channels) |*c| {
        if (c.place == place) break c;
    } else return;
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    usb.host.closeBulk(c.in_slot);
    usb.host.closeBulk(c.out_slot);
    if (c.status_pipe) |p| usb.closeInterrupt(p);
    c.status_pipe = null;
    c.place = null;
    c.signals = 0;
    c.new_rate = null;
    c.new_controls = false;
    // What has come can still be read.
    c.tx = .{};
    ops.wake();
}

fn look() void {
    for (&channels) |*c| {
        if (c.place == null) continue;
        if (c.in_broken) clearHalt(c, &c.in, &c.in_broken);
        if (c.out_broken) clearHalt(c, &c.out, &c.out_broken);
        if (c.new_rate) |rate| {
            // If the chip can't do it, the old one stays, and T-38 shows that.
            const new = possible(c.chip, rate);
            const ok = if (c.chip.set(&c.port, c.line(new))) true else |_| false;
            if (!ok) c.chip.set(&c.port, c.line(c.rate)) catch {};
            const irq = ops.irq.disable();
            defer ops.irq.restore(irq);
            if (ok) {
                c.asked = rate;
                c.rate = new;
            }
            c.new_rate = null;
            ops.wake();
        }
        if (c.new_controls) {
            c.chip.setControls(&c.port, c.line(c.rate)) catch {};
            const irq = ops.irq.disable();
            defer ops.irq.restore(irq);
            c.new_controls = false;
            ops.wake();
        }
        if (c.chip.signals) |signals| c.signals = signals(&c.port) catch c.signals;
    }
}

/// 50 times a second, with interrupts off.
fn tick() void {
    for (&channels) |*c| {
        // CTS stops the line.
        if (c.buffered == 0 or (c.rate & RATE_CTS != 0 and c.signals & chips.CTS == 0)) continue;
        c.buffered -|= bauds[c.rate & 0x0F];
        if (c.buffered == 0) ops.wake();
    }
}

fn clearHalt(c: *Channel, b: *usb.Bulk, broken: *bool) void {
    _ = usb.request(c.port.target, 0x02, 1, 0, (if (b.in) @as(u16, 0x80) else 0) | b.endpoint, &.{}) catch return;
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    b.toggle = false;
    b.ping = false;
    broken.* = false;
    if (b.in) c.startIn() else c.startOut();
}

// The kernel's comm channels. None of these waits.

pub fn state(channel: usize) State {
    if (channel >= CHANNELS) return .{};
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    const c = &channels[channel];
    const present = c.place != null;
    return .{
        .present = present,
        .settled = c.new_rate == null and !c.new_controls,
        .input = c.rx.len() > 0,
        .room = present and c.tx.room() > 0,
        .unsent = if (present) c.unsent() else 0,
        .rate = c.rate,
        .signals = c.signals,
    };
}

pub fn read(channel: usize) ?u8 {
    if (channel >= CHANNELS) return null;
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    const c = &channels[channel];
    if (c.rx.len() == 0) return null;
    const b = c.rx.get();
    c.startIn();
    return b;
}

/// False: there is no room.
pub fn write(channel: usize, byte: u8) bool {
    if (channel >= CHANNELS) return false;
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    const c = &channels[channel];
    if (c.place == null or c.tx.room() == 0) return false;
    c.tx.put(byte);
    c.startOut();
    return true;
}

/// Before, the channel has to be settled and all output sent.
pub fn setRate(channel: usize, rate: u8) void {
    if (channel >= CHANNELS) return;
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    const c = &channels[channel];
    if (c.place == null) return;
    c.new_rate = rate & ~@as(u8, RATE_UNUSED);
}

pub fn setControls(channel: usize, controls: u8) void {
    if (channel >= CHANNELS) return;
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    const c = &channels[channel];
    if (c.place == null) return;
    c.controls = controls & (chips.RTS | chips.DTR);
    c.new_controls = true;
}

test {
    _ = chips;
}

/// An FTDI adapter whose input is its output, for the tests.
const Loop = struct {
    var in: ?*usb.Bulk = null;
    var out: ?*usb.Bulk = null;
    var waiting: Ring(4096) = .{};
    var answer: [64]u8 = undefined;
    var divisor: u16 = 0;
    /// Vendor and product.
    var product: [4]u8 = .{ 0x03, 4, 1, 0x60 };
    var controls: u16 = 0;
    var halts: usize = 0;
    var slots: usize = 0;
    var wakes: usize = 0;
    const config = [_]u8{ 9, 2, 32, 0, 1, 1, 0, 0x80, 50, 9, 4, 0, 0, 2, 0xFF, 0xFF, 0xFF, 2, 7, 5, 0x81, 2, 64, 0, 0, 7, 5, 2, 2, 64, 0, 0 };

    fn irqOff() usize {
        return 0;
    }
    fn irqOn(_: usize) void {}
    fn wake() void {
        wakes += 1;
    }
    fn wait(_: u64) void {}

    fn control(_: usb.Target, s: [8]u8, data: []u8, _: usb.DelayFn) usb.Error!usize {
        const value = std.mem.readInt(u16, s[2..4], .little);
        if (s[0] == 0x80) {
            const d = [18]u8{ 18, 1, 0, 2, 0, 0, 0, 8, product[0], product[1], product[2], product[3], 0, 6, 1, 2, 3, 1 };
            @memcpy(data, d[0..data.len]);
            return data.len;
        }
        if (s[0] == 0x02) halts += 1;
        if (s[0] == 0x40 and s[1] == 3) divisor = value;
        if (s[0] == 0x40 and s[1] == 1) controls = controls & ~(value >> 8) | (value >> 8 & value);
        return 0;
    }
    fn openBulk() ?u8 {
        slots += 1;
        return @intCast(slots - 1);
    }
    fn closeBulk(slot: u8) void {
        if (slot == 0) in = null else out = null;
        slots -= 1;
    }
    fn start(_: u8, b: *usb.Bulk, data: []const u8, len: usize) void {
        b.state = .busy;
        if (b.in) {
            std.debug.assert(len == 64);
            in = b;
        } else {
            for (data) |x| waiting.put(x);
            out = b;
        }
    }
    fn readBulk(_: u8, buf: []u8) void {
        @memcpy(buf, answer[0..buf.len]);
    }
    fn finish(b: *?*usb.Bulk, how: @TypeOf(in.?.state)) void {
        const x = b.* orelse return;
        b.* = null;
        x.state = how;
        x.on_done();
    }
    /// One packet each way. The first two bytes from the device are signals.
    fn step() void {
        finish(&out, .done);
        const b = in orelse return;
        const n: usize = @min(waiting.len(), 62);
        answer[0..2].* = .{ 0x31, 0x60 };
        for (answer[2..][0..n]) |*x| x.* = waiting.get();
        b.len = n + 2;
        finish(&in, .done);
    }
    fn none(_: usb.DelayFn) usb.Error!void {}
    fn openInterrupt(_: usb.Target, _: u4, _: usb.DataFn) ?u8 {
        return null;
    }
    fn closeInterrupt(_: u8) void {}
    fn stop() void {}

    const host: usb.Host = .{
        .start = none,
        .stop = stop,
        .control = control,
        .openInterrupt = openInterrupt,
        .closeInterrupt = closeInterrupt,
        .openBulk = openBulk,
        .cancelBulk = closeInterrupt,
        .closeBulk = closeBulk,
        .startBulk = start,
        .readBulk = readBulk,
    };

    fn setUp() !void {
        channels = @splat(.{});
        in = null;
        out = null;
        waiting = .{};
        slots = 0;
        halts = 0;
        usb.host = &host;
        usb.delay = wait;
        init(.{ .irq = .{ .disable = irqOff, .restore = irqOn }, .wake = wake });
        try std.testing.expect(try attach(3, .{ .addr = 4, .speed = .full, .max_packet = 8 }, &config));
    }
};

test "characters go out and come back in order, also when nobody reads for a while" {
    try Loop.setUp();
    try std.testing.expectEqual(0x4138, Loop.divisor);
    try std.testing.expectEqual(3, Loop.controls);
    try std.testing.expect(!state(0).input);
    var sent: usize = 0;
    while (sent < 3000) : (sent += 1) {
        while (!write(0, @truncate(sent *% 7))) Loop.step();
    }
    for (0..100) |_| Loop.step();
    for (0..200) |_| tick();
    try std.testing.expectEqual(0, state(0).unsent);
    // It doesn't take more from the adapter than it has room for.
    try std.testing.expectEqual(null, Loop.in);
    for (0..3000) |i| {
        const got = read(0) orelse blk: {
            Loop.step();
            break :blk read(0).?;
        };
        try std.testing.expectEqual(@as(u8, @truncate(i *% 7)), got);
    }
    try std.testing.expectEqual(null, read(0));
    try std.testing.expectEqual(chips.CTS | chips.DSR, state(0).signals);
}

test "rate, signals, and a rate that the chip can't do" {
    try Loop.setUp();
    setRate(0, 0x40 | 15);
    try std.testing.expect(!state(0).settled);
    look();
    try std.testing.expect(state(0).settled);
    try std.testing.expectEqual(0x40 | 15, state(0).rate);
    try std.testing.expectEqual(0x809C, Loop.divisor);
    setRate(0, 3); // 134.5 baud
    look();
    try std.testing.expectEqual(0x40 | 15, state(0).rate);
    try std.testing.expectEqual(0x809C, Loop.divisor);
    // 38400, 57600 and 115200: 78.125, 52.125 and 26 (AN232B-05).
    for ([_]u32{ 0xC04E, 0xC034, 0x001A }, 0..) |divisor, code| {
        setRate(0, 0x40 | @as(u8, @intCast(code)));
        look();
        try std.testing.expectEqual(0x40 | code, state(0).rate);
        try std.testing.expectEqual(divisor, Loop.divisor);
    }
    setRate(0, 0x40 | 15);
    setControls(0, chips.DTR);
    look();
    try std.testing.expectEqual(1, Loop.controls);
    // The next adapter gets the same.
    detach(3);
    try std.testing.expect(!state(0).present);
    try std.testing.expect(!write(0, 'x'));
    Loop.divisor = 0;
    try std.testing.expect(try attach(5, .{ .addr = 6, .speed = .full, .max_packet = 8 }, &Loop.config));
    try std.testing.expectEqual(0x809C, Loop.divisor);
    try std.testing.expectEqual(1, Loop.controls);
}

test "characters are sent when they are on the line, not when the adapter has them" {
    try Loop.setUp();
    setRate(0, 0x40 | 5); // 300 baud, CTS handshake
    look();
    for (0..128) |_| try std.testing.expect(write(0, 'x'));
    try std.testing.expectEqual(128, state(0).unsent);
    for (0..4) |_| Loop.step();
    // 1280 bits
    for (0..210) |_| tick();
    try std.testing.expect(state(0).unsent > 0);
    channels[0].signals = 0;
    for (0..100) |_| tick();
    try std.testing.expect(state(0).unsent > 0);
    channels[0].signals = chips.CTS;
    const before = Loop.wakes;
    for (0..5) |_| tick();
    try std.testing.expectEqual(0, state(0).unsent);
    try std.testing.expectEqual(before + 1, Loop.wakes);
}

test "an adapter that can't do something doesn't change what was asked for" {
    try Loop.setUp();
    setRate(0, 0x60 | 15);
    look();
    detach(3);
    // A CH340 on the channel: no CTS handshake.
    Loop.product = .{ 0x86, 0x1A, 0x23, 0x75 };
    defer Loop.product = .{ 0x03, 4, 1, 0x60 };
    try std.testing.expect(try attach(5, .{ .addr = 6, .speed = .full, .max_packet = 8 }, &Loop.config));
    try std.testing.expectEqual(0x20 | 15, state(0).rate);
    detach(5);
    Loop.product = .{ 0x03, 4, 1, 0x60 };
    try std.testing.expect(try attach(6, .{ .addr = 7, .speed = .full, .max_packet = 8 }, &Loop.config));
    try std.testing.expectEqual(0x60 | 15, state(0).rate);
}

test "each adapter gets the channel of its place" {
    try Loop.setUp();
    detach(3);
    setPlaces(.{ 0x12, 0 });
    defer setPlaces(@splat(0));
    try std.testing.expectEqual(1, channelFor(0x13).?);
    try std.testing.expect(try attach(3, .{ .addr = 4, .speed = .full, .max_packet = 8, .path = 0x121 }, &Loop.config));
    try std.testing.expect(!state(0).present);
    try std.testing.expect(state(1).present);
    // The other one is kept free for its place.
    try std.testing.expectEqual(null, channelFor(0x13));
    try std.testing.expectEqual(0, channelFor(0x12).?);
}

test "an endpoint that stalls is started again" {
    try Loop.setUp();
    Loop.finish(&Loop.in, .stalled);
    try std.testing.expectEqual(null, Loop.in);
    _ = write(0, 'a');
    Loop.finish(&Loop.out, .failed);
    _ = write(0, 'b');
    look();
    try std.testing.expectEqual(2, Loop.halts);
    Loop.step();
    Loop.step();
    try std.testing.expectEqual('a', read(0).?);
    try std.testing.expectEqual('b', read(0).?);
}
