//! USB keyboards (`KBDUSB`): a class driver of the bus (`usb_bus.zig`). The
//! keys come in by interrupt.
//!
//! Numbers of requests and descriptors: HID 1.11, chapter 7 and appendix B.

const std = @import("std");
const usb = @import("usb_bus.zig");
const hid = @import("hid_keys.zig");

const CLASS_HID = 3;

const Keyboard = struct {
    target: usb.Target,
    interface: u8,
    pipe: u8,
    leds: u8 = 0xFF,
};

pub const Ops = struct {
    irq: usb.IrqOps,
    /// Characters from the keyboard. Interrupts are off.
    typed: *const fn (bytes: []const u8) void,
};

var ops: Ops = undefined;
/// By the place of the device on the bus.
var keyboards: [usb.MAX_DEVICES]?Keyboard = @splat(null);
/// All keyboards type as one.
var keys: hid.Keys = .{};

pub const driver: usb.Driver = .{ .attach = attach, .detach = detach, .look = setLeds, .tick = tick };

/// Before the bus runs.
pub fn init(platform_ops: Ops) void {
    ops = platform_ops;
}

fn attach(place: u8, t: usb.Target, config: []const u8) usb.Error!bool {
    const b = findKeyboard(config) orelse return false;
    _ = try usb.request(t, 0x21, 0x0B, 0, b.interface, &.{}); // boot protocol
    // Report changes only. Some keyboards don't know this one.
    _ = usb.request(t, 0x21, 0x0A, 0, b.interface, &.{}) catch |err| if (err != error.Stalled) return err;
    var kt = t;
    // The boot report has 8 bytes, but a longer packet has to fit too.
    kt.max_packet = b.max_packet;
    const pipe = usb.openInterrupt(kt, b.endpoint, b.interval, onReport) orelse return false;
    keyboards[place] = .{ .target = t, .interface = b.interface, .pipe = pipe };
    return true;
}

fn detach(place: u8) void {
    const k = keyboards[place] orelse return;
    keyboards[place] = null;
    usb.closeInterrupt(k.pipe);
    const irq = ops.irq.disable();
    keys.down = @splat(0);
    keys.repeat = 0;
    ops.irq.restore(irq);
}

const BootKeyboard = struct { interface: u8, endpoint: u4, max_packet: u11, interval: u8 };

fn findKeyboard(config: []const u8) ?BootKeyboard {
    var interface: ?u8 = null;
    var it: usb.Descriptors = .{ .rest = config };
    while (it.next()) |d| {
        if (d[1] == 4 and d.len >= 9) {
            // HID, boot interface, keyboard
            interface = if (d[5] == CLASS_HID and d[6] == 1 and d[7] == 1) d[2] else null;
        } else if (d[1] == 5 and d.len >= 7 and interface != null) {
            const size = std.mem.readInt(u16, d[4..6], .little) & 0x7FF;
            if (d[2] & 0x80 != 0 and d[3] & 3 == 3 and size >= 3 and size <= usb.MAX_INTERRUPT)
                return .{ .interface = interface.?, .endpoint = @truncate(d[2]), .max_packet = @intCast(size), .interval = d[6] };
        }
    }
    return null;
}

fn setLeds() void {
    for (&keyboards) |*slot| if (slot.*) |*k| {
        const want = keys.leds();
        if (k.leds == want) continue;
        k.leds = want;
        var data = [1]u8{want};
        _ = usb.request(k.target, 0x21, 9, 0x0200, k.interface, &data) catch {};
    };
}

fn onReport(data: []const u8) void {
    keys.report(data, ops.typed);
}

fn tick() void {
    keys.tick(ops.typed);
}

test {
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
    try std.testing.expectEqual(BootKeyboard{ .interface = 1, .endpoint = 2, .max_packet = 8, .interval = 10 }, findKeyboard(&config).?);
    try std.testing.expectEqual(null, findKeyboard(config[0..34]));
    try std.testing.expectEqual(null, findKeyboard(&.{ 9, 4, 0 }));
}
