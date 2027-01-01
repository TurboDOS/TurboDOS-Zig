//! USB Ethernet adapters with the gigabit chips of ASIX: AX88179, AX88179A and AX88178A
//! (`CKTASX.DRV`). An AX88179A can also be used without this driver, by `CKTUSB`, because
//! it has CDC-ECM. An AX88179 without the A has only a way of its own, which is here.
//!
//! ASIX gives the data sheet only to its customers. The registers, their values and the
//! form of the transfers were looked up in FreeBSD's driver axge (Kevin Lo, BSD-2-Clause)
//! and OpenBSD's axen (Yojiro UO, ISC).
//!
//! The chip puts as many received frames into a transfer as fit, and a list of them at its
//! end. A frame to send goes in a transfer of its own, after 8 bytes with its length.
//!
//! It is a driver of the interface in `driver_abi.zig`. It drives one adapter.

const std = @import("std");
pub const env = @import("driver_env.zig");
const abi = env.abi;

const ids = [_]abi.Id{
    .usb(0x0B95, 0x1790), // AX88179 and AX88179A
    .usb(0x0B95, AX88178A),
    .usb(0x050D, 0x0128), // Belkin B2B128
    .usb(0x0DF6, 0x0072), // Sitecom LN-032
    .usb(0x17EF, 0x304B), // Lenovo
    .usb(0x2001, 0x4A00), // D-Link DUB-1312
};
const AX88178A = 0x178A;

pub const info: abi.Info = .{
    .kind = abi.KIND_NETWORK,
    .major = 1,
    .minor = 1,
    .name = "CKTASX  ".*,
    .version = "1.0\x00\x00\x00\x00\x00".*,
    .entry = entry,
    .ids = &ids,
    .id_count = ids.len,
};

// Requests: the value is a register, and the index how many bytes, or of the PHY the
// value is its address and the index its register.
const MAC = 0x01;
const PHY = 0x02;
const FIRMWARE_MODE = 0x08;

const REG_USB_SPEED = 0x02;
const REG_RX_CONTROL = 0x0B;
const REG_ADDRESS = 0x10;
const REG_MEDIUM = 0x22;
const REG_WAKE = 0x24;
const REG_PHY_POWER = 0x26;
const REG_RX_QUEUE = 0x2E;
const REG_CLOCK = 0x33;
const REG_RX_CHECKSUMS = 0x34;
const REG_TX_CHECKSUMS = 0x35;
const REG_PAUSE_HIGH = 0x54;
const REG_PAUSE_LOW = 0x55;

const RX_BROADCAST = 0x0008;
const RX_START = 0x0080;
const RX_DROP_BAD = 0x0100;

const MEDIUM_GIGABIT = 0x0001;
const MEDIUM_FULL = 0x0002;
const MEDIUM_125MHZ = 0x0008;
const MEDIUM_RX_PAUSE = 0x0010;
const MEDIUM_TX_PAUSE = 0x0020;
const MEDIUM_RECEIVE = 0x0100;
const MEDIUM_100 = 0x0200;

const PHY_RESET_OFF = 0x0020;
const CLOCK_ON = 0x03;

const SPEED_HIGH = 0x02;
const SPEED_SUPER = 0x04;

/// The address of the PHY in the chip, and its registers as IEEE 802.3 has them.
const PHY_ADDRESS = 3;
const MII_CONTROL = 0;
const MII_STATUS = 1;
const MII_OFFER = 4;
const MII_PARTNER = 5;
const MII_GIGABIT_OFFER = 9;
const MII_GIGABIT_PARTNER = 10;
const MII_RESET = 0x8000;
const MII_NEGOTIATE = 0x1200;
const MII_LINK = 0x0004;
const MII_DONE = 0x0020;
/// 10 and 100 Mbit/s, half and full duplex, and pause frames.
const OFFER = 0x05E1;
const OFFER_GIGABIT_FULL = 0x0200;
const PARTNER_GIGABIT_FULL = 0x0800;

const HEADER = 8;
const TX_NO_CHECKSUM: u32 = 0x8000_0000;
const RX_BAD: u32 = 0xA000_0000; // wrong checksum, or dropped
const MIN_FRAME = 60;
const MAX_FRAME = 1514;
/// Nothing that the chip collects may be longer. It stops after `COLLECT` KB, and then a
/// frame and the list can still follow.
const RX_SIZE = 8192;
const COLLECT = 5;
const RX_BUFFERS = 4;
const TX_FRAMES = 16;

/// A received transfer, whose frames are taken one by one.
const Received = struct {
    data: [RX_SIZE]u8 = undefined,
    /// Where the list ends, and its next entry.
    list_end: usize = 0,
    entry: usize = 0,
    /// Where the frames end, and the next one.
    frames_end: usize = 0,
    at: usize = 0,

    /// False: there is nothing in it.
    fn open(r: *Received, len: usize) bool {
        if (len < 4 or len > RX_SIZE) return false;
        const count: usize = std.mem.readInt(u16, r.data[len - 4 ..][0..2], .little);
        const list: usize = std.mem.readInt(u16, r.data[len - 2 ..][0..2], .little);
        r.entry = list;
        r.frames_end = list;
        r.at = 0;
        r.list_end = @min(list + 4 * count, len - 4);
        return list < r.list_end;
    }

    fn next(r: *Received) ?[]u8 {
        while (r.entry + 4 <= r.list_end) {
            const status = std.mem.readInt(u32, r.data[r.entry..][0..4], .little);
            r.entry += 4;
            const len: usize = status >> 16 & 0x1FFF;
            if (len == 0) continue; // the newer chip has an empty entry after each
            if (r.at + len > r.frames_end) break;
            const frame = r.data[r.at..][0..len];
            r.at += std.mem.alignForward(usize, len, 8);
            if (status & RX_BAD != 0 or len < 14 or len > MAX_FRAME + 4) continue;
            return frame[0..@min(len, MAX_FRAME)];
        }
        return null;
    }
};

const Queued = struct { len: u32 = 0, data: [HEADER + MAX_FRAME + 6]u8 = undefined };

var active = false;
var place: u32 = 0;
var mac: [6]u8 = @splat(0);
var link_up = false;
var in: u32 = 0;
var out: u32 = 0;
var out_packet: usize = 0;
/// Set after an error, until `look` has cleared it.
var in_broken = false;
var out_broken = false;
var looks: u32 = 0;
/// `rx_count` of them, from `rx_first` on, have frames. The one after them is being
/// filled.
var rx: [RX_BUFFERS]Received = undefined;
var rx_first: usize = 0;
var rx_count: usize = 0;
var tx: [TX_FRAMES]Queued = undefined;
var tx_first: usize = 0;
var tx_count: usize = 0;
var tx_busy = false;

fn entry(op: u32, device: usize, packet: ?*anyopaque) callconv(.c) i32 {
    _ = device;
    switch (op) {
        abi.OP_START => return start(@ptrCast(@alignCast(packet.?))),
        abi.OP_ENABLE => {
            const irqs = env.disableInterrupts();
            defer env.restoreInterrupts(irqs);
            startIn();
        },
        abi.OP_LOOK => look(),
        abi.OP_DONE => return done(@ptrCast(@alignCast(packet.?))),
        abi.OP_GONE => {
            active = false;
            link_up = false;
        },
        abi.OP_SEND => {
            const f: *const abi.Frame = @ptrCast(@alignCast(packet.?));
            return @intFromBool(send(f.data[0..f.len]));
        },
        abi.OP_RECEIVE => return @intFromBool(receive(@ptrCast(@alignCast(packet.?)))),
        abi.OP_ROOM => return if (active) @intCast(TX_FRAMES - tx_count) else 0,
        abi.OP_STATE => {
            const s: *abi.NetState = @ptrCast(@alignCast(packet.?));
            s.link_up = @intFromBool(link_up);
            s.mac = mac;
        },
        abi.OP_STOP, abi.OP_INTERRUPT => {},
        else => return abi.ERR_UNKNOWN,
    }
    return 0;
}

// Requests

const Error = error{Usb};

fn request(kind: u8, req: u8, value: u16, index: u16, data: []u8) Error!usize {
    const len: u16 = @intCast(data.len);
    const setup = [8]u8{
        kind,             req,
        @truncate(value), @truncate(value >> 8),
        @truncate(index), @truncate(index >> 8),
        @truncate(len),   @truncate(len >> 8),
    };
    const got = env.kernel.usb.control(place, &setup, if (len == 0) null else data.ptr);
    return if (got < 0) error.Usb else @intCast(got);
}

fn readBytes(req: u8, value: u16, index: u16, data: []u8) Error!void {
    if (try request(0xC0, req, value, index, data) != data.len) return error.Usb;
}

fn writeBytes(reg: u16, data: []const u8) Error!void {
    var buf: [8]u8 = undefined;
    @memcpy(buf[0..data.len], data);
    _ = try request(0x40, MAC, reg, @intCast(data.len), buf[0..data.len]);
}

fn read8(reg: u16) Error!u8 {
    var b: [1]u8 = undefined;
    try readBytes(MAC, reg, 1, &b);
    return b[0];
}

fn write8(reg: u16, val: u8) Error!void {
    return writeBytes(reg, &.{val});
}

fn write16(reg: u16, val: u16) Error!void {
    return writeBytes(reg, &.{ @truncate(val), @truncate(val >> 8) });
}

fn readPhy(reg: u16) Error!u16 {
    var b: [2]u8 = undefined;
    try readBytes(PHY, PHY_ADDRESS, reg, &b);
    return std.mem.readInt(u16, &b, .little);
}

fn writePhy(reg: u16, val: u16) Error!void {
    var b = [2]u8{ @truncate(val), @truncate(val >> 8) };
    _ = try request(0x40, PHY, PHY_ADDRESS, reg, &b);
}

// Start

const Ends = struct { in: u8 = 0, in_packet: u16 = 0, out: u8 = 0, out_packet: u16 = 0 };

/// The bulk endpoints of the chip's own interface, the first one.
fn findEnds(config: []const u8) ?Ends {
    var e: Ends = .{};
    var rest = config;
    var right = false;
    while (rest.len >= 2 and rest[0] >= 2 and rest[0] <= rest.len) : (rest = rest[rest[0]..]) {
        const d = rest[0..rest[0]];
        if (d[1] == 4 and d.len >= 9) {
            right = d[2] == 0 and d[3] == 0 and d[5] == 0xFF;
        } else if (d[1] == 5 and d.len >= 7 and right and d[3] & 3 == 2) {
            const packet = std.mem.readInt(u16, d[4..6], .little) & 0x7FF;
            if (d[2] & 0x80 != 0) {
                e.in = d[2];
                e.in_packet = packet;
            } else {
                e.out = d[2];
                e.out_packet = packet;
            }
        }
    }
    return if (e.in_packet == 0 or e.out_packet == 0) null else e;
}

fn start(p: *abi.Start) i32 {
    env.kernel = p.kernel;
    if (active) return abi.ERR_REFUSED;
    place = p.place;
    return setUp(p) catch {
        env.message("the adapter doesn't answer", .{});
        return abi.ERR_DEVICE;
    };
}

fn setUp(p: *abi.Start) Error!i32 {
    var device: [18]u8 = undefined;
    if (try request(0x80, 6, 0x0100, 0, &device) != device.len) return error.Usb;
    const has_newer_chip = p.device != AX88178A and std.mem.readInt(u16, device[12..14], .little) >= 0x0200;
    var config: [256]u8 = undefined;
    const config_len = try request(0x80, 6, 0x0200, 0, &config);
    const ends = findEnds(config[0..config_len]) orelse return abi.ERR_REFUSED;

    // The PHY off and on, and the clocks.
    try write16(REG_PHY_POWER, 0);
    try write16(REG_PHY_POWER, PHY_RESET_OFF);
    env.delayUs(250_000);
    try write8(REG_CLOCK, CLOCK_ON);
    env.delayUs(100_000);
    // Transfers as the older chip has them.
    if (has_newer_chip) {
        var zero = [1]u8{0};
        _ = try request(0x40, FIRMWARE_MODE, 0, 1, &zero);
    }

    try readBytes(MAC, REG_ADDRESS, mac.len, &mac);
    if (mac[0] & 1 != 0 or std.mem.allEqual(u8, &mac, 0)) {
        env.message("the adapter has no valid address", .{});
        return abi.ERR_DEVICE;
    }
    try writeBytes(REG_ADDRESS, &mac);
    try write8(REG_PAUSE_LOW, 0x34);
    try write8(REG_PAUSE_HIGH, 0x52);
    try write8(REG_TX_CHECKSUMS, 0);
    try write8(REG_RX_CHECKSUMS, 0);
    try write8(REG_WAKE, 0);
    try setMedium(.{ .megabits = 1000, .full = true, .pause = true });
    try write16(REG_RX_CONTROL, RX_DROP_BAD | RX_START | RX_BROADCAST);

    try writePhy(MII_CONTROL, MII_RESET);
    for (0..10) |_| {
        env.delayUs(50_000);
        if (try readPhy(MII_CONTROL) & MII_RESET == 0) break;
    }
    try writePhy(MII_OFFER, OFFER);
    try writePhy(MII_GIGABIT_OFFER, OFFER_GIGABIT_FULL);
    try writePhy(MII_CONTROL, MII_NEGOTIATE);

    const usb = env.kernel.usb;
    const in_pipe = usb.openPipe(place, ends.in, ends.in_packet);
    const out_pipe = usb.openPipe(place, ends.out, ends.out_packet);
    if (in_pipe < 0 or out_pipe < 0) return error.Usb;
    in = @intCast(in_pipe);
    out = @intCast(out_pipe);
    out_packet = ends.out_packet;
    link_up = false;
    in_broken = false;
    out_broken = false;
    rx_first = 0;
    rx_count = 0;
    tx_first = 0;
    tx_count = 0;
    tx_busy = false;
    looks = 0;
    // So that the message can say it. It takes a switch some seconds.
    for (0..40) |_| {
        try lookAtLink();
        if (link_up) break;
        env.delayUs(100_000);
    }
    active = true;
    abi.fillText(&p.model, if (p.device == AX88178A) "ASIX AX88178A" else if (has_newer_chip) "ASIX AX88179A" else "ASIX AX88179");
    return 0;
}

// The link

const Medium = struct { megabits: u16, full: bool, pause: bool };

/// What both sides can do, from the registers of the PHY.
fn mediumOf(partner: u16, gigabit_partner: u16) Medium {
    const pause = partner & 0x0400 != 0;
    if (gigabit_partner & PARTNER_GIGABIT_FULL != 0) return .{ .megabits = 1000, .full = true, .pause = pause };
    if (partner & 0x0100 != 0) return .{ .megabits = 100, .full = true, .pause = pause };
    if (partner & 0x0080 != 0) return .{ .megabits = 100, .full = false, .pause = false };
    return .{ .megabits = 10, .full = partner & 0x0040 != 0, .pause = pause and partner & 0x0040 != 0 };
}

fn setMedium(m: Medium) Error!void {
    const speed = try read8(REG_USB_SPEED);
    // How long the chip collects frames: control, time (2), KB, gap.
    var queue: [5]u8 = if (speed & (SPEED_SUPER | SPEED_HIGH) == 0 or m.megabits == 10)
        .{ 7, 0xCC, 0x4C, 0x18, 0x08 }
    else if (m.megabits == 100)
        .{ 7, 0xAE, 0x07, 0x18, 0xFF }
    else if (speed & SPEED_SUPER != 0)
        .{ 7, 0x4F, 0x00, 0x12, 0xFF }
    else
        .{ 7, 0x20, 0x03, 0x16, 0xFF };
    queue[3] = COLLECT;
    try writeBytes(REG_RX_QUEUE, &queue);
    var mode: u16 = MEDIUM_RECEIVE;
    if (m.megabits == 1000) mode |= MEDIUM_GIGABIT | MEDIUM_125MHZ;
    if (m.megabits == 100) mode |= MEDIUM_100;
    if (m.full) mode |= MEDIUM_FULL;
    if (m.pause) mode |= MEDIUM_RX_PAUSE | MEDIUM_TX_PAUSE;
    try write16(REG_MEDIUM, mode);
}

fn lookAtLink() Error!void {
    // The first answer is from the past, if there was no link for a moment.
    _ = try readPhy(MII_STATUS);
    const status = try readPhy(MII_STATUS);
    const up = status & (MII_LINK | MII_DONE) == MII_LINK | MII_DONE;
    if (up and !link_up) try setMedium(mediumOf(try readPhy(MII_PARTNER), try readPhy(MII_GIGABIT_PARTNER)));
    link_up = up;
}

/// Ten times a second.
fn look() void {
    if (!active) return;
    looks +%= 1;
    if (looks % @as(u32, if (link_up) 10 else 3) == 0) lookAtLink() catch {};
    if (in_broken and env.kernel.usb.clearPipe(in) == 0) {
        const irqs = env.disableInterrupts();
        defer env.restoreInterrupts(irqs);
        in_broken = false;
        startIn();
    }
    if (out_broken and env.kernel.usb.clearPipe(out) == 0) {
        const irqs = env.disableInterrupts();
        defer env.restoreInterrupts(irqs);
        out_broken = false;
        startOut();
    }
}

// Frames. Interrupts are off in these.

fn startIn() void {
    if (!active or in_broken or rx_count == RX_BUFFERS) return;
    const r = &rx[(rx_first + rx_count) % RX_BUFFERS];
    if (env.kernel.usb.startPipe(in, &r.data, RX_SIZE) < 0) in_broken = true;
}

fn startOut() void {
    if (!active or out_broken or tx_busy or tx_count == 0) return;
    const q = &tx[tx_first];
    if (env.kernel.usb.startPipe(out, &q.data, q.len) < 0) out_broken = true else tx_busy = true;
}

fn done(d: *const abi.Done) i32 {
    if (!active) return 0;
    if (d.pipe == out) {
        tx_busy = false;
        if (d.result < 0) {
            out_broken = true; // and the frame goes again
            return 0;
        }
        tx_first = (tx_first + 1) % TX_FRAMES;
        tx_count -= 1;
        startOut();
        return 0;
    }
    if (d.pipe != in) return 0;
    if (d.result < 0) {
        in_broken = true;
        return 0;
    }
    const has_frames = rx[(rx_first + rx_count) % RX_BUFFERS].open(@intCast(d.result));
    if (has_frames) rx_count += 1;
    startIn();
    return if (has_frames) abi.EVENT_RECEIVED else 0;
}

fn send(frame: []const u8) bool {
    if (frame.len < 14 or frame.len > MAX_FRAME) return false;
    const irqs = env.disableInterrupts();
    defer env.restoreInterrupts(irqs);
    if (!active or tx_count == TX_FRAMES) return false;
    const q = &tx[(tx_first + tx_count) % TX_FRAMES];
    var len = @max(frame.len, MIN_FRAME);
    // The end of a transfer is a packet that isn't full, so this needs a byte more.
    if ((HEADER + len) % out_packet == 0) len += 1;
    std.mem.writeInt(u32, q.data[0..4], @as(u32, @intCast(len)) | TX_NO_CHECKSUM, .little);
    std.mem.writeInt(u32, q.data[4..8], 0, .little);
    @memcpy(q.data[HEADER..][0..frame.len], frame);
    @memset(q.data[HEADER + frame.len .. HEADER + len], 0);
    q.len = @intCast(HEADER + len);
    tx_count += 1;
    startOut();
    return true;
}

fn receive(f: *abi.Frame) bool {
    const irqs = env.disableInterrupts();
    defer env.restoreInterrupts(irqs);
    while (active and rx_count > 0) {
        while (rx[rx_first].next()) |frame| {
            if (frame.len > f.len) continue;
            @memcpy(f.data[0..frame.len], frame);
            f.len = @intCast(frame.len);
            return true;
        }
        // All taken, so the chip can have the buffer again.
        const was_full = rx_count == RX_BUFFERS;
        rx_first = (rx_first + 1) % RX_BUFFERS;
        rx_count -= 1;
        if (was_full) startIn();
    }
    return false;
}

// --- Host unit tests ---

fn makeTransfer(r: *Received, frames: []const []const u8, flags: u32, has_empty: bool) usize {
    var at: usize = 0;
    for (frames) |f| {
        @memcpy(r.data[at..][0..f.len], f);
        at += std.mem.alignForward(usize, f.len, 8);
    }
    const list = at;
    var n: u16 = 0;
    for (frames) |f| {
        std.mem.writeInt(u32, r.data[at..][0..4], @as(u32, @intCast(f.len)) << 16 | flags, .little);
        at += 4;
        n += 1;
        if (has_empty) {
            @memset(r.data[at..][0..4], 0);
            at += 4;
            n += 1;
        }
    }
    std.mem.writeInt(u16, r.data[at..][0..2], n, .little);
    std.mem.writeInt(u16, r.data[at + 2 ..][0..2], @intCast(list), .little);
    return at + 4;
}

test "the frames of a transfer" {
    const a: [61]u8 = @splat('a');
    const b: [1514]u8 = @splat('b');
    const c: [64]u8 = @splat('c');
    var r: Received = .{};
    for ([_]bool{ false, true }) |has_empty| {
        try std.testing.expect(r.open(makeTransfer(&r, &.{ &a, &b, &c }, 0x800, has_empty)));
        try std.testing.expectEqualStrings(&a, r.next().?);
        try std.testing.expectEqualStrings(&b, r.next().?);
        try std.testing.expectEqualStrings(&c, r.next().?);
        try std.testing.expectEqual(null, r.next());
    }
    try std.testing.expect(r.open(makeTransfer(&r, &.{ &a, &c }, 0x2000_0000, false)));
    try std.testing.expectEqual(null, r.next());
    try std.testing.expect(!r.open(makeTransfer(&r, &.{}, 0, false)));
}

test "a transfer with any content stays in its buffer" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var r: Received = .{};
    for (0..20000) |_| {
        const len = random.intRangeAtMost(usize, 0, 300);
        random.bytes(r.data[0..len]);
        if (random.boolean() and len >= 4) r.data[len - 1] = 0; // a list that is inside
        if (!r.open(len)) continue;
        while (r.next()) |f| {
            const from = @intFromPtr(f.ptr) - @intFromPtr(&r.data);
            try std.testing.expect(from + f.len <= len);
        }
    }
    try std.testing.expect(!r.open(RX_SIZE + 1) and !r.open(3) and !r.open(0));
}

test "the medium that both sides can do" {
    try std.testing.expectEqual(Medium{ .megabits = 1000, .full = true, .pause = true }, mediumOf(0x45E1, 0x0800));
    try std.testing.expectEqual(Medium{ .megabits = 100, .full = true, .pause = false }, mediumOf(0x41E1, 0));
    try std.testing.expectEqual(Medium{ .megabits = 100, .full = false, .pause = false }, mediumOf(0x0481, 0));
    try std.testing.expectEqual(Medium{ .megabits = 10, .full = false, .pause = false }, mediumOf(0x0021, 0));
}

test "the endpoints of the chip's own interface" {
    const config = [_]u8{
        9,    2, 39,   0, 1, 1,    0,    0xA0, 62,
        9,    4, 0,    0, 3, 0xFF, 0xFF, 0,    4,
        7,    5, 0x81, 3, 8, 0,    11,   7,    5,
        0x82, 2, 0,    2, 0, 7,    5,    0x03, 2,
        0,    2, 0,
    };
    const e = findEnds(&config).?;
    try std.testing.expect(e.in == 0x82 and e.out == 3 and e.in_packet == 512 and e.out_packet == 512);
    for (0..config.len) |n| try std.testing.expectEqual(null, findEnds(config[0..n]));
}
