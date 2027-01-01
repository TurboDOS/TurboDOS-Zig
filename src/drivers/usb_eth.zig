//! USB Ethernet adapters (`CKTUSB`): a class driver of the bus (`usb_bus.zig`),
//! and the network card that the circuit sees. It speaks the protocol that is the
//! same for all makers, CDC-ECM: each bulk transfer is a frame. Many chips have it
//! as their second or third configuration, behind the maker's own, such as the
//! RTL8153 of Realtek and the AX88179A of ASIX. An AX88179 without the A hasn't.
//! Written from the CDC specification 1.2 and its ECM subclass 1.2.
//!
//! One adapter at a time. Another one that is plugged in is left alone.

const std = @import("std");
const usb = @import("usb_bus.zig");

const CLASS_COMM = 2;
const SUBCLASS_ECM = 6;
const CLASS_DATA = 10;
const DESC_CONFIG = 2;
const DESC_STRING = 3;
const DESC_INTERFACE = 4;
const DESC_ENDPOINT = 5;
const DESC_CS_INTERFACE = 0x24;
const FUNCTION_ETHERNET = 0x0F;
const SET_CONFIGURATION = 9;
const SET_INTERFACE = 11;
const SET_PACKET_FILTER = 0x43;
/// Frames to this address, and to all.
const FILTER: u16 = 1 << 2 | 1 << 3;
const NOTIFY_CONNECTION = 0;

const MIN_FRAME = 60;
const MAX_FRAME = 1514;
/// A frame is less than this, so the last packet is a short one.
const TRANSFER = 2048;
const FRAMES = 16;

pub const Ops = struct {
    irq: usb.IrqOps,
    /// A frame has come. Interrupts are off.
    wake: *const fn () void,
    /// A device that the driver has taken, or an Ethernet chip that it can't use.
    found: *const fn (vendor: u16, product: u16, mac: ?[6]u8) void,
};

const Ends = struct {
    /// bConfigurationValue
    config: u8 = 0,
    /// The interface for control, and that for data with its setting.
    control: u8 = 0,
    data: u8 = 0,
    setting: u8 = 0,
    mac_string: u8 = 0,
    in: u4 = 0,
    in_packet: u11 = 0,
    out: u4 = 0,
    out_packet: u11 = 0,
    /// 0: it has none.
    status: u4 = 0,
    status_packet: u11 = 0,
    status_interval: u8 = 0,
};

/// A queue of frames.
const Queue = struct {
    len: [FRAMES]u16 = @splat(0),
    data: [FRAMES][TRANSFER]u8 = undefined,
    first: usize = 0,
    count: usize = 0,

    fn free(q: *Queue) ?usize {
        return if (q.count == FRAMES) null else (q.first + q.count) % FRAMES;
    }
    fn drop(q: *Queue) void {
        q.first = (q.first + 1) % FRAMES;
        q.count -= 1;
    }
};

var ops: Ops = undefined;
/// The device on the bus.
var place: ?u8 = null;
var mac: [6]u8 = @splat(0);
/// What the adapter has told about its cable. Null: nothing yet.
var cable: ?bool = null;
var in: usb.Bulk = undefined;
var out: usb.Bulk = undefined;
var in_slot: u8 = 0;
var out_slot: u8 = 0;
var status_pipe: ?u8 = null;
/// Set after an error, until the process of the bus has cleared it.
var in_broken = false;
var out_broken = false;
var rx: Queue = .{};
var tx: Queue = .{};

pub const driver: usb.Driver = .{ .whole = true, .attach = attach, .detach = detach, .look = look };

/// Before the bus runs.
pub fn init(o: Ops) void {
    ops = o;
}

/// The Ethernet function of a configuration.
fn findEnds(config: []const u8) ?Ends {
    var it: usb.Descriptors = .{ .rest = config };
    var e: Ends = .{};
    var where: enum { other, control, data } = .other;
    while (it.next()) |d| switch (d[1]) {
        DESC_CONFIG => if (d.len >= 9) {
            e.config = d[5];
        },
        DESC_INTERFACE => {
            if (d.len < 9) return null;
            if (e.in != 0 and e.out != 0) break;
            where = .other;
            if (d[5] == CLASS_COMM and d[6] == SUBCLASS_ECM) {
                where = .control;
                e.control = d[2];
            } else if (d[5] == CLASS_DATA and e.mac_string != 0) {
                where = .data;
                e.data = d[2];
                e.setting = d[3];
                e.in = 0;
                e.out = 0;
            }
        },
        DESC_CS_INTERFACE => if (where == .control and d.len >= 13 and d[2] == FUNCTION_ETHERNET) {
            e.mac_string = d[3];
        },
        DESC_ENDPOINT => {
            if (d.len < 7) return null;
            const number: u4 = @truncate(d[2]);
            const packet: u11 = @truncate(std.mem.readInt(u16, d[4..6], .little));
            const is_in = d[2] & 0x80 != 0;
            if (where == .control and d[3] & 3 == 3 and is_in) {
                e.status = number;
                e.status_packet = packet;
                e.status_interval = d[6];
            } else if (where == .data and d[3] & 3 == 2) {
                if (is_in) {
                    e.in = number;
                    e.in_packet = packet;
                } else {
                    e.out = number;
                    e.out_packet = packet;
                }
            }
        },
        else => {},
    };
    if (e.mac_string == 0 or e.in_packet < 8 or e.out_packet < 8 or e.in == 0 or e.out == 0) return null;
    return e;
}

/// The address is a string of 12 hexadecimal digits.
fn readMac(t: usb.Target, string: u8) usb.Error![6]u8 {
    var s: [26]u8 = undefined;
    if (try usb.request(t, 0x80, 6, @as(u16, DESC_STRING) << 8 | string, 0x0409, &s) != s.len) return error.Failed;
    var out_mac: [6]u8 = undefined;
    for (&out_mac, 0..) |*b, i| {
        const hi = std.fmt.charToDigit(s[2 + 4 * i], 16) catch return error.Failed;
        const lo = std.fmt.charToDigit(s[4 + 4 * i], 16) catch return error.Failed;
        b.* = hi << 4 | lo;
    }
    if (out_mac[0] & 1 != 0 or std.mem.allEqual(u8, &out_mac, 0)) return error.Failed;
    return out_mac;
}

/// Chips that are known to be Ethernet, to say so when they can't be used.
pub fn isEthernetMaker(vendor: u16, product: u16) bool {
    return (vendor == 0x0B95) or (vendor == 0x0BDA and product & 0xFFF0 == 0x8150);
}

fn attach(at: u8, t: usb.Target, config: []const u8) usb.Error!bool {
    if (place != null) return false;
    var dev: [18]u8 = undefined;
    if (try usb.request(t, 0x80, 6, 0x0100, 0, &dev) != dev.len) return error.Failed;
    const vendor = std.mem.readInt(u16, dev[8..10], .little);
    const product = std.mem.readInt(u16, dev[10..12], .little);
    const e = findEnds(config) orelse blk: {
        // A device of one kind only would be taken from its driver.
        if (dev[17] < 2) return false;
        var buf: [usb.MAX_CONTROL]u8 = undefined;
        for (1..@min(dev[17], 8)) |i| {
            const value = @as(u16, DESC_CONFIG) << 8 | @as(u16, @intCast(i));
            const got = usb.request(t, 0x80, 6, value, 0, buf[0..9]) catch continue;
            if (got != 9) continue;
            const total = @min(std.mem.readInt(u16, buf[2..4], .little), buf.len);
            if (total < 9 or try usb.request(t, 0x80, 6, value, 0, buf[0..total]) != total) continue;
            const e = findEnds(buf[0..total]) orelse continue;
            _ = try usb.request(t, 0, SET_CONFIGURATION, e.config, 0, &.{});
            usb.delay(5);
            break :blk e;
        }
        if (isEthernetMaker(vendor, product)) ops.found(vendor, product, null);
        return false;
    };
    const address = try readMac(t, e.mac_string);
    _ = try usb.request(t, 0x01, SET_INTERFACE, e.setting, e.data, &.{});
    // Without, a chip sends what it likes. Not all know it.
    _ = usb.request(t, 0x21, SET_PACKET_FILTER, FILTER, e.control, &.{}) catch |err| if (err != error.Stalled) return err;

    in = .{ .target = t, .endpoint = e.in, .in = true, .on_done = inDone };
    in.target.max_packet = e.in_packet;
    out = .{ .target = t, .endpoint = e.out, .in = false, .on_done = outDone };
    out.target.max_packet = e.out_packet;
    in_slot = usb.openBulk(&.{&in}) orelse return false;
    out_slot = usb.openBulk(&.{&out}) orelse {
        usb.host.closeBulk(in_slot);
        return false;
    };
    cable = null;
    if (e.status != 0) {
        var st = t;
        st.max_packet = e.status_packet;
        // Without, nobody tells about the cable.
        status_pipe = usb.openInterrupt(st, e.status, e.status_interval, statusDone);
    }
    {
        const irq = ops.irq.disable();
        defer ops.irq.restore(irq);
        in_broken = false;
        out_broken = false;
        rx.count = 0;
        tx.count = 0;
        mac = address;
        place = at;
        startIn();
    }
    ops.found(vendor, product, address);
    return true;
}

fn detach(at: u8) void {
    if (place != at) return;
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    usb.host.closeBulk(in_slot);
    usb.host.closeBulk(out_slot);
    if (status_pipe) |p| usb.closeInterrupt(p);
    status_pipe = null;
    place = null;
}

/// In the process of the bus: starts the endpoints again after an error.
fn look() void {
    if (place == null) return;
    if (in_broken) {
        usb.clearHalt(in_slot, &in) catch return;
        const irq = ops.irq.disable();
        defer ops.irq.restore(irq);
        in_broken = false;
        startIn();
    }
    if (out_broken) {
        usb.clearHalt(out_slot, &out) catch return;
        const irq = ops.irq.disable();
        defer ops.irq.restore(irq);
        out_broken = false;
        startOut();
    }
}

// Interrupts are off in these.

fn startIn() void {
    if (place == null or in_broken or in.state == .busy or rx.free() == null) return;
    usb.host.startBulk(in_slot, &in, &.{}, TRANSFER);
    if (in.state == .failed) in_broken = true;
}

fn inDone() void {
    if (in.state != .done) {
        in_broken = true;
        return;
    }
    const i = rx.free().?;
    // Nothing: some chips send that when they are idle.
    if (in.len >= 14 and in.len <= MAX_FRAME + 4) {
        usb.host.readBulk(in_slot, rx.data[i][0..in.len]);
        rx.len[i] = @intCast(in.len);
        rx.count += 1;
        ops.wake();
    }
    startIn();
}

fn startOut() void {
    if (place == null or out_broken or out.state == .busy or tx.count == 0) return;
    const i = tx.first;
    usb.host.startBulk(out_slot, &out, tx.data[i][0..tx.len[i]], 0);
    if (out.state == .failed) out_broken = true;
}

fn outDone() void {
    if (out.state != .done) {
        out_broken = true; // and the frame goes again
        return;
    }
    tx.drop();
    startOut();
}

fn statusDone(data: []const u8) void {
    if (data.len >= 8 and data[0] == 0xA1 and data[1] == NOTIFY_CONNECTION) cable = data[2] != 0;
}

// What the circuit uses

pub fn isAttached() bool {
    return place != null;
}

/// All zeros until an adapter has been found. It stays when that is taken out.
pub fn macAddress() [6]u8 {
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    return mac;
}

/// Null: there is no adapter, or it doesn't tell.
pub fn linkUp() ?bool {
    return if (place == null) null else cable;
}

/// How many frames `sendFrame` can take now.
pub fn transmitRoom() usize {
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    return if (place == null) 0 else FRAMES - tx.count;
}

/// Starts sending a frame without its checksum. Returns false if there is no room
/// or no adapter: the link protocol then sends it again.
pub fn sendFrame(frame: []const u8) bool {
    if (frame.len < 14 or frame.len > MAX_FRAME) return false;
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    if (place == null) return false;
    const i = tx.free() orelse return false;
    const buf = &tx.data[i];
    @memcpy(buf[0..frame.len], frame);
    var len = @max(frame.len, MIN_FRAME);
    // The end of a frame is a packet that isn't full, so this needs a byte more.
    if (len % out.target.max_packet == 0) len += 1;
    @memset(buf[frame.len..len], 0);
    tx.len[i] = @intCast(len);
    tx.count += 1;
    startOut();
    return true;
}

/// Takes the oldest received frame. Those larger than `buf` are dropped.
pub fn tryReceiveFrame(buf: []u8) ?usize {
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    while (rx.count > 0) {
        const i = rx.first;
        const len: usize = rx.len[i];
        const fits = len <= buf.len;
        if (fits) @memcpy(buf[0..len], rx.data[i][0..len]);
        rx.drop();
        startIn();
        if (fits) return len;
    }
    return null;
}

// --- Host unit tests ---

const test_config = [_]u8{
    9,  2,    80,   0,    2, 3, 0, 0xA0, 50, // configuration 3
    9,  4,    0,    0,    1, 2, 6, 0,    5,
    5,  0x24, 0,    0x10, 1,
    5,  0x24, 6,    0,    1,
    13, 0x24, 0x0F, 7,    0, 0, 0, 0,    0xEA,
    5,  0,    0,    0,
    7,  5,    0x83, 3,    16, 0, 8,
    9,  4,    1,    0,    0, 10, 0, 0, 4, // no endpoints
    9,  4,    1,    1,    2, 10, 0, 0, 4,
    7,  5,    0x81, 2,    0, 2,  0,
    7,  5,    0x02, 2,    0, 2,  0,
};

/// A chip with the maker's own configuration first, whose input is its output.
const Loop = struct {
    var input: ?*usb.Bulk = null;
    var output: ?*usb.Bulk = null;
    var sent: [TRANSFER]u8 = undefined;
    var sent_len: usize = 0;
    var configured: u8 = 0;
    var setting: u8 = 0;
    var filter: u16 = 0;
    var halts: usize = 0;
    var told: ?[6]u8 = null;
    var wakes: usize = 0;
    var on_status: usb.DataFn = undefined;
    const vendor_config = [_]u8{ 9, 2, 18, 0, 1, 1, 0, 0xA0, 50, 9, 4, 0, 0, 0, 0xFF, 0xFF, 0, 0 };

    fn irqOff() usize {
        return 0;
    }
    fn irqOn(_: usize) void {}
    fn wake() void {
        wakes += 1;
    }
    fn found(_: u16, _: u16, m: ?[6]u8) void {
        told = m;
    }
    fn wait(_: u64) void {}
    fn control(_: usb.Target, s: [8]u8, data: []u8, _: usb.DelayFn) usb.Error!usize {
        if (s[0] == 0x80) {
            const text = "\x1a\x030\x002\x004\x002\x00A\x00c\x000\x000\x000\x000\x000\x001\x00";
            const d: []const u8 = switch (s[3]) {
                1 => &.{ 18, 1, 0, 3, 0, 0, 0, 9, 0xDA, 0x0B, 0x53, 0x81, 0, 0x30, 1, 2, 6, 2 },
                2 => if (s[2] == 0) &vendor_config else &test_config,
                else => text,
            };
            const n = @min(data.len, d.len);
            @memcpy(data[0..n], d[0..n]);
            return n;
        }
        switch (@as(u16, s[0]) << 8 | s[1]) {
            0x0009 => configured = s[2],
            0x010B => setting = s[4] << 4 | s[2],
            0x2143 => filter = s[2],
            0x0201 => halts += 1,
            else => return error.Stalled,
        }
        return 0;
    }
    var slots: u8 = 0;
    fn openBulk(_: []const *const usb.Bulk, _: usb.DelayFn) ?u8 {
        slots += 1;
        return slots - 1;
    }
    fn close(_: u8) void {}
    fn openInterrupt(_: usb.Target, _: u4, _: u8, f: usb.DataFn, _: usb.DelayFn) ?u8 {
        on_status = f;
        return 0;
    }
    fn startBulk(_: u8, b: *usb.Bulk, data: []const u8, len: usize) void {
        b.state = .busy;
        b.len = if (b.in) len else data.len;
        if (b.in) {
            input = b;
        } else {
            output = b;
            @memcpy(sent[0..data.len], data);
            sent_len = data.len;
        }
    }
    fn readBulk(_: u8, buf: []u8) void {
        @memcpy(buf, sent[0..buf.len]);
    }
    fn finish(b: *?*usb.Bulk, how: @TypeOf(input.?.state)) void {
        const x = b.* orelse return;
        b.* = null;
        x.state = how;
        if (x.in) x.len = sent_len;
        x.on_done();
    }
    fn none(_: usb.DelayFn) usb.Error!void {}
    fn nothing() void {}
    const host: usb.Host = .{
        .start = none,
        .stop = nothing,
        .control = control,
        .openInterrupt = openInterrupt,
        .closeInterrupt = close,
        .openBulk = openBulk,
        .cancelBulk = close,
        .closeBulk = close,
        .startBulk = startBulk,
        .readBulk = readBulk,
    };
};

test "the second configuration is used, and frames go out and come in" {
    usb.host = &Loop.host;
    usb.delay = Loop.wait;
    init(.{ .irq = .{ .disable = Loop.irqOff, .restore = Loop.irqOn }, .wake = Loop.wake, .found = Loop.found });
    try std.testing.expect(!sendFrame(&@as([60]u8, @splat(1))));
    try std.testing.expect(try attach(2, .{ .addr = 3, .speed = .high }, &Loop.vendor_config));
    try std.testing.expectEqual(3, Loop.configured);
    try std.testing.expectEqual(0x11, Loop.setting);
    try std.testing.expectEqual(FILTER, Loop.filter);
    try std.testing.expectEqual([6]u8{ 0x02, 0x42, 0xAC, 0, 0, 1 }, Loop.told.?);
    try std.testing.expectEqual(Loop.told.?, macAddress());

    try std.testing.expectEqual(null, linkUp());
    Loop.on_status(&.{ 0xA1, 0, 1, 0, 0, 0, 0, 0 });
    try std.testing.expectEqual(true, linkUp().?);

    var buf: [MAX_FRAME]u8 = undefined;
    try std.testing.expect(sendFrame(&@as([20]u8, @splat(7))));
    try std.testing.expectEqual(MIN_FRAME, Loop.sent_len);
    Loop.finish(&Loop.output, .done);
    Loop.finish(&Loop.input, .done);
    try std.testing.expectEqual(1, Loop.wakes);
    try std.testing.expectEqual(MIN_FRAME, tryReceiveFrame(&buf).?);
    try std.testing.expectEqual(7, buf[19]);
    try std.testing.expectEqual(0, buf[20]);
    try std.testing.expectEqual(null, tryReceiveFrame(&buf));

    // As long as two packets: one byte more.
    try std.testing.expect(sendFrame(&@as([1024]u8, @splat(9))));
    try std.testing.expectEqual(1025, Loop.sent_len);
    Loop.finish(&Loop.output, .failed);
    look();
    try std.testing.expectEqual(1, Loop.halts);
    try std.testing.expect(Loop.output != null); // again
    Loop.finish(&Loop.output, .done);

    // Nobody reads: no more are asked for than there is room.
    for (0..FRAMES) |_| Loop.finish(&Loop.input, .done);
    try std.testing.expectEqual(null, Loop.input);
    for (0..FRAMES) |_| try std.testing.expectEqual(1025, tryReceiveFrame(&buf).?);
    try std.testing.expect(Loop.input != null);

    for (0..FRAMES) |_| try std.testing.expect(sendFrame(&@as([60]u8, @splat(1))));
    try std.testing.expect(!sendFrame(&@as([60]u8, @splat(1))));
    try std.testing.expectEqual(0, transmitRoom());
    try std.testing.expect(!try attach(5, .{ .addr = 6 }, &test_config)); // one is enough
    detach(2);
    try std.testing.expectEqual(null, linkUp());
    try std.testing.expect(!sendFrame(&@as([60]u8, @splat(1))));
}

test "a configuration that is cut off has no Ethernet" {
    for (0..test_config.len) |n| try std.testing.expectEqual(null, findEnds(test_config[0..n]));
    try std.testing.expectEqual(3, findEnds(&test_config).?.config);
    try std.testing.expectEqual(3, findEnds(&test_config).?.status);
}
