//! USB keyboards (`KBDUSB`) on an ISP1760 host controller, with hubs between.
//! `run` is a process of its own: it looks for devices on the ports of the
//! hubs, because that takes many short waits. The keys come in by interrupt.
//!
//! Numbers of requests, features and descriptors: USB 2.0, chapters 9 and 11;
//! HID 1.11, chapter 7 and appendix B.

const std = @import("std");
const usb = @import("isp1760.zig");
const hid = @import("hid_keys.zig");

const PORT_CONNECTED = 1 << 0;
const PORT_ENABLED = 1 << 1;
const PORT_RESET = 1 << 4;
const PORT_LOW_SPEED = 1 << 9;
const PORT_HIGH_SPEED = 1 << 10;
const FEATURE_RESET = 4;
const FEATURE_POWER = 8;
const FEATURE_C_CONNECTION = 16;
const FEATURE_C_ENABLE = 17;
const FEATURE_C_RESET = 20;

const CLASS_HID = 3;
const CLASS_HUB = 9;
const MAX_DEVICES = 8;
const MAX_PORTS = 7;
/// Attempts to start a device before it is left alone until it is replugged.
const MAX_TRIES = 3;
const LOOK_EVERY = 5; // ticks
const SCAN_EVERY = 5; // looks

const Kind = enum { none, hub, keyboard, other };

/// The address of a device is its place in the table, plus 1.
const Device = struct {
    kind: Kind = .none,
    target: usb.Target = .{},
    parent: u8 = 0,
    port: u8 = 0,
    // Hub
    ports: u8 = 0,
    tries: [MAX_PORTS + 1]u8 = @splat(0),
    // Keyboard
    interface: u8 = 0,
    slot: u8 = 0,
    leds: u8 = 0xFF,
};

pub const Ops = struct {
    irq: usb.IrqOps,
    /// Drives the reset pins of the host controller and the hub.
    reset: *const fn (on: bool) void,
    /// Lets the interrupt of the chip through.
    enableInterrupt: *const fn (on: bool) void,
    /// Characters from the keyboard. Interrupts are off.
    typed: *const fn (bytes: []const u8) void,
};

var ops: Ops = undefined;
var delay: usb.DelayFn = undefined;
var devices: [MAX_DEVICES]Device = @splat(.{});
/// All keyboards type as one.
var keys: hid.Keys = .{};
var buf: [usb.MAX_DATA]u8 = undefined;
/// To see over JTAG why there is no keyboard: how often the chip was started,
/// the last port (hub place * 16 + port) that failed, and the last error.
var trace: extern struct { starts: u32 = 0, port: u32 = 0, err: u32 = 0 } = .{};

fn request(t: usb.Target, kind: u8, req: u8, value: u16, index: u16, data: []u8) usb.Error!usize {
    const len: u16 = @intCast(data.len);
    return usb.control(t, .{
        kind,             req,
        @truncate(value), @truncate(value >> 8),
        @truncate(index), @truncate(index >> 8),
        @truncate(len),   @truncate(len >> 8),
    }, data, delay);
}

/// All of `data`, or it is an error.
fn read(t: usb.Target, kind: u8, req: u8, value: u16, index: u16, data: []u8) usb.Error!void {
    if (try request(t, kind, req, value, index, data) != data.len) return error.Failed;
}

fn setPort(hub: *const Device, port: u8, feature: u16) usb.Error!void {
    _ = try request(hub.target, 0x23, 3, feature, port, &.{});
}

fn clearPort(hub: *const Device, port: u8, feature: u16) usb.Error!void {
    _ = try request(hub.target, 0x23, 1, feature, port, &.{});
}

/// The low half is the state, the high half what has changed.
fn portStatus(hub: *const Device, port: u8) usb.Error!u32 {
    var s: [4]u8 = undefined;
    try read(hub.target, 0xA3, 0, 0, port, &s);
    return std.mem.readInt(u32, &s, .little);
}

/// Gives the device that has just been reset (and so has address 0) a place in
/// the table, and starts it.
fn addDevice(first: usb.Target, parent: u8, port: u8) usb.Error!void {
    const index: u8 = for (devices, 0..) |d, i| {
        if (d.kind == .none) break @intCast(i);
    } else return;
    var t = first;
    t.addr = 0;
    t.max_packet = if (t.speed == .high) 64 else 8;
    try read(t, 0x80, 6, 0x0100, 0, buf[0..8]);
    const max_packet = buf[7];
    if (max_packet < 8 or max_packet > 64) return error.Failed;
    t.max_packet = max_packet;
    const class = buf[4];
    _ = try request(t, 0, 5, index + 1, 0, &.{});
    t.addr = @intCast(index + 1);
    delay(1);

    try read(t, 0x80, 6, 0x0200, 0, buf[0..9]);
    const config = buf[5];
    const total = @min(std.mem.readInt(u16, buf[2..4], .little), buf.len);
    if (total < 9) return error.Failed;
    try read(t, 0x80, 6, 0x0200, 0, buf[0..total]);
    const boot = findKeyboard(buf[0..total]);
    _ = try request(t, 0, 9, config, 0, &.{});

    var dev: Device = .{ .kind = .other, .target = t, .parent = parent, .port = port };
    if (class == CLASS_HUB) {
        try read(t, 0xA0, 6, 0x2900, 0, buf[0..8]);
        dev.kind = .hub;
        dev.ports = @min(buf[2], MAX_PORTS);
        const power_ms = @as(u64, buf[5]) * 2;
        for (1..dev.ports + 1) |p| try setPort(&dev, @intCast(p), FEATURE_POWER);
        delay(power_ms / 20 + 2);
    } else if (boot) |b| {
        dev.interface = b.interface;
        _ = try request(t, 0x21, 0x0B, 0, b.interface, &.{}); // boot protocol
        // Report changes only. Some keyboards don't know this one.
        _ = request(t, 0x21, 0x0A, 0, b.interface, &.{}) catch |err| if (err != error.Stalled) return err;
        var kt = t;
        kt.max_packet = b.max_packet;
        // The boot report has 8 bytes, but a longer packet has to fit too.
        if (usb.startReports(kt, b.endpoint, b.max_packet)) |slot| {
            dev.kind = .keyboard;
            dev.slot = slot;
        }
    }
    devices[index] = dev;
}

const BootKeyboard = struct { interface: u8, endpoint: u4, max_packet: u11 };

fn findKeyboard(config: []const u8) ?BootKeyboard {
    var i: usize = 0;
    var interface: ?u8 = null;
    while (i + 2 <= config.len) {
        const len = config[i];
        if (len < 2 or i + len > config.len) return null;
        const d = config[i..][0..len];
        if (d[1] == 4 and len >= 9) {
            // HID, boot interface, keyboard
            interface = if (d[5] == CLASS_HID and d[6] == 1 and d[7] == 1) d[2] else null;
        } else if (d[1] == 5 and len >= 7 and interface != null) {
            const size = std.mem.readInt(u16, d[4..6], .little) & 0x7FF;
            if (d[2] & 0x80 != 0 and d[3] & 3 == 3 and size >= 3 and size <= usb.MAX_REPORT)
                return .{ .interface = interface.?, .endpoint = @truncate(d[2]), .max_packet = @intCast(size) };
        }
        i += len;
    }
    return null;
}

/// Forgets a device and everything behind it.
fn removeDevice(index: usize) void {
    const dev = devices[index];
    devices[index] = .{};
    if (dev.kind == .keyboard) {
        usb.stopReports(dev.slot);
        const irq = ops.irq.disable();
        keys.down = @splat(0);
        keys.repeat = 0;
        ops.irq.restore(irq);
    }
    if (dev.kind == .hub) removeBehind(index, 0);
}

/// Port 0 stands for all ports.
fn removeBehind(hub: usize, port: u8) void {
    for (devices, 0..) |d, i| {
        if (d.kind != .none and i != 0 and d.parent == hub and (port == 0 or d.port == port)) removeDevice(i);
    }
}

fn hasDevice(hub: usize, port: u8) bool {
    for (devices, 0..) |d, i| {
        if (d.kind != .none and i != 0 and d.parent == hub and d.port == port) return true;
    }
    return false;
}

fn startPort(index: usize, port: u8) usb.Error!void {
    const hub = &devices[index];
    delay(5); // 100 ms for the plug to settle
    try setPort(hub, port, FEATURE_RESET);
    var status: u32 = PORT_RESET;
    for (0..10) |_| {
        delay(1);
        status = try portStatus(hub, port);
        if (status & PORT_RESET == 0) break;
    }
    try clearPort(hub, port, FEATURE_C_RESET);
    if (status & PORT_ENABLED == 0) return error.Failed;
    delay(1);
    var t: usb.Target = .{
        .speed = if (status & PORT_HIGH_SPEED != 0) .high else if (status & PORT_LOW_SPEED != 0) .low else .full,
        .tt_hub = hub.target.tt_hub,
        .tt_port = hub.target.tt_port,
    };
    if (hub.target.speed == .high) {
        t.tt_hub = hub.target.addr;
        t.tt_port = @intCast(port);
    }
    try addDevice(t, @intCast(index), port);
}

fn scanHub(index: usize) usb.Error!void {
    const hub = &devices[index];
    for (1..hub.ports + 1) |p| {
        const port: u8 = @intCast(p);
        const status = try portStatus(hub, port);
        if (status >> 16 & PORT_CONNECTED != 0) {
            try clearPort(hub, port, FEATURE_C_CONNECTION);
            removeBehind(index, port);
            hub.tries[port] = 0;
        }
        if (status >> 16 & PORT_ENABLED != 0) {
            // The hub has switched the port off after an error.
            try clearPort(hub, port, FEATURE_C_ENABLE);
            removeBehind(index, port);
        }
        if (status & PORT_CONNECTED == 0) {
            removeBehind(index, port);
        } else if (!hasDevice(index, port) and hub.tries[port] < MAX_TRIES) {
            hub.tries[port] += 1;
            startPort(index, port) catch |err| {
                trace.port = @as(u32, @intCast(index)) << 4 | port;
                trace.err = @intFromError(err);
            };
        }
    }
}

fn setLeds() void {
    for (&devices) |*d| {
        const want = keys.leds();
        if (d.kind != .keyboard or d.leds == want) continue;
        d.leds = want;
        var data = [1]u8{want};
        _ = request(d.target, 0x21, 9, 0x0200, d.interface, &data) catch {};
    }
}

/// Starts from the reset pins, and returns when the hub in the chip is lost.
fn session(chip_base: usize) usb.Error!void {
    ops.enableInterrupt(false);
    devices = @splat(.{});
    ops.reset(true);
    delay(2);
    ops.reset(false);
    delay(3);
    try usb.start(chip_base, ops.irq, delay);
    ops.enableInterrupt(true);
    try addDevice(.{}, 0, 0);
    if (devices[0].kind != .hub) return error.Failed;
    var look: usize = 0;
    while (true) : (look += 1) {
        if (look % SCAN_EVERY == 0) {
            for (0..MAX_DEVICES) |i| {
                if (devices[i].kind == .hub) scanHub(i) catch |err| if (i == 0) return err;
            }
        }
        setLeds();
        delay(LOOK_EVERY);
    }
}

/// The process. It never returns.
pub fn run(chip_base: usize, platform_ops: Ops, delay_fn: usb.DelayFn) void {
    ops = platform_ops;
    delay = delay_fn;
    while (true) {
        trace.starts += 1;
        session(chip_base) catch |err| {
            trace.port = 0;
            trace.err = @intFromError(err);
        };
        ops.enableInterrupt(false);
        delay(100);
    }
}

fn onReport(slot: u8, data: []const u8) void {
    _ = slot;
    keys.report(data, ops.typed);
}

/// Interrupts are off for both.
pub fn handleInterrupt() void {
    usb.handleInterrupt(onReport);
}

pub fn tick() void {
    keys.tick(ops.typed);
}

test {
    _ = usb;
    _ = hid;
}

test "the keyboard among the interfaces of a device" {
    const config = [_]u8{
        9, 2, 59, 0, 2, 1, 0, 0xA0, 50,
        9, 4,    0,    0, 1, 3, 1,    2,  0, // a mouse
        9, 0x21, 0x11, 1, 0, 1, 0x22, 50, 0,
        7, 5, 0x81, 3, 4, 0, 10, //
        9, 4,    1,    0, 1, 3, 1,    1,  0, // a keyboard
        9, 0x21, 0x11, 1, 0, 1, 0x22, 65, 0,
        7, 5,    0x82, 3, 8, 0, 10,
    };
    try std.testing.expectEqual(BootKeyboard{ .interface = 1, .endpoint = 2, .max_packet = 8 }, findKeyboard(&config).?);
    try std.testing.expectEqual(null, findKeyboard(config[0..34]));
    try std.testing.expectEqual(null, findKeyboard(&.{ 9, 4, 0 }));
}
