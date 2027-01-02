//! NXP ISP1760 USB host controller (`USBISP`), the `Host` of `usb_bus.zig`: one
//! control transfer at a time, bulk transfers, and interrupt endpoints that are
//! read all the time.
//! Written from the data sheet (ISP1760_4, 2008; the numbers in brackets are
//! its sections) and application note AN10037.
//!
//! The chip has its own memory. Software puts a transfer descriptor (PTD, [9])
//! there, sets its valid bit, and gets an interrupt when the chip is done.
//! The one root port leads to a hub inside the chip.

const std = @import("std");
const usb = @import("usb_bus.zig");

const Target = usb.Target;
const Error = usb.Error;
const DelayFn = usb.DelayFn;

const REG_USBCMD: usize = 0x020;
const REG_CONFIGFLAG: usize = 0x060;
const REG_PORTSC1: usize = 0x064;
const REG_INT_DONE: usize = 0x140;
const REG_INT_SKIP: usize = 0x144;
const REG_INT_LAST: usize = 0x148;
const REG_ATL_DONE: usize = 0x150;
const REG_ATL_SKIP: usize = 0x154;
const REG_ATL_LAST: usize = 0x158;
const REG_HW_MODE: usize = 0x300;
const REG_CHIP_ID: usize = 0x304;
const REG_SCRATCH: usize = 0x308;
const REG_SW_RESET: usize = 0x30C;
const REG_IRQ: usize = 0x310;
const REG_IRQ_ENABLE: usize = 0x314;
const REG_INT_OR: usize = 0x31C;
const REG_ATL_OR: usize = 0x320;
const REG_BUFFERS: usize = 0x334;
const REG_MEMORY: usize = 0x33C;
const REG_PORT1: usize = 0x374;

const CHIP_ID: u32 = 0x0001_1761;
/// 16-bit bus, one level interrupt, active high.
const MODE: u32 = 1 << 2 | 1 << 0;
const MODE_RESET_PORTS: u32 = 1 << 31;
const CMD_RUN: u32 = 1 << 0;
const CMD_RESET: u32 = 1 << 1;
const CMD_RESERVED: u32 = 0x0008_0000;
const PORT_CONNECTED: u32 = 1 << 0;
const PORT_ENABLED: u32 = 1 << 2;
const PORT_RESET: u32 = 1 << 8;
const PORT_POWER: u32 = 1 << 12;
const IRQ_INT: u32 = 1 << 7;
const IRQ_ATL: u32 = 1 << 8;
const BUFFERS_ATL_INT: u32 = 3;

const INT_PTDS: usize = 0x0800;
const ATL_PTDS: usize = 0x0C00;
const PTD_BYTES: usize = 32;
const SETUP_BUF: usize = 0x1000;
const DATA_BUF: usize = 0x1100;
const REPORT_BUFS: usize = 0x1200;
const REPORT_STRIDE: usize = 64;
const BULK_BUFS: usize = 0x2000;

const DW0_VALID: u32 = 1 << 0;
const DW3_ACTIVE: u32 = 1 << 31;
const DW3_HALTED: u32 = 1 << 30;
const DW3_BABBLE: u32 = 1 << 29;
const DW3_ERROR: u32 = 1 << 28;
const DW3_PING: u32 = 1 << 26;
const DW3_TOGGLE: u32 = 1 << 25;
const DW3_RETRIES: u32 = 3 << 23;
const DW3_NAKS: u32 = 15 << 19;

/// Interrupt endpoints that can be read at the same time.
const REPORT_SLOTS = 4;
/// Bulk transfers at the same time: one for a disk, two for a serial adapter. Their descriptors follow that of the
/// control transfer.
const BULK_SLOTS = 6;
const ATL_CONTROL: u5 = 0;
const ATL_BULK: u5 = 1;

comptime {
    std.debug.assert(DATA_BUF + usb.MAX_CONTROL <= REPORT_BUFS);
    std.debug.assert(REPORT_STRIDE >= usb.MAX_INTERRUPT);
    std.debug.assert(REPORT_BUFS + REPORT_SLOTS * REPORT_STRIDE <= BULK_BUFS);
    std.debug.assert(BULK_BUFS + BULK_SLOTS * usb.MAX_BULK <= 0x1_0000);
}

pub const Ops = struct {
    irq: usb.IrqOps,
    /// Drives the reset pins of the chip and of the hub on the board.
    reset: *const fn (on: bool) void,
    /// Lets the interrupt of the chip through.
    enableInterrupt: *const fn (on: bool) void,
};

pub const host: usb.Host = .{
    .start = start,
    .stop = stop,
    .control = control,
    .openInterrupt = openInterrupt,
    .closeInterrupt = closeInterrupt,
    .openBulk = openBulk,
    .cancelBulk = cancelBulk,
    .closeBulk = closeBulk,
    .startBulk = startBulk,
    .readBulk = readBulk,
    .tick = tick,
};

const Token = enum(u2) { out = 0, in = 1, setup = 2 };
const Stage = enum { idle, setup, data, status, done, stalled, failed };

var base: usize = 0;
var ops: Ops = undefined;

var stage: Stage = .idle;
var ctl_target: Target = .{};
var ctl_in: bool = false;
var ctl_len: u15 = 0;
var ctl_got: u15 = 0;

const Report = struct {
    target: Target = .{},
    endpoint: u4 = 0,
    len: u15 = 0,
    on_data: ?usb.DataFn = null,
};
var reports: [REPORT_SLOTS]Report = @splat(.{});
var int_skip: u32 = 0xFFFF_FFFF;

const BulkSlot = struct { open: bool = false, transfer: ?*usb.Bulk = null };
var bulks: [BULK_SLOTS]BulkSlot = @splat(.{});
var atl_skip: u32 = 0xFFFF_FFFF;

/// Between `start` and `stop`.
var running = false;
/// Descriptors that the chip was done with at the last tick, without an interrupt
/// until then: a bit for each, as in the skip maps.
var atl_waits: u32 = 0;
var int_waits: u32 = 0;
/// To see over JTAG: how many interrupts were missing.
var missing: u32 = 0;

inline fn reg(offset: usize) *volatile u32 {
    return @ptrFromInt(base + offset);
}

/// The chip fetches ahead from the address in the Memory register, and counts
/// it up by itself [7.3.1]. Interrupts are off: the handler reads memory too.
fn readMem(addr: usize, words: []u32) void {
    reg(REG_MEMORY).* = @intCast(addr);
    for (words, 0..) |*w, i| w.* = reg(addr + 4 * i).*;
}

fn readBytes(addr: usize, out: []u8) void {
    reg(REG_MEMORY).* = @intCast(addr);
    var i: usize = 0;
    while (i < out.len) : (i += 4) {
        const word = reg(addr + i).*;
        if (out.len - i >= 4) {
            std.mem.writeInt(u32, out[i..][0..4], word, .little);
        } else for (0..out.len - i) |b| {
            out[i + b] = @truncate(word >> @intCast(8 * b));
        }
    }
}

fn writeBytes(addr: usize, data: []const u8) void {
    var i: usize = 0;
    while (i < data.len) : (i += 4) {
        var word: u32 = 0;
        if (data.len - i >= 4) {
            word = std.mem.readInt(u32, data[i..][0..4], .little);
        } else for (0..data.len - i) |b| {
            word |= @as(u32, data[i + b]) << @intCast(8 * b);
        }
        reg(addr + i).* = word;
    }
}

const Ptd = [6]u32;

/// [9.1], [9.3], [9.4], [9.6]. The type is 0 for control, 2 for bulk, 3 for
/// interrupt.
fn makePtd(t: Target, endpoint: u4, kind: u2, token: Token, len: u15, buf: usize, toggle: bool) Ptd {
    const split = t.speed != .high;
    var p: Ptd = @splat(0);
    p[0] = @as(u32, endpoint & 1) << 31 | @as(u32, t.max_packet) << 18 | @as(u32, len) << 3 | DW0_VALID;
    p[1] = @as(u32, endpoint >> 1) | @as(u32, t.addr) << 3 | @as(u32, @backingInt(token)) << 10 | @as(u32, kind) << 12;
    p[2] = @as(u32, @intCast((buf - 0x400) >> 3)) << 8;
    p[3] = DW3_ACTIVE | DW3_RETRIES | if (toggle) DW3_TOGGLE else 0;
    if (split) {
        p[1] |= 1 << 14 | @as(u32, t.tt_port) << 18 | @as(u32, t.tt_hub) << 25;
        if (t.speed == .low) p[1] |= 2 << 16;
    } else {
        p[0] |= 1 << 29; // one packet in a microframe
    }
    if (kind == 3) {
        p[2] |= 4 << 3; // every 8 ms
        p[4] = 0x01; // (start) in microframe 0
        if (split) p[5] = 0x1C; // complete in 2, 3 or 4
    } else if (!split and kind == 0) {
        // Bulk transfers have no NAK limit: a disk can be busy for long, and
        // the chip would interrupt again and again.
        p[2] |= 15 << 25;
        p[3] |= DW3_NAKS;
    }
    return p;
}

/// The first word has the valid bit, so it goes last.
fn writePtd(addr: usize, p: Ptd) void {
    reg(addr + 24).* = 0;
    reg(addr + 28).* = 0;
    var i: usize = p.len;
    while (i > 0) {
        i -= 1;
        reg(addr + 4 * i).* = p[i];
    }
}

/// Before the bus runs.
pub fn init(base_addr: usize, platform_ops: Ops) void {
    base = base_addr;
    ops = platform_ops;
}

/// From the reset pins to the port that leads to the chip's own hub.
fn start(delay: DelayFn) Error!void {
    stop();
    ops.reset(true);
    delay(2);
    ops.reset(false);
    delay(3);
    stage = .idle;
    reports = @splat(.{});
    int_skip = 0xFFFF_FFFF;
    atl_skip = 0xFFFF_FFFF;
    bulks = @splat(.{});

    // The bus is 32 bits wide until this write.
    reg(REG_HW_MODE).* = MODE & ~@as(u32, 1);
    reg(REG_HW_MODE).* = MODE & ~@as(u32, 1);
    reg(REG_SCRATCH).* = 0xA55A_36C9;
    if (reg(REG_CHIP_ID).* != CHIP_ID or reg(REG_SCRATCH).* != 0xA55A_36C9) return error.NoChip;

    reg(REG_SW_RESET).* = 3;
    delay(2);
    reg(REG_SW_RESET).* = 0;
    delay(2);
    reg(REG_HW_MODE).* = MODE & ~@as(u32, 1);
    reg(REG_HW_MODE).* = MODE & ~@as(u32, 1) | MODE_RESET_PORTS;
    delay(2);
    reg(REG_HW_MODE).* = MODE & ~@as(u32, 1);
    reg(REG_PORT1).* = 0x0080_0018;
    delay(2);
    reg(REG_USBCMD).* = CMD_RESERVED | CMD_RESET;
    delay(2);

    // The memory holds junk after power on.
    var addr: usize = INT_PTDS;
    while (addr < SETUP_BUF) : (addr += 4) reg(addr).* = 0;
    reg(REG_INT_SKIP).* = 0xFFFF_FFFF;
    reg(REG_ATL_SKIP).* = 0xFFFF_FFFF;
    reg(REG_INT_LAST).* = 1 << (REPORT_SLOTS - 1);
    reg(REG_ATL_LAST).* = 1 << (ATL_BULK + BULK_SLOTS - 1);
    _ = reg(REG_INT_DONE).*;
    _ = reg(REG_ATL_DONE).*;

    reg(REG_USBCMD).* = CMD_RESERVED | CMD_RUN;
    reg(REG_CONFIGFLAG).* = 1;
    reg(REG_PORTSC1).* = PORT_POWER;
    var tries: usize = 0;
    while (reg(REG_PORTSC1).* & PORT_CONNECTED == 0) : (tries += 1) {
        if (tries == 25) return error.NoPort;
        delay(1);
    }
    delay(5);
    reg(REG_PORTSC1).* = PORT_POWER | PORT_RESET;
    delay(4);
    reg(REG_PORTSC1).* = PORT_POWER;
    delay(2);
    if (reg(REG_PORTSC1).* & PORT_ENABLED == 0) return error.NoPort;

    reg(REG_BUFFERS).* = BUFFERS_ATL_INT;
    reg(REG_INT_OR).* = 0xFFFF_FFFF;
    reg(REG_ATL_OR).* = 0xFFFF_FFFF;
    reg(REG_IRQ).* = reg(REG_IRQ).*;
    reg(REG_IRQ_ENABLE).* = IRQ_INT | IRQ_ATL;
    reg(REG_HW_MODE).* = MODE;
    running = true;
    ops.enableInterrupt(true);
}

fn stop() void {
    running = false;
    ops.enableInterrupt(false);
}

fn startStage(next: Stage) void {
    stage = next;
    const ptd = switch (next) {
        .setup => makePtd(ctl_target, 0, 0, .setup, 8, SETUP_BUF, false),
        .data => makePtd(ctl_target, 0, 0, if (ctl_in) .in else .out, ctl_len, DATA_BUF, true),
        // The other way round, with nothing in it.
        .status => makePtd(ctl_target, 0, 0, if (ctl_in and ctl_len > 0) .out else .in, 0, DATA_BUF, true),
        else => return,
    };
    writePtd(ATL_PTDS, ptd);
    atlRun(ATL_CONTROL, true);
}

/// Whether the chip looks at this descriptor. Interrupts are off.
fn atlRun(slot: u5, on: bool) void {
    const bit = @as(u32, 1) << slot;
    atl_waits &= ~bit;
    if (on) atl_skip &= ~bit else atl_skip |= bit;
    reg(REG_ATL_SKIP).* = atl_skip;
}

fn control(t: Target, request: [8]u8, data: []u8, delay: DelayFn) Error!usize {
    const irq = ops.irq.disable();
    writeBytes(SETUP_BUF, &request);
    ctl_target = t;
    ctl_in = request[0] & 0x80 != 0;
    ctl_len = @intCast(data.len);
    ctl_got = 0;
    if (!ctl_in) writeBytes(DATA_BUF, data);
    startStage(.setup);
    ops.irq.restore(irq);

    var ticks: usize = 0;
    while (true) : (ticks += 1) {
        delay(1);
        const prev = ops.irq.disable();
        defer ops.irq.restore(prev);
        switch (stage) {
            .done => {
                const got = @min(ctl_got, data.len);
                if (ctl_in) readBytes(DATA_BUF, data[0..got]);
                stage = .idle;
                return got;
            },
            .stalled => return error.Stalled,
            .failed => return error.Failed,
            else => if (ticks == 25) {
                stage = .idle;
                atlRun(ATL_CONTROL, false);
                reg(ATL_PTDS).* = 0;
                return error.TimedOut;
            },
        }
    }
}

fn controlDone() void {
    if (stage != .setup and stage != .data and stage != .status) return;
    var p: [4]u32 = undefined;
    readMem(ATL_PTDS, &p);
    if (p[0] & DW0_VALID != 0) return;
    if (p[3] & DW3_HALTED != 0) {
        stage = .stalled;
    } else if (p[3] & (DW3_BABBLE | DW3_ERROR) != 0) {
        stage = .failed;
    } else if (p[3] & DW3_ACTIVE != 0) {
        // The device was busy too often: go on from here.
        if (ctl_target.speed == .high) p[3] |= DW3_NAKS;
        reg(ATL_PTDS + 12).* = p[3];
        reg(ATL_PTDS).* = p[0] | DW0_VALID;
        return;
    } else switch (stage) {
        .setup => return startStage(if (ctl_len > 0) .data else .status),
        .data => {
            ctl_got = @truncate(p[3]);
            return startStage(.status);
        },
        else => stage = .done,
    }
    atlRun(ATL_CONTROL, false);
}

fn bulkPtd(slot: usize) usize {
    return ATL_PTDS + (ATL_BULK + slot) * PTD_BYTES;
}

fn openBulk(_: []const *const usb.Bulk, _: DelayFn) ?u8 {
    for (&bulks, 0..) |*s, i| if (!s.open) {
        s.* = .{ .open = true };
        return @intCast(i);
    };
    return null;
}

fn cancelBulk(slot: u8) void {
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    bulks[slot].transfer = null;
    atlRun(@intCast(ATL_BULK + slot), false);
    reg(bulkPtd(slot)).* = 0;
}

fn closeBulk(slot: u8) void {
    cancelBulk(slot);
    bulks[slot].open = false;
}

fn startBulk(slot: u8, b: *usb.Bulk, data: []const u8, len: usize) void {
    const buf = BULK_BUFS + slot * @as(usize, usb.MAX_BULK);
    if (!b.in) writeBytes(buf, data);
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    b.len = if (b.in) len else data.len;
    b.state = .busy;
    bulks[slot].transfer = b;
    var ptd = makePtd(b.target, b.endpoint, 2, if (b.in) .in else .out, @intCast(b.len), buf, b.toggle);
    if (b.ping) ptd[3] |= DW3_PING;
    writePtd(bulkPtd(slot), ptd);
    atlRun(@intCast(ATL_BULK + slot), true);
}

fn readBulk(slot: u8, out: []u8) void {
    var at: usize = 0;
    // In pieces, so that interrupts are not off for long.
    while (at < out.len) : (at += 256) {
        const irq = ops.irq.disable();
        defer ops.irq.restore(irq);
        readBytes(BULK_BUFS + slot * @as(usize, usb.MAX_BULK) + at, out[at..@min(at + 256, out.len)]);
    }
}

fn bulkDone(slot: usize) void {
    const b = bulks[slot].transfer orelse return;
    var p: [4]u32 = undefined;
    readMem(bulkPtd(slot), &p);
    if (p[0] & DW0_VALID != 0) return;
    if (p[3] & DW3_HALTED != 0) {
        b.state = .stalled;
    } else if (p[3] & (DW3_BABBLE | DW3_ERROR) != 0) {
        b.state = .failed;
    } else if (p[3] & DW3_ACTIVE != 0) {
        reg(bulkPtd(slot) + 12).* = p[3];
        reg(bulkPtd(slot)).* = p[0] | DW0_VALID;
        return;
    } else {
        b.state = .done;
        b.toggle = p[3] & DW3_TOGGLE != 0;
        b.ping = p[3] & DW3_PING != 0;
    }
    b.len = @min(b.len, @as(u15, @truncate(p[3])));
    bulks[slot].transfer = null;
    atlRun(@intCast(ATL_BULK + slot), false);
    b.on_done();
}

/// `handleInterrupt` hands over what comes.
/// Every endpoint is read every 8 ms.
fn openInterrupt(t: Target, endpoint: u4, _: u8, on_data: usb.DataFn, _: DelayFn) ?u8 {
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    for (&reports, 0..) |*r, i| if (r.on_data == null) {
        r.* = .{ .target = t, .endpoint = endpoint, .len = @min(t.max_packet, usb.MAX_INTERRUPT), .on_data = on_data };
        armReport(i, false);
        int_skip &= ~(@as(u32, 1) << @intCast(i));
        reg(REG_INT_SKIP).* = int_skip;
        return @intCast(i);
    };
    return null;
}

fn armReport(i: usize, toggle: bool) void {
    int_waits &= ~(@as(u32, 1) << @intCast(i));
    const r = &reports[i];
    writePtd(INT_PTDS + i * PTD_BYTES, makePtd(r.target, r.endpoint, 3, .in, r.len, REPORT_BUFS + i * REPORT_STRIDE, toggle));
}

fn closeInterrupt(slot: u8) void {
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    reports[slot].on_data = null;
    int_skip |= @as(u32, 1) << @intCast(slot);
    reg(REG_INT_SKIP).* = int_skip;
    reg(INT_PTDS + @as(usize, slot) * PTD_BYTES).* = 0;
}

fn reportDone(i: usize) void {
    var p: [4]u32 = undefined;
    readMem(INT_PTDS + i * PTD_BYTES, &p);
    const on_data = reports[i].on_data orelse return;
    if (p[0] & DW0_VALID != 0) return;
    // After an error the packet comes again with the same toggle. When the
    // device is gone, its hub says so.
    const bad = p[3] & (DW3_HALTED | DW3_BABBLE | DW3_ERROR | DW3_ACTIVE) != 0;
    const got = @min(@as(u12, @truncate(p[3])), reports[i].len);
    var data: [usb.MAX_INTERRUPT]u8 = undefined;
    if (!bad) readBytes(REPORT_BUFS + i * REPORT_STRIDE, data[0..got]);
    armReport(i, p[3] & DW3_TOGGLE != 0);
    if (!bad and got > 0) on_data(data[0..got]);
}

/// Interrupts are off.
pub fn handleInterrupt() void {
    // What ends while this works may come without another interrupt.
    for (0..4) |_| {
        reg(REG_IRQ).* = reg(REG_IRQ).*;
        if (!takeDone()) return;
    }
}

/// Reading the done maps clears them. True: there was something in them.
fn takeDone() bool {
    const atl = reg(REG_ATL_DONE).*;
    const int = reg(REG_INT_DONE).*;
    finish(atl, int);
    return atl | int != 0;
}

fn finish(atl: u32, int: u32) void {
    if (atl >> ATL_CONTROL & 1 != 0) controlDone();
    for (0..BULK_SLOTS) |i| if (atl >> @intCast(ATL_BULK + i) & 1 != 0) bulkDone(i);
    for (0..REPORT_SLOTS) |i| if (int >> @intCast(i) & 1 != 0) reportDone(i);
}

/// 50 times a second, with interrupts off. The chip sometimes ends a transfer without
/// an interrupt. On a Pano hardly any came after that, until somebody had read the done
/// maps. Without a bit there either, a descriptor has to be found twice, as the chip
/// may just be writing it.
fn tick() void {
    if (!running) return;
    const pending = reg(REG_IRQ).* & (IRQ_ATL | IRQ_INT) != 0;
    if (takeDone() and !pending) countMissing(1);
    const atl = findDone(ATL_PTDS, ~atl_skip, &atl_waits);
    const int = findDone(INT_PTDS, ~int_skip, &int_waits);
    countMissing(@popCount(atl) + @popCount(int));
    finish(atl, int);
}

fn countMissing(n: u32) void {
    const count: *volatile u32 = &missing;
    if (n != 0) count.* += n;
}

/// The descriptors in use that the chip was done with now and at the last tick.
fn findDone(table: usize, used: u32, waits: *u32) u32 {
    var now: u32 = 0;
    var rest = used;
    while (rest != 0) : (rest &= rest - 1) {
        const i: u5 = @intCast(@ctz(rest));
        var first: [1]u32 = undefined;
        readMem(table + i * PTD_BYTES, &first);
        if (first[0] & DW0_VALID == 0) now |= @as(u32, 1) << i;
    }
    const found = now & waits.*;
    waits.* = now & ~found;
    return found;
}

test "transfer descriptors match the application note" {
    // AN10037: SETUP for address 0, high speed.
    const setup = makePtd(.{}, 0, 0, .setup, 8, 0x1000, false);
    try std.testing.expectEqual(@as(u32, 0x2100_0041), setup[0]);
    try std.testing.expectEqual(@as(u32, 0x0000_0800), setup[1]);
    try std.testing.expectEqual(@as(u32, 0x180 << 8 | 15 << 25), setup[2]);
}

test "a low speed keyboard behind the second hub" {
    const p = makePtd(.{ .addr = 3, .speed = .low, .max_packet = 8, .tt_hub = 2, .tt_port = 1 }, 1, 3, .in, 8, 0x1200, true);
    try std.testing.expectEqual(@as(u32, 0x8020_0041), p[0]);
    try std.testing.expectEqual(@as(u32, 2 << 25 | 1 << 18 | 2 << 16 | 1 << 14 | 3 << 12 | 1 << 10 | 3 << 3), p[1]);
    try std.testing.expectEqual(@as(u32, 0x1C0 << 8 | 0x20), p[2]);
    try std.testing.expectEqual(@as(u32, 0x8380_0000), p[3]);
    try std.testing.expectEqual(@as(u32, 0x1C), p[5]);
}

test "a bulk transfer waits as long as the device is busy" {
    const p = makePtd(.{ .addr = 4, .max_packet = 512 }, 2, 2, .out, 512, 0x2000, true);
    try std.testing.expectEqual(@as(u32, 1 << 29 | 512 << 18 | 512 << 3 | 1), p[0]);
    try std.testing.expectEqual(@as(u32, 2 << 12 | 4 << 3 | 1), p[1]);
    try std.testing.expectEqual(@as(u32, 0x380 << 8), p[2]);
    try std.testing.expectEqual(@as(u32, 0x8380_0000), p[3]);
}
