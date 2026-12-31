//! NXP ISP1760 USB host controller, as far as a keyboard needs it: one control
//! transfer at a time, and interrupt endpoints that are read all the time.
//! Written from the data sheet (ISP1760_4, 2008; the numbers in brackets are
//! its sections) and application note AN10037.
//!
//! The chip has its own memory. Software puts a transfer descriptor (PTD, [9])
//! there, sets its valid bit, and gets an interrupt when the chip is done.
//! The one root port leads to a hub inside the chip.

const std = @import("std");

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

const DW0_VALID: u32 = 1 << 0;
const DW3_ACTIVE: u32 = 1 << 31;
const DW3_HALTED: u32 = 1 << 30;
const DW3_BABBLE: u32 = 1 << 29;
const DW3_ERROR: u32 = 1 << 28;
const DW3_TOGGLE: u32 = 1 << 25;
const DW3_RETRIES: u32 = 3 << 23;
const DW3_NAKS: u32 = 15 << 19;

pub const MAX_DATA = 256;
/// Interrupt endpoints that can be read at the same time.
pub const REPORT_SLOTS = 4;
pub const MAX_REPORT = 64;

pub const Speed = enum { low, full, high };

/// A device on the bus. A low or full speed device is reached through the
/// nearest high speed hub: `tt_hub` is its address, `tt_port` the port there.
pub const Target = struct {
    addr: u7 = 0,
    speed: Speed = .high,
    max_packet: u11 = 64,
    tt_hub: u7 = 0,
    tt_port: u7 = 0,
};

pub const Error = error{ NoChip, NoPort, Stalled, Failed, TimedOut };

/// A driver that has to wait does so in a process of its own; this is DELAY#.
pub const DelayFn = *const fn (ticks: u64) void;
/// Turns interrupts off, and back to what they were.
pub const IrqOps = struct {
    disable: *const fn () usize,
    restore: *const fn (state: usize) void,
};

const Token = enum(u2) { out = 0, in = 1, setup = 2 };
const Stage = enum { idle, setup, data, status, done, stalled, failed };

var base: usize = 0;
var irq_ops: IrqOps = undefined;

var stage: Stage = .idle;
var ctl_target: Target = .{};
var ctl_in: bool = false;
var ctl_len: u15 = 0;
var ctl_got: u15 = 0;

const Report = struct {
    target: Target = .{},
    endpoint: u4 = 0,
    len: u15 = 0,
    on: bool = false,
};
var reports: [REPORT_SLOTS]Report = @splat(.{});
var int_skip: u32 = 0xFFFF_FFFF;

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
        for (0..@min(4, out.len - i)) |b| out[i + b] = @truncate(word >> @intCast(8 * b));
    }
}

fn writeBytes(addr: usize, data: []const u8) void {
    var i: usize = 0;
    while (i < data.len) : (i += 4) {
        var word: u32 = 0;
        for (0..@min(4, data.len - i)) |b| word |= @as(u32, data[i + b]) << @intCast(8 * b);
        reg(addr + i).* = word;
    }
}

const Ptd = [6]u32;

/// [9.1], [9.3], [9.4], [9.6]. The type is 0 for control, 3 for interrupt.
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
    } else if (!split) {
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

/// Starts the chip and the port to its own hub, after a reset by its pin.
pub fn start(base_addr: usize, ops: IrqOps, delay: DelayFn) Error!void {
    base = base_addr;
    irq_ops = ops;
    stage = .idle;
    reports = @splat(.{});
    int_skip = 0xFFFF_FFFF;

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
    reg(REG_ATL_LAST).* = 1;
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
    reg(REG_ATL_SKIP).* = 0xFFFF_FFFE;
}

/// A control transfer with endpoint 0. An IN transfer (`request[0]` bit 7)
/// fills `data` and returns how much came.
pub fn control(t: Target, request: [8]u8, data: []u8, delay: DelayFn) Error!usize {
    const irq = irq_ops.disable();
    writeBytes(SETUP_BUF, &request);
    ctl_target = t;
    ctl_in = request[0] & 0x80 != 0;
    ctl_len = @intCast(data.len);
    ctl_got = 0;
    if (!ctl_in) writeBytes(DATA_BUF, data);
    startStage(.setup);
    irq_ops.restore(irq);

    var ticks: usize = 0;
    while (true) : (ticks += 1) {
        delay(1);
        const prev = irq_ops.disable();
        defer irq_ops.restore(prev);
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
                reg(REG_ATL_SKIP).* = 0xFFFF_FFFF;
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
    reg(REG_ATL_SKIP).* = 0xFFFF_FFFF;
}

/// Reads an interrupt endpoint until `stopReports`: `handleInterrupt` hands
/// over what comes. Returns the slot, or null if all are in use.
pub fn startReports(t: Target, endpoint: u4, len: usize) ?u8 {
    const irq = irq_ops.disable();
    defer irq_ops.restore(irq);
    for (&reports, 0..) |*r, i| if (!r.on) {
        r.* = .{ .target = t, .endpoint = endpoint, .len = @intCast(@min(len, MAX_REPORT)), .on = true };
        armReport(i, false);
        int_skip &= ~(@as(u32, 1) << @intCast(i));
        reg(REG_INT_SKIP).* = int_skip;
        return @intCast(i);
    };
    return null;
}

fn armReport(i: usize, toggle: bool) void {
    const r = &reports[i];
    writePtd(INT_PTDS + i * PTD_BYTES, makePtd(r.target, r.endpoint, 3, .in, r.len, REPORT_BUFS + i * REPORT_STRIDE, toggle));
}

pub fn stopReports(slot: u8) void {
    const irq = irq_ops.disable();
    defer irq_ops.restore(irq);
    reports[slot].on = false;
    int_skip |= @as(u32, 1) << @intCast(slot);
    reg(REG_INT_SKIP).* = int_skip;
    reg(INT_PTDS + @as(usize, slot) * PTD_BYTES).* = 0;
}

fn reportDone(i: usize, on_report: *const fn (slot: u8, data: []const u8) void) void {
    var p: [4]u32 = undefined;
    readMem(INT_PTDS + i * PTD_BYTES, &p);
    if (!reports[i].on or p[0] & DW0_VALID != 0) return;
    // After an error the packet comes again with the same toggle. When the
    // device is gone, its hub says so.
    const bad = p[3] & (DW3_HALTED | DW3_BABBLE | DW3_ERROR | DW3_ACTIVE) != 0;
    const got = @min(@as(u12, @truncate(p[3])), reports[i].len);
    var data: [MAX_REPORT]u8 = undefined;
    if (!bad) readBytes(REPORT_BUFS + i * REPORT_STRIDE, data[0..got]);
    armReport(i, p[3] & DW3_TOGGLE != 0);
    if (!bad and got > 0) on_report(@intCast(i), data[0..got]);
}

pub fn handleInterrupt(on_report: *const fn (slot: u8, data: []const u8) void) void {
    const causes = reg(REG_IRQ).*;
    reg(REG_IRQ).* = causes;
    if (causes & IRQ_ATL != 0 and reg(REG_ATL_DONE).* & 1 != 0) controlDone();
    if (causes & IRQ_INT != 0) {
        const done = reg(REG_INT_DONE).*;
        for (0..REPORT_SLOTS) |i| {
            if (done >> @intCast(i) & 1 != 0) reportDone(i, on_report);
        }
    }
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
