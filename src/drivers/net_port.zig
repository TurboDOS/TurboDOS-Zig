//! The network card behind the circuit, when its driver has the interface of
//! `driver_abi.zig`. The driver is linked in, or comes from a file.

const std = @import("std");
pub const abi = @import("driver_abi.zig");

const Card = struct {
    entry: abi.Entry,
    handle: usize,
    irq: u8,
    /// Its bus is USB.
    usb: bool,
    enabled: bool = false,
};

var card: ?Card = null;

/// Offers the device of `packet` to a driver. Returns the driver's answer, 0 when it has
/// taken it. Then the card works as soon as `enable` has been called.
pub fn start(entry: abi.Entry, packet: *abi.Start, usb: bool) i32 {
    const answer = entry(abi.OP_START, 0, packet);
    if (answer != 0) return answer;
    // An interrupt must not see half of it.
    const irqs = packet.kernel.disableInterrupts();
    defer packet.kernel.restoreInterrupts(irqs);
    card = .{
        .entry = entry,
        .handle = packet.handle,
        .irq = if (!usb and packet.irq >= 3 and packet.irq <= 15) @intCast(packet.irq) else 0,
        .usb = usb,
    };
    return 0;
}

pub fn enable() void {
    _ = call(abi.OP_ENABLE, null);
    if (card) |*c| c.enabled = true;
}

pub fn stop() void {
    if (!onUsb()) _ = call(abi.OP_STOP, null);
    card = null;
}

// For a card on USB

/// A transfer has ended. Returns true if a received frame is waiting. Interrupts are off.
pub fn done(packet: *abi.Done) bool {
    return hasReceived(call(abi.OP_DONE, packet));
}

/// In the process of the bus.
pub fn look() void {
    _ = call(abi.OP_LOOK, null);
}

/// It has been pulled out. Interrupts are off.
pub fn gone() void {
    _ = call(abi.OP_GONE, null);
    card = null;
}

pub fn onUsb() bool {
    return if (card) |c| c.usb else false;
}

fn call(op: u32, packet: ?*anyopaque) i32 {
    const c = if (card) |*c| c else return 0;
    return c.entry(op, c.handle, packet);
}

pub fn isAvailable() bool {
    return card != null;
}

/// 0: the firmware has given it none.
pub fn irq() u8 {
    return if (card) |c| c.irq else 0;
}

fn state() abi.NetState {
    var s: abi.NetState = .{};
    _ = call(abi.OP_STATE, &s);
    return s;
}

pub fn macAddress() [6]u8 {
    return state().mac;
}

pub fn linkUp() bool {
    return state().link_up != 0;
}

/// Returns true if a received frame is waiting. Interrupts are off.
pub fn handleInterrupt() bool {
    return !onUsb() and hasReceived(call(abi.OP_INTERRUPT, null));
}

fn hasReceived(events: i32) bool {
    return events > 0 and events & abi.EVENT_RECEIVED != 0;
}

fn isEnabled() bool {
    return if (card) |c| c.enabled else false;
}

/// How many frames `sendFrame` can take now.
pub fn transmitRoom() usize {
    if (!isEnabled()) return 0;
    return @intCast(@max(0, call(abi.OP_ROOM, null)));
}

/// False if there is no room: the link protocol then sends the frame again.
pub fn sendFrame(frame: []const u8) bool {
    if (!isEnabled()) return false;
    var packet: abi.Frame = .{ .data = @constCast(frame.ptr), .len = @intCast(frame.len) };
    return call(abi.OP_SEND, &packet) > 0;
}

pub fn tryReceiveFrame(buf: []u8) ?usize {
    var packet: abi.Frame = .{ .data = buf.ptr, .len = @intCast(buf.len) };
    return if (call(abi.OP_RECEIVE, &packet) > 0) @min(packet.len, buf.len) else null;
}

test "a card works after its driver has taken it, and not after it has stopped" {
    const T = struct {
        fn off() callconv(.c) usize {
            return 0;
        }
        fn back(_: usize) callconv(.c) void {}
        var last: u32 = 99;
        fn entry(op: u32, handle: usize, packet: ?*anyopaque) callconv(.c) i32 {
            last = op;
            if (op != abi.OP_START and handle != 7) return abi.ERR_UNKNOWN;
            switch (op) {
                abi.OP_START => {
                    const p: *abi.Start = @ptrCast(@alignCast(packet.?));
                    if (p.vendor != 0x8086) return abi.ERR_REFUSED;
                    p.handle = 7;
                    p.irq = 11;
                },
                abi.OP_RECEIVE => {
                    const f: *abi.Frame = @ptrCast(@alignCast(packet.?));
                    f.data[0..3].* = "ABC".*;
                    f.len = 3;
                    return 1;
                },
                abi.OP_STATE => {
                    const s: *abi.NetState = @ptrCast(@alignCast(packet.?));
                    s.mac = .{ 2, 0, 0, 0, 0, 5 };
                },
                abi.OP_STOP, abi.OP_ENABLE => {},
                else => return abi.ERR_UNKNOWN, // as an older driver would
            }
            return 0;
        }
    };
    var kernel: abi.Kernel = undefined;
    kernel.disableInterrupts = T.off;
    kernel.restoreInterrupts = T.back;
    var packet: abi.Start = .{ .place = 0, .vendor = 1, .device = 2, .class = 0, .kernel = &kernel };
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(abi.ERR_REFUSED, start(T.entry, &packet, false));
    try std.testing.expect(!isAvailable());
    try std.testing.expect(!sendFrame("x") and tryReceiveFrame(&buf) == null and transmitRoom() == 0);
    packet.vendor = 0x8086;
    try std.testing.expectEqual(@as(i32, 0), start(T.entry, &packet, false));
    enable();
    try std.testing.expectEqual(@as(u8, 11), irq());
    try std.testing.expectEqual(@as(u8, 5), macAddress()[5]);
    try std.testing.expectEqualStrings("ABC", buf[0..tryReceiveFrame(&buf).?]);
    try std.testing.expect(transmitRoom() == 0 and !handleInterrupt() and !sendFrame("x"));
    stop();
    try std.testing.expectEqual(abi.OP_STOP, T.last);
    try std.testing.expect(!isAvailable() and irq() == 0);

    // On USB there is no interrupt, and the bus stops it.
    try std.testing.expectEqual(@as(i32, 0), start(T.entry, &packet, true));
    try std.testing.expect(irq() == 0 and !handleInterrupt());
    look();
    try std.testing.expectEqual(abi.OP_LOOK, T.last);
    gone();
    try std.testing.expectEqual(abi.OP_GONE, T.last);
    try std.testing.expect(!isAvailable());
    try std.testing.expectEqual(@as(i32, 0), start(T.entry, &packet, true));
    stop();
    try std.testing.expectEqual(abi.OP_START, T.last);
}
