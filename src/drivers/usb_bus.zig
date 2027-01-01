//! USB bus (`USBMGR`): finds the devices on the ports of the hubs, gives them
//! addresses, and offers each to the class drivers. It knows neither the host
//! controller chip nor what the devices do: the board hands it a `Host` and a
//! list of `Driver`s.
//!
//! `run` is a process of its own, because finding devices takes many short
//! waits. `attach`, `detach` and `look` of a class driver are called there and
//! may wait with `DELAY#`; interrupt data and `tick` come with interrupts off.
//!
//! Numbers of requests, features and descriptors: USB 2.0, chapters 9 and 11.

const std = @import("std");

const PORT_CONNECTED = 1 << 0;
const PORT_ENABLED = 1 << 1;
const PORT_RESET = 1 << 4;
pub const PORT_LOW_SPEED = 1 << 9;
pub const PORT_HIGH_SPEED = 1 << 10;
/// Only a controller whose root ports are of USB 2 and USB 3 says it, in a bit
/// that a hub doesn't use.
pub const PORT_SUPER_SPEED = 1 << 13;
pub const FEATURE_ENABLE = 1;
pub const FEATURE_RESET = 4;
pub const FEATURE_POWER = 8;
pub const FEATURE_C_CONNECTION = 16;
pub const FEATURE_C_ENABLE = 17;
pub const FEATURE_C_RESET = 20;

const CLASS_HUB = 9;
/// The root of a PC has more than a hub can have.
pub const MAX_PORTS = 31;
const MAX_DRIVERS = 8;
/// Failed attempts to start a device before it is left alone until it is replugged.
const MAX_TRIES = 3;
const LOOK_EVERY = 5; // ticks
const SCAN_EVERY = 5; // looks
/// Failed looks at the hub at the root, one after the other, before everything starts
/// again: then sticks are taken out, and files on them are lost.
const MAX_ROOT_FAILURES = 3;
/// A device that is there at the start may need this many looks at the hubs: it can be
/// slow to appear, or need another attempt.
const FIRST_SCANS = MAX_TRIES;
/// If there are never that many, such as without a controller.
const LONGEST_SEARCH = 10 * 50; // ticks

pub const MAX_DEVICES = 16;
/// The most data of a control transfer, and so of a configuration.
pub const MAX_CONTROL = 256;
/// The most data of a bulk transfer.
pub const MAX_BULK = 8192;
/// The largest packet of an interrupt endpoint.
pub const MAX_INTERRUPT = 64;

pub const Speed = enum { low, full, high, super };

/// How to reach a device. A low or full speed device is reached through the
/// nearest high speed hub: `tt_hub` is its address, `tt_port` the port there.
pub const Target = struct {
    addr: u7 = 0,
    speed: Speed = .high,
    /// Of endpoint 0.
    max_packet: u11 = 64,
    tt_hub: u7 = 0,
    tt_port: u7 = 0,
    /// The ports of the hubs that lead to it, 4 bits each, the last one in the
    /// lowest. It stays the same until somebody plugs it in somewhere else.
    path: u32 = 0,
    /// How many hubs that is, with the one at the root.
    depth: u3 = 0,
};

/// What a controller has to know about a hub. The time is a code of 0 to 3.
pub const HubInfo = struct { ports: u8, think_time: u2 };

pub const Error = error{ NoChip, NoPort, Stalled, Failed, TimedOut };

/// A driver that has to wait does so in a process of its own; this is DELAY#.
pub const DelayFn = *const fn (ticks: u64) void;
/// Turns interrupts off, and back to what they were.
pub const IrqOps = struct {
    disable: *const fn () usize,
    restore: *const fn (state: usize) void,
};
/// Gets what an interrupt endpoint sent. Interrupts are off.
pub const DataFn = *const fn (data: []const u8) void;

/// A transfer on a bulk endpoint. It belongs to the class driver, one for each
/// endpoint, because the toggle and ping state go on from one to the next.
pub const Bulk = struct {
    /// `max_packet` is that of the endpoint.
    target: Target,
    endpoint: u4,
    in: bool,
    toggle: bool = false,
    ping: bool = false,
    state: enum { idle, busy, done, stalled, failed } = .idle,
    /// How much was asked for, and then how much was moved.
    len: usize = 0,
    /// The transfer has ended. Interrupts are off.
    on_done: *const fn () void,
};

/// A host controller. There is one, whose root port leads to a hub.
pub const Host = struct {
    /// Resets everything, up to the root port. Pipes are closed after it.
    start: *const fn (delay: DelayFn) Error!void,
    /// Keeps the controller quiet until the next `start`.
    stop: *const fn () void,
    /// A control transfer with endpoint 0. An IN transfer (`setup[0]` bit 7)
    /// fills `data` and returns how much came.
    control: *const fn (t: Target, setup: [8]u8, data: []u8, delay: DelayFn) Error!usize,
    /// For a controller that gives a device its address itself: it does so here,
    /// and the bus sends no SET_ADDRESS. The device is `addr` from now on.
    openDevice: ?*const fn (t: Target, addr: u7, delay: DelayFn) Error!void = null,
    /// `t.max_packet` has changed, or the device is a hub.
    updateDevice: ?*const fn (t: Target, hub: ?HubInfo, delay: DelayFn) Error!void = null,
    /// The device is gone, and the class drivers have closed everything.
    closeDevice: ?*const fn (addr: u7, delay: DelayFn) void = null,
    /// Reads an interrupt endpoint until the pipe is closed. `t.max_packet` is
    /// that of the endpoint, and `interval` too, as its descriptor has it.
    /// Returns the pipe, or null if there is none left.
    openInterrupt: *const fn (t: Target, endpoint: u4, interval: u8, on_data: DataFn, delay: DelayFn) ?u8,
    closeInterrupt: *const fn (pipe: u8) void,
    /// A place for the transfers of these endpoints, one at a time. Null: all
    /// are in use.
    openBulk: *const fn (ends: []const *const Bulk, delay: DelayFn) ?u8,
    /// Ends the transfer that is under way there, without `on_done`.
    cancelBulk: *const fn (slot: u8) void,
    closeBulk: *const fn (slot: u8) void,
    /// Up to MAX_BULK bytes. An OUT transfer sends `data`; an IN transfer asks
    /// for `len` bytes, which `readBulk` gets when it is done.
    startBulk: *const fn (slot: u8, b: *Bulk, data: []const u8, len: usize) void,
    readBulk: *const fn (slot: u8, out: []u8) void,
    /// The device has got a CLEAR_FEATURE for this endpoint, so the controller
    /// starts it from new too. For one that keeps the toggle itself.
    resetEndpoint: ?*const fn (slot: u8, b: *const Bulk, delay: DelayFn) Error!void = null,
    /// Ten times a second in the process of the bus.
    look: ?*const fn (delay: DelayFn) void = null,
    /// 50 times a second, with interrupts off.
    tick: ?*const fn () void = null,
};

/// A class driver.
pub const Driver = struct {
    /// The driver can choose another configuration, so a device that it takes is
    /// not offered to those after it.
    whole: bool = false,
    /// Is offered only what none of those before it has taken.
    rest: bool = false,
    /// Is offered every device that isn't a hub, once it is configured.
    /// `place` names the device until `detach`; `config` is its configuration
    /// descriptor with all that belongs to it, and is only valid during the
    /// call. Returns false if there is nothing in it for this driver. More
    /// than one driver can take a device that has several interfaces. After an
    /// error, everything about the device is undone and it is tried again.
    attach: *const fn (place: u8, t: Target, config: []const u8) Error!bool,
    /// The device is gone. Only for a device that `attach` returned true for.
    detach: *const fn (place: u8) void,
    /// Ten times a second.
    look: ?*const fn () void = null,
    /// Fifty times a second, by interrupt.
    tick: ?*const fn () void = null,
};

const Device = struct {
    kind: enum { none, hub, function } = .none,
    target: Target = .{},
    parent: u8 = 0,
    port: u8 = 0,
    // Hub
    ports: u8 = 0,
    tries: [MAX_PORTS + 1]u8 = @splat(0),
    // Function: a bit for each driver that took it
    drivers: u8 = 0,
};

pub var host: *const Host = undefined;
var drivers: []const *const Driver = &.{};
pub var delay: DelayFn = undefined;
/// The address of a device is its place in the table, plus 1. The hub at the
/// root has place 0.
var devices: [MAX_DEVICES]Device = @splat(.{});
var buf: [MAX_CONTROL]u8 = undefined;
/// To see over JTAG why a device is missing: how often the chip was started,
/// the last port (hub place * 16 + port) that failed, and the last error.
var trace: extern struct { starts: u32 = 0, port: u32 = 0, err: u32 = 0 } = .{};

fn note(port: u32, err: Error) void {
    // Nothing here reads it.
    const t: *volatile @TypeOf(trace) = &trace;
    t.port = port;
    t.err = @intFromError(err);
}

/// A control transfer. Only in the process of the bus.
pub fn request(t: Target, kind: u8, req: u8, value: u16, index: u16, data: []u8) Error!usize {
    std.debug.assert(data.len <= MAX_CONTROL);
    const len: u16 = @intCast(data.len);
    return host.control(t, .{
        kind,             req,
        @truncate(value), @truncate(value >> 8),
        @truncate(index), @truncate(index >> 8),
        @truncate(len),   @truncate(len >> 8),
    }, data, delay);
}

pub fn openInterrupt(t: Target, endpoint: u4, interval: u8, on_data: DataFn) ?u8 {
    return host.openInterrupt(t, endpoint, interval, on_data, delay);
}

pub fn openBulk(ends: []const *const Bulk) ?u8 {
    return host.openBulk(ends, delay);
}

/// Lets a bulk endpoint go on after an error. Nothing is under way on it.
pub fn clearHalt(slot: u8, b: *Bulk) Error!void {
    _ = try request(b.target, 0x02, 1, 0, (if (b.in) @as(u16, 0x80) else 0) | b.endpoint, &.{});
    if (host.resetEndpoint) |reset| try reset(slot, b, delay);
    b.toggle = false;
    b.ping = false;
}

pub fn closeInterrupt(pipe: u8) void {
    host.closeInterrupt(pipe);
}

/// The descriptors in a configuration, one after the other. It ends before one
/// that isn't complete.
pub const Descriptors = struct {
    rest: []const u8,

    pub fn next(self: *Descriptors) ?[]const u8 {
        if (self.rest.len < 2) return null;
        const len = self.rest[0];
        if (len < 2 or len > self.rest.len) return null;
        defer self.rest = self.rest[len..];
        return self.rest[0..len];
    }
};

/// All of `data`, or it is an error.
fn read(t: Target, kind: u8, req: u8, value: u16, index: u16, data: []u8) Error!void {
    if (try request(t, kind, req, value, index, data) != data.len) return error.Failed;
}

fn setPort(hub: *const Device, port: u8, feature: u16) Error!void {
    _ = try request(hub.target, 0x23, 3, feature, port, &.{});
}

fn clearPort(hub: *const Device, port: u8, feature: u16) Error!void {
    _ = try request(hub.target, 0x23, 1, feature, port, &.{});
}

/// The low half is the state, the high half what has changed.
fn portStatus(hub: *const Device, port: u8) Error!u32 {
    var s: [4]u8 = undefined;
    try read(hub.target, 0xA3, 0, 0, port, &s);
    return std.mem.readInt(u32, &s, .little);
}

/// The size of the packets of endpoint 0, as the device descriptor has it.
fn controlPacket(speed: Speed, code: u8) ?u11 {
    if (speed == .super) return if (code == 9) 512 else null;
    return if (code >= 8 and code <= 64) code else null;
}

/// Gives the device that has just been reset (and so has address 0) a place in
/// the table, and starts it.
fn addDevice(first: Target, parent: u8, port: u8) Error!void {
    const place: u8 = for (devices, 0..) |d, i| {
        if (d.kind == .none) break @intCast(i);
    } else return error.Failed;
    var t = first;
    t.addr = 0;
    const addr: u7 = @intCast(place + 1);
    t.max_packet = switch (t.speed) {
        .super => 512,
        .high => 64,
        else => 8,
    };
    // The hub at the root is part of the controller, or was there at its start.
    const open = if (t.depth > 0) host.openDevice else null;
    if (open) |f| {
        try f(t, addr, delay);
        t.addr = addr;
        delay(1);
    }
    errdefer closeDevice(addr);
    try read(t, 0x80, 6, 0x0100, 0, buf[0..8]);
    const class = buf[4];
    const max_packet = controlPacket(t.speed, buf[7]) orelse return error.Failed;
    if (max_packet != t.max_packet) {
        t.max_packet = max_packet;
        if (open != null) if (host.updateDevice) |f| try f(t, null, delay);
    }
    if (open == null) {
        _ = try request(t, 0, 5, addr, 0, &.{});
        t.addr = addr;
        delay(1);
    }

    try read(t, 0x80, 6, 0x0200, 0, buf[0..9]);
    const config = buf[5];
    const total = @min(std.mem.readInt(u16, buf[2..4], .little), buf.len);
    if (total < 9) return error.Failed;
    try read(t, 0x80, 6, 0x0200, 0, buf[0..total]);
    _ = try request(t, 0, 9, config, 0, &.{});

    var dev: Device = .{ .kind = .function, .target = t, .parent = parent, .port = port };
    if (class == CLASS_HUB) {
        // A hub of USB 3 is two hubs, one for each kind of device.
        const super = t.speed == .super;
        try read(t, 0xA0, 6, if (super) 0x2A00 else 0x2900, 0, buf[0..8]);
        dev.kind = .hub;
        dev.ports = @min(buf[2], MAX_PORTS);
        const power_ms = @as(u64, buf[5]) * 2;
        const think_time: u2 = @truncate(buf[3] >> 5);
        if (host.updateDevice) |f| try f(t, .{ .ports = dev.ports, .think_time = think_time }, delay);
        if (super) _ = try request(t, 0x20, 12, t.depth - 1, 0, &.{}); // SET_HUB_DEPTH
        for (1..dev.ports + 1) |p| try setPort(&dev, @intCast(p), FEATURE_POWER);
        delay(power_ms / 20 + 2);
    } else {
        errdefer detachDrivers(place, dev.drivers);
        for (drivers, 0..) |d, i| {
            if (d.rest and dev.drivers != 0) continue;
            if (!try d.attach(place, t, buf[0..total])) continue;
            dev.drivers |= @as(u8, 1) << @intCast(i);
            if (d.whole) break;
        }
    }
    devices[place] = dev;
}

fn closeDevice(addr: u7) void {
    if (host.closeDevice) |f| f(addr, delay);
}

fn detachDrivers(place: u8, taken: u8) void {
    for (drivers, 0..) |d, i| {
        if (taken >> @intCast(i) & 1 != 0) d.detach(place);
    }
}

/// Forgets a device and everything behind it.
fn removeDevice(place: usize) void {
    const dev = devices[place];
    devices[place] = .{};
    detachDrivers(@intCast(place), dev.drivers);
    if (dev.kind == .hub) removeBehind(place, 0);
    if (dev.kind != .none) closeDevice(@intCast(place + 1));
}

/// Port 0 stands for all ports.
fn removeBehind(hub: usize, port: u8) void {
    for (0..MAX_DEVICES) |i| {
        const d = &devices[i];
        if (d.kind != .none and i != 0 and d.parent == hub and (port == 0 or d.port == port)) removeDevice(i);
    }
}

fn hasDevice(hub: usize, port: u8) bool {
    for (devices, 0..) |d, i| {
        if (d.kind != .none and i != 0 and d.parent == hub and d.port == port) return true;
    }
    return false;
}

fn startPort(place: usize, port: u8) Error!void {
    const hub = &devices[place];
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
    var t: Target = .{
        .speed = if (hub.target.speed == .super or (place == 0 and status & PORT_SUPER_SPEED != 0))
            .super
        else if (status & PORT_HIGH_SPEED != 0) .high else if (status & PORT_LOW_SPEED != 0) .low else .full,
        .tt_hub = hub.target.tt_hub,
        .tt_port = hub.target.tt_port,
        .path = hub.target.path << 4 | port,
        .depth = hub.target.depth +| 1,
    };
    // Five hubs, and the root: USB allows no more.
    if (hub.target.depth > 5) return error.Failed;
    if (hub.target.speed == .high) {
        t.tt_hub = hub.target.addr;
        t.tt_port = @intCast(port);
    }
    try addDevice(t, @intCast(place), port);
}

fn scanHub(place: usize) Error!void {
    const hub = &devices[place];
    for (1..hub.ports + 1) |p| {
        const port: u8 = @intCast(p);
        const status = try portStatus(hub, port);
        if (status >> 16 & PORT_CONNECTED != 0) {
            try clearPort(hub, port, FEATURE_C_CONNECTION);
            removeBehind(place, port);
            hub.tries[port] = 0;
        }
        if (status >> 16 & PORT_ENABLED != 0) {
            // The hub has switched the port off after an error.
            try clearPort(hub, port, FEATURE_C_ENABLE);
            removeBehind(place, port);
        }
        if (status & PORT_CONNECTED == 0) {
            removeBehind(place, port);
        } else if (!hasDevice(place, port) and hub.tries[port] < MAX_TRIES) {
            hub.tries[port] += 1;
            if (startPort(place, port)) {
                // The hub can switch it off again after an error on the wire.
                hub.tries[port] = 0;
            } else |err| {
                note(@as(u32, @intCast(place)) << 4 | port, err);
                // Or it would keep the address that the next device gets.
                clearPort(hub, port, FEATURE_ENABLE) catch {};
            }
        }
    }
}

/// Returns when the hub at the root is lost.
/// Ticks that are left for the search at the start.
var search_left: u32 = LONGEST_SEARCH;

fn session() Error!void {
    try host.start(delay);
    try addDevice(.{}, 0, 0);
    if (devices[0].kind != .hub) return error.Failed;
    var failures: usize = 0;
    var count: usize = 0;
    while (true) : (count += 1) {
        if (count % SCAN_EVERY == 0) {
            for (0..MAX_DEVICES) |i| {
                if (devices[i].kind != .hub) continue;
                if (scanHub(i)) {
                    if (i == 0) failures = 0;
                } else |err| if (i == 0) {
                    note(0, err);
                    failures += 1;
                    if (failures == MAX_ROOT_FAILURES) return err;
                }
            }
            if (count / SCAN_EVERY + 1 == FIRST_SCANS) search_left = 0;
        }
        if (host.look) |look| look(delay);
        for (drivers) |d| if (d.look) |look| look();
        delay(LOOK_EVERY);
    }
}

/// The system has just started: there may be devices that no driver knows of yet.
pub fn isSearching() bool {
    const left: *const volatile u32 = &search_left;
    return left.* > 0;
}

/// Before `run`, with interrupts off: `tick` uses the list too.
pub fn init(controller: *const Host, class_drivers: []const *const Driver, delay_fn: DelayFn) void {
    std.debug.assert(class_drivers.len <= MAX_DRIVERS);
    host = controller;
    drivers = class_drivers;
    delay = delay_fn;
}

/// The process. It never returns.
pub fn run() void {
    while (true) {
        trace.starts += 1;
        session() catch |err| {
            note(0, err);
        };
        host.stop();
        removeDevice(0);
        delay(100);
    }
}

/// From the timer interrupt, also before `init`.
pub fn tick() void {
    search_left -|= 1;
    if (drivers.len > 0) if (host.tick) |f| f();
    for (drivers) |d| if (d.tick) |f| f();
}

// A small bus for the tests: a hub at the root with four ports, and on each a
// device that is or isn't plugged in. Every DELAY# is a step, at which a test
// can change something.
const TestBus = struct {
    const Plug = struct {
        in: bool = false,
        changed: bool = false,
        enabled: bool = false,
        switched_off: bool = false,
        address: u8 = 0,
        config: []const u8 = &keyboard_like,
        resets: usize = 0,
    };
    const keyboard_like = [_]u8{ 9, 2, 25, 0, 1, 1, 0, 0xA0, 50, 9, 4, 0, 0, 1, 3, 1, 1, 0, 7, 5, 0x81, 3, 8, 0, 10 };
    const disk_like = [_]u8{ 9, 2, 25, 0, 1, 1, 0, 0x80, 50, 9, 4, 0, 0, 1, 8, 6, 0x50, 0, 7, 5, 0x81, 2, 64, 0, 0 };

    var plugs: [5]Plug = undefined;
    var hub_address: u8 = 0;
    var lost = false;
    var script: *const fn (step: u64) void = undefined;
    var step: u64 = 0;

    fn reset(s: *const fn (step: u64) void) void {
        plugs = @splat(.{});
        hub_address = 0;
        lost = false;
        script = s;
        step = 0;
        search_left = LONGEST_SEARCH;
        devices = @splat(.{});
        Log.len = 0;
    }

    fn start(_: DelayFn) Error!void {}
    fn stop() void {}

    fn wait(_: u64) void {
        step += 1;
        script(step);
    }

    fn plug(port: usize, in: bool) void {
        plugs[port].in = in;
        plugs[port].changed = true;
        plugs[port].enabled = false;
    }

    /// What a hub does after an error on the wire.
    fn switchOff(port: usize) void {
        plugs[port].enabled = false;
        plugs[port].switched_off = true;
    }

    fn give(data: []u8, bytes: []const u8) usize {
        const n = @min(data.len, bytes.len);
        @memcpy(data[0..n], bytes[0..n]);
        return n;
    }

    fn control(t: Target, s: [8]u8, data: []u8, _: DelayFn) Error!usize {
        if (lost) return error.TimedOut;
        const value = std.mem.readInt(u16, s[2..4], .little);
        const kind = @as(u16, s[0]) << 8 | s[1];
        if (t.addr == hub_address and t.tt_hub == 0) switch (kind) {
            0x8006 => return give(data, if (s[3] == 1) &.{ 18, 1, 0, 2, 9, 0, 1, 64 } else &.{ 9, 2, 9, 0, 1, 1, 0, 0xE0, 1 }),
            0x0005 => {
                hub_address = @intCast(value);
                return 0;
            },
            0x0009 => return 0,
            0xA006 => return give(data, &.{ 9, 0x29, 4, 0, 0, 50, 1, 0, 0xFF }),
            0xA300 => {
                const p = &plugs[s[4]];
                const connected = @intFromBool(p.in);
                return give(data, &.{ @as(u8, connected) | @as(u8, @intFromBool(p.enabled)) << 1, 1, @as(u8, @intFromBool(p.changed)) | @as(u8, @intFromBool(p.switched_off)) << 1, 0 });
            },
            0x2303, 0x2301 => {
                const p = &plugs[s[4]];
                if (kind == 0x2303 and value == FEATURE_RESET) {
                    p.enabled = p.in;
                    p.address = 0;
                    p.resets += 1;
                }
                if (kind == 0x2301 and value == FEATURE_C_CONNECTION) p.changed = false;
                if (kind == 0x2301 and value == FEATURE_C_ENABLE) p.switched_off = false;
                if (kind == 0x2301 and value == FEATURE_ENABLE) p.enabled = false;
                return 0;
            },
            else => return error.Stalled,
        };
        const p = &plugs[t.tt_port];
        if (!p.in or !p.enabled or p.address != t.addr or t.speed != .full) return error.Failed;
        switch (kind) {
            0x8006 => return give(data, if (s[3] == 1) &.{ 18, 1, 0, 2, 0, 0, 0, 8 } else p.config),
            0x0005 => p.address = @intCast(value),
            0x0009 => {},
            else => return error.Stalled,
        }
        return 0;
    }

    fn openPipe(_: Target, _: u4, _: u8, _: DataFn, _: DelayFn) ?u8 {
        return null;
    }
    fn closePipe(_: u8) void {}

    fn noBulk(_: []const *const Bulk, _: DelayFn) ?u8 {
        return null;
    }
    fn startBulk(_: u8, _: *Bulk, _: []const u8, _: usize) void {}
    fn readBulk(_: u8, _: []u8) void {}

    const test_host: Host = .{
        .start = start,
        .stop = stop,
        .control = control,
        .openInterrupt = openPipe,
        .closeInterrupt = closePipe,
        .openBulk = noBulk,
        .cancelBulk = closePipe,
        .closeBulk = closePipe,
        .startBulk = startBulk,
        .readBulk = readBulk,
    };

    /// Until the script takes the hub away.
    fn go(list: []const *const Driver) !void {
        host = &test_host;
        drivers = list;
        delay = wait;
        try std.testing.expectError(error.TimedOut, session());
        removeDevice(0);
        drivers = &.{};
    }
};

/// What the drivers of the tests were asked.
const Log = struct {
    var text: [256]u8 = undefined;
    var len: usize = 0;

    fn add(name: u8, what: u8, place: u8) void {
        const line = [4]u8{ name, what, '0' + place, ' ' };
        @memcpy(text[len..][0..4], &line);
        len += 4;
    }
};

/// Takes devices that have an interface of the class. The name goes in the log.
fn TestDriver(comptime name: u8, comptime class: u8, comptime failure: ?Error) type {
    return struct {
        fn attach(place: u8, _: Target, config: []const u8) Error!bool {
            var it: Descriptors = .{ .rest = config };
            while (it.next()) |d| if (d[1] == 4 and d.len >= 9 and d[5] == class) {
                if (failure) |err| return err;
                Log.add(name, '+', place);
                return true;
            };
            return false;
        }
        fn detach(place: u8) void {
            Log.add(name, '-', place);
        }
        const driver: Driver = .{ .attach = attach, .detach = detach };
    };
}

test "devices go to the driver of their class, also when plugged later" {
    const script = struct {
        fn f(step: u64) void {
            switch (step) {
                1 => {
                    TestBus.plug(1, true);
                    TestBus.plug(3, true);
                    TestBus.plugs[3].config = &TestBus.disk_like;
                },
                200 => TestBus.plug(1, false),
                300 => TestBus.plug(1, true),
                500 => TestBus.lost = true,
                else => {},
            }
        }
    }.f;
    TestBus.reset(script);
    try TestBus.go(&.{ &TestDriver('k', 3, null).driver, &TestDriver('d', 8, null).driver });
    // At the end everything is taken from the drivers.
    try std.testing.expectEqualStrings("k+1 d+2 k-1 k+1 k-1 d-2 ", Log.text[0..Log.len]);
}

test "the search at the start ends, also with a device that comes late" {
    const script = struct {
        fn f(step: u64) void {
            switch (step) {
                // The hub has power now, but the device needs longer.
                2 => std.debug.assert(isSearching()),
                4 => TestBus.plug(1, true),
                100 => {
                    std.debug.assert(!isSearching());
                    std.debug.assert(hasDevice(0, 1));
                    TestBus.lost = true;
                },
                else => {},
            }
        }
    }.f;
    TestBus.reset(script);
    try std.testing.expect(isSearching());
    try TestBus.go(&.{&TestDriver('k', 3, null).driver});
    try std.testing.expectEqualStrings("k+1 k-1 ", Log.text[0..Log.len]);
}

test "a hub at the root that doesn't answer for a moment" {
    const script = struct {
        fn f(step: u64) void {
            if (step == 1) TestBus.plug(2, true);
            TestBus.lost = switch (step) {
                // Less than three looks at it
                100...100 + 2 * SCAN_EVERY => true,
                400...1000 => true,
                else => false,
            };
        }
    }.f;
    TestBus.reset(script);
    try TestBus.go(&.{&TestDriver('k', 3, null).driver});
    try std.testing.expect(TestBus.step > 400);
    try std.testing.expectEqualStrings("k+1 k-1 ", Log.text[0..Log.len]);
}

test "a plug that is out and in again between two looks" {
    const script = struct {
        fn f(step: u64) void {
            if (step == 1 or step == 200) TestBus.plug(2, true);
            if (step == 400) TestBus.lost = true;
        }
    }.f;
    TestBus.reset(script);
    try TestBus.go(&.{&TestDriver('k', 3, null).driver});
    try std.testing.expectEqualStrings("k+1 k-1 k+1 k-1 ", Log.text[0..Log.len]);
}

test "two drivers share a device, and one that nobody takes stays quiet" {
    const both = [_]u8{
        9, 2, 34,   0, 2,  1, 0, 0x80, 50,
        9, 4, 0,    0, 0,  3, 1, 1,    0,
        9, 4, 1,    0, 0,  8, 6, 0x50, 0,
        7, 5, 0x81, 2, 64, 0, 0,
    };
    const script = struct {
        fn f(step: u64) void {
            if (step == 1) {
                TestBus.plug(1, true);
                TestBus.plugs[1].config = &both;
                TestBus.plug(2, true);
                TestBus.plugs[2].config = &.{ 9, 2, 18, 0, 1, 1, 0, 0x80, 50, 9, 4, 0, 0, 0, 1, 1, 0, 0 };
            }
            if (step == 400) TestBus.lost = true;
        }
    }.f;
    TestBus.reset(script);
    // One for what is left gets only a device that nobody has taken.
    var rest = TestDriver('r', 8, null).driver;
    rest.rest = true;
    try TestBus.go(&.{ &TestDriver('k', 3, null).driver, &TestDriver('d', 8, null).driver, &rest });
    try std.testing.expectEqualStrings("k+1 d+1 k-1 d-1 ", Log.text[0..Log.len]);
    TestBus.reset(script);
    rest = TestDriver('r', 1, null).driver;
    rest.rest = true;
    try TestBus.go(&.{ &TestDriver('k', 3, null).driver, &rest });
    try std.testing.expectEqualStrings("k+1 r+2 k-1 r-2 ", Log.text[0..Log.len]);
    try std.testing.expectEqual(@as(usize, 1), TestBus.plugs[2].resets);
}

test "a driver that fails: the others let go, three times" {
    const both = [_]u8{ 9, 2, 27, 0, 2, 1, 0, 0x80, 50, 9, 4, 0, 0, 0, 3, 1, 1, 0, 9, 4, 1, 0, 0, 8, 6, 0x50, 0 };
    const script = struct {
        fn f(step: u64) void {
            if (step == 1) {
                TestBus.plug(1, true);
                TestBus.plugs[1].config = &both;
            }
            if (step == 600) TestBus.lost = true;
        }
    }.f;
    TestBus.reset(script);
    try TestBus.go(&.{ &TestDriver('k', 3, null).driver, &TestDriver('d', 8, error.Stalled).driver });
    try std.testing.expectEqualStrings("k+1 k-1 k+1 k-1 k+1 k-1 ", Log.text[0..Log.len]);
    try std.testing.expectEqual(@as(usize, 3), TestBus.plugs[1].resets);
}

test "a port that the hub switches off now and then starts each time" {
    const script = struct {
        fn f(step: u64) void {
            if (step == 1) TestBus.plug(1, true);
            if (step % 100 == 0 and step <= 500) TestBus.switchOff(1);
            if (step == 700) TestBus.lost = true;
        }
    }.f;
    TestBus.reset(script);
    try TestBus.go(&.{&TestDriver('k', 3, null).driver});
    try std.testing.expectEqualStrings("k+1 k-1 k+1 k-1 k+1 k-1 k+1 k-1 k+1 k-1 k+1 k-1 ", Log.text[0..Log.len]);
}

test "a device that couldn't be started doesn't keep its address" {
    const script = struct {
        fn f(step: u64) void {
            if (step == 1) {
                TestBus.plug(1, true);
                TestBus.plugs[1].config = &TestBus.disk_like;
            }
            if (step == 400) TestBus.plug(2, true);
            if (step == 600) {
                // The place of the first one is free, so this has its address.
                std.debug.assert(TestBus.plugs[2].enabled and TestBus.plugs[2].address == TestBus.plugs[1].address);
                std.debug.assert(!TestBus.plugs[1].enabled);
                TestBus.lost = true;
            }
        }
    }.f;
    TestBus.reset(script);
    try TestBus.go(&.{ &TestDriver('k', 3, null).driver, &TestDriver('d', 8, error.Stalled).driver });
    try std.testing.expectEqualStrings("k+1 k-1 ", Log.text[0..Log.len]);
}

test "descriptors that don't add up" {
    var it: Descriptors = .{ .rest = &.{ 3, 9, 1, 0, 9 } };
    try std.testing.expectEqual(@as(usize, 3), it.next().?.len);
    try std.testing.expectEqual(null, it.next());
    it = .{ .rest = &.{ 2, 9, 9, 4, 0 } };
    try std.testing.expectEqual(@as(usize, 2), it.next().?.len);
    try std.testing.expectEqual(null, it.next());
}
