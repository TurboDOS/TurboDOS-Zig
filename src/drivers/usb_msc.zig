//! USB sticks and other USB disks (`DSKUSB`): a class driver of the bus
//! (`usb_bus.zig`), and the block devices that the kernel sees.
//!
//! There is a fixed number of units, which are there without a stick too: then
//! they have no sectors, and a drive on them is "not ready". `media` counts up
//! when a stick comes or goes.
//!
//! The process that wants to read or write waits here (`WAIT`) while the chip
//! works. Only the process of the bus can do control transfers, so it does what
//! an error needs, and it finds out what a new stick is (`look`).
//!
//! Sources: USB Mass Storage Class, Bulk-Only Transport 1.0; SCSI commands from
//! SPC-2 and SBC-2.

const std = @import("std");
const usb = @import("usb_bus.zig");

pub const UNITS = 2;
pub const SECTOR = 512;
const MAX_SECTORS = usb.MAX_BULK / SECTOR;

const CLASS_STORAGE = 8;
const SUBCLASS_SCSI = 6;
const PROTOCOL_BULK_ONLY = 0x50;

const TEST_UNIT_READY = 0x00;
const REQUEST_SENSE = 0x03;
const MODE_SENSE = 0x1A;
const READ_CAPACITY = 0x25;
const READ = 0x28;
const WRITE = 0x2A;
const SYNCHRONIZE_CACHE = 0x35;

const NOT_READY = 2;
const ILLEGAL_REQUEST = 5;
const UNIT_ATTENTION = 6;
const DATA_PROTECT = 7;
/// Additional sense code: power on, or a reset.
const ASC_RESET = 0x29;

/// In ticks of 1/50 s. A stick can take seconds for a write.
const TIMEOUT = 500;
/// While the bus waits for the stick, it doesn't look at the hubs.
const TIMEOUT_PROBE = 50;
/// For a new stick to get ready.
const LONGEST_START = 500;

pub const Error = error{ InvalidDevice, ReadOnly, IoError, NotReady, Unsupported };

pub const Info = struct { sector_count: u64, read_only: bool, media: u32 };

pub const Ops = struct {
    irq: usb.IrqOps,
    /// Something that a process waits for may have happened. Interrupts are off.
    wake: *const fn () void,
};

const Unit = struct {
    /// The device on the bus.
    place: ?u8 = null,
    /// It has a medium, and belongs to the processes that read and write.
    /// Without, it belongs to the process of the bus.
    ready: bool = false,
    media: u32 = 0,
    sectors: u64 = 0,
    read_only: bool = false,
    /// A process is in `transfer`.
    busy: bool = false,
    /// It waits for the process of the bus to reset the device.
    recover: bool = false,
    no_mode_sense: bool = false,
    no_sync: bool = false,

    target: usb.Target = .{},
    interface: u8 = 0,
    slot: u8 = 0,
    in: usb.Bulk = undefined,
    out: usb.Bulk = undefined,
    tag: u32 = 0,
    ticks_left: u32 = 0,
    /// Ticks that are left for it to get ready.
    start_left: u32 = 0,
};

var ops: Ops = undefined;
var units: [UNITS]Unit = @splat(.{});
/// Waits until `isComplete` or something else has happened.
var wait_handler: ?*const fn (unit: usize) void = null;

pub const driver: usb.Driver = .{ .attach = attach, .detach = detach, .look = look, .tick = tick };

/// Before the bus runs.
pub fn init(platform_ops: Ops) void {
    ops = platform_ops;
}

pub fn setWaitHandler(handler: ?*const fn (unit: usize) void) void {
    wait_handler = handler;
}

pub fn info(unit: usize) ?Info {
    if (unit >= UNITS) return null;
    const u = &units[unit];
    return .{ .sector_count = if (u.ready) u.sectors else 0, .read_only = u.read_only, .media = u.media };
}

/// A stick was plugged in just now, and may get ready at any time.
pub fn isStarting(unit: usize) bool {
    if (unit >= UNITS) return false;
    const left: *const volatile u32 = &units[unit].start_left;
    return left.* > 0;
}

/// Interrupts are off.
pub fn isComplete(unit: usize) bool {
    const u = &units[unit];
    return u.place == null or (!u.recover and u.in.state != .busy and u.out.state != .busy);
}

// The bus

const Endpoints = struct { interface: u8, in: u4, in_packet: u11, out: u4, out_packet: u11 };

fn findStorage(config: []const u8) ?Endpoints {
    var e: Endpoints = undefined;
    var found = false;
    var have_in = false;
    var have_out = false;
    var it: usb.Descriptors = .{ .rest = config };
    while (it.next()) |d| {
        if (d[1] == 4 and d.len >= 9) {
            found = d[3] == 0 and d[5] == CLASS_STORAGE and d[6] == SUBCLASS_SCSI and d[7] == PROTOCOL_BULK_ONLY;
            e.interface = d[2];
            have_in = false;
            have_out = false;
        } else if (found and d[1] == 5 and d.len >= 7 and d[3] & 3 == 2) {
            const size = std.mem.readInt(u16, d[4..6], .little) & 0x7FF;
            if (size < 8 or size > 1024) continue;
            if (d[2] & 0x80 != 0) {
                e.in = @truncate(d[2]);
                e.in_packet = @intCast(size);
                have_in = true;
            } else {
                e.out = @truncate(d[2]);
                e.out_packet = @intCast(size);
                have_out = true;
            }
            if (have_in and have_out) return e;
        }
    }
    return null;
}

fn attach(place: u8, t: usb.Target, config: []const u8) usb.Error!bool {
    const e = findStorage(config) orelse return false;
    const u = for (&units) |*u| {
        if (u.place == null) break u;
    } else return false;
    var in_target = t;
    in_target.max_packet = e.in_packet;
    var out_target = t;
    out_target.max_packet = e.out_packet;
    u.* = .{
        .place = place,
        .media = u.media,
        .start_left = LONGEST_START,
        .target = t,
        .interface = e.interface,
        .in = .{ .target = in_target, .endpoint = e.in, .in = true, .on_done = onDone },
        .out = .{ .target = out_target, .endpoint = e.out, .in = false, .on_done = onDone },
    };
    u.slot = usb.openBulk(&.{ &u.in, &u.out }) orelse {
        u.place = null;
        return false;
    };
    return true;
}

fn detach(place: u8) void {
    const u = for (&units) |*u| {
        if (u.place == place) break u;
    } else return;
    const irq = ops.irq.disable();
    usb.host.closeBulk(u.slot);
    setReady(u, false);
    u.start_left = 0;
    u.place = null;
    u.recover = false;
    u.in.state = .failed;
    u.out.state = .failed;
    ops.wake();
    ops.irq.restore(irq);
    // The process that used it has to see that before a new stick comes.
    while (u.busy) usb.delay(1);
}

fn setReady(u: *Unit, ready: bool) void {
    if (u.ready == ready) return;
    u.ready = ready;
    u.start_left = 0;
    u.media +%= 1;
}

fn look() void {
    for (&units) |*u| {
        if (u.place == null) continue;
        if (u.recover) {
            resetDevice(u);
            const irq = ops.irq.disable();
            u.recover = false;
            ops.wake();
            ops.irq.restore(irq);
        } else if (!u.ready and !u.busy) {
            probe(u) catch |err| if (err == error.Broken) resetDevice(u);
        }
    }
}

/// Reset Recovery (Bulk-Only Transport, 5.3.4).
fn resetDevice(u: *Unit) void {
    _ = usb.request(u.target, 0x21, 0xFF, 0, u.interface, &.{}) catch return;
    usb.clearHalt(u.slot, &u.in) catch return;
    usb.clearHalt(u.slot, &u.out) catch return;
}

/// One attempt to get a new stick ready. Only the process of the bus uses it now.
fn probe(u: *Unit) CommandError!void {
    const how: How = .{ .polled = true, .timeout = TIMEOUT_PROBE };
    _ = command(u, how, &.{ TEST_UNIT_READY, 0, 0, 0, 0, 0 }, .none) catch |err| {
        if (err != error.Refused) return err;
        // The sense data has to be read, or a stick says "attention" forever.
        _ = try sense(u, how);
        return;
    };
    var cap: [8]u8 = undefined;
    if (try command(u, how, &.{ READ_CAPACITY, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .{ .in = &cap }) != cap.len) return;
    if (std.mem.readInt(u32, cap[4..8], .big) != SECTOR) return;
    u.sectors = @as(u64, std.mem.readInt(u32, cap[0..4], .big)) + 1;
    u.read_only = false;
    if (!u.no_mode_sense) {
        var mode: [4]u8 = undefined;
        const got = command(u, how, &.{ MODE_SENSE, 0, 0x3F, 0, mode.len, 0 }, .{ .in = &mode }) catch |err| {
            // Not all sticks know this one.
            u.no_mode_sense = true;
            if (err == error.Refused) _ = try sense(u, how);
            return if (err == error.Refused) {} else err;
        };
        u.read_only = got >= 3 and mode[2] & 0x80 != 0;
    }
    if (u.place != null) setReady(u, true);
}

fn onDone() void {
    ops.wake();
}

fn tick() void {
    for (&units) |*u| {
        u.start_left -|= 1;
        if (u.place == null or u.ticks_left == 0) continue;
        u.ticks_left -= 1;
        if (u.ticks_left > 0) continue;
        for ([_]*usb.Bulk{ &u.in, &u.out }) |b| if (b.state == .busy) {
            usb.host.cancelBulk(u.slot);
            b.state = .failed;
            ops.wake();
        };
    }
}

// Commands

const How = struct { polled: bool = false, timeout: u32 = TIMEOUT };
const Data = union(enum) { none, in: []u8, out: []const u8 };
/// Refused: the device says no, and `sense` says why. Broken: it needs a reset.
const CommandError = error{ Refused, Broken };
const Sense = struct { key: u4, asc: u8 };

fn pause(u: *Unit, how: How) void {
    if (how.polled) {
        usb.delay(1);
    } else if (wait_handler) |wait| {
        wait((@intFromPtr(u) - @intFromPtr(&units)) / @sizeOf(Unit));
    }
}

fn isBusy(b: *const usb.Bulk) bool {
    const state: *const volatile @TypeOf(b.state) = &b.state;
    return state.* == .busy;
}

fn transfer(u: *Unit, how: How, b: *usb.Bulk, data: []const u8, len: usize) CommandError!void {
    {
        const irq = ops.irq.disable();
        defer ops.irq.restore(irq);
        if (u.place == null) return error.Broken;
        u.ticks_left = how.timeout;
    }
    usb.host.startBulk(u.slot, b, data, len);
    while (isBusy(b)) pause(u, how);
    u.ticks_left = 0;
    if (b.state != .done) return error.Broken;
}

/// Command, data and status (Bulk-Only Transport, 5). Returns how much data came
/// or went.
fn command(u: *Unit, how: How, cdb: []const u8, data: Data) CommandError!usize {
    u.tag +%= 1;
    const len: usize = switch (data) {
        .none => 0,
        .in => |d| d.len,
        .out => |d| d.len,
    };
    var cbw: [31]u8 = @splat(0);
    cbw[0..4].* = "USBC".*;
    std.mem.writeInt(u32, cbw[4..8], u.tag, .little);
    std.mem.writeInt(u32, cbw[8..12], @intCast(len), .little);
    cbw[12] = if (data == .in) 0x80 else 0;
    cbw[14] = @intCast(cdb.len);
    @memcpy(cbw[15..][0..cdb.len], cdb);
    try transfer(u, how, &u.out, &cbw, 0);

    var moved: usize = 0;
    switch (data) {
        .none => {},
        .in => |d| {
            try transfer(u, how, &u.in, &.{}, d.len);
            moved = u.in.len;
            usb.host.readBulk(u.slot, d[0..moved]);
        },
        .out => |d| {
            try transfer(u, how, &u.out, d, 0);
            moved = u.out.len;
        },
    }

    var csw: [13]u8 = undefined;
    try transfer(u, how, &u.in, &.{}, csw.len);
    if (u.in.len != csw.len) return error.Broken;
    usb.host.readBulk(u.slot, &csw);
    if (!std.mem.eql(u8, csw[0..4], "USBS") or std.mem.readInt(u32, csw[4..8], .little) != u.tag) return error.Broken;
    // What a stick didn't take of a write may show only here. Not for reads, where
    // `moved` says it, and not more than there was: some sticks put nonsense here.
    const residue = std.mem.readInt(u32, csw[8..12], .little);
    if (data == .out and residue <= moved) moved -= residue;
    return switch (csw[12]) {
        0 => moved,
        1 => error.Refused,
        else => error.Broken,
    };
}

fn sense(u: *Unit, how: How) CommandError!Sense {
    var s: [18]u8 = @splat(0);
    const got = try command(u, how, &.{ REQUEST_SENSE, 0, 0, 0, s.len, 0 }, .{ .in = &s });
    return .{ .key = @truncate(s[2]), .asc = if (got > 12) s[12] else 0 };
}

/// A command of a process that reads or writes: again after an error that a
/// reset can cure.
fn commandAgain(u: *Unit, cdb: []const u8, data: Data) Error!void {
    const len: usize = switch (data) {
        .none => 0,
        .in => |d| d.len,
        .out => |d| d.len,
    };
    for (0..3) |_| {
        if (u.place == null or !u.ready) return error.NotReady;
        const moved = command(u, .{}, cdb, data) catch |err| {
            if (err == error.Refused) {
                if (sense(u, .{})) |s| switch (s.key) {
                    NOT_READY => return lost(u),
                    UNIT_ATTENTION => if (s.asc == ASC_RESET) continue else return lost(u),
                    DATA_PROTECT => return error.ReadOnly,
                    ILLEGAL_REQUEST => return error.Unsupported,
                    else => return error.IoError,
                } else |_| {}
            }
            askReset(u);
            continue;
        };
        if (moved == len) return;
    }
    return if (u.place == null) error.NotReady else error.IoError;
}

/// The medium was taken out of a card reader, or changed.
fn lost(u: *Unit) Error {
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    setReady(u, false);
    return error.NotReady;
}

fn askReset(u: *Unit) void {
    const irq = ops.irq.disable();
    u.recover = u.place != null;
    ops.irq.restore(irq);
    const flag: *const volatile bool = &u.recover;
    while (flag.*) pause(u, .{});
}

// The kernel's disk interface. One process at a time for a unit.

fn begin(unit: usize) Error!*Unit {
    if (unit >= UNITS) return error.InvalidDevice;
    const u = &units[unit];
    if (!u.ready or wait_handler == null) return error.NotReady;
    u.busy = true;
    return u;
}

/// READ(10) and WRITE(10) are the same but for the first byte.
fn sectorCommand(op: u8, lba: u64, count: usize) [10]u8 {
    var cdb: [10]u8 = @splat(0);
    cdb[0] = op;
    std.mem.writeInt(u32, cdb[2..6], @intCast(lba), .big);
    std.mem.writeInt(u16, cdb[7..9], @intCast(count), .big);
    return cdb;
}

pub fn readSectors(unit: usize, lba: u64, count: usize, buf: []u8) Error!void {
    const u = try begin(unit);
    defer u.busy = false;
    if (lba + count > u.sectors or buf.len != count * SECTOR) return error.IoError;
    var done: usize = 0;
    while (done < count) {
        const n: usize = @min(count - done, MAX_SECTORS);
        try commandAgain(u, &sectorCommand(READ, lba + done, n), .{ .in = buf[done * SECTOR ..][0 .. n * SECTOR] });
        done += n;
    }
}

pub fn writeSectors(unit: usize, lba: u64, count: usize, buf: []const u8) Error!void {
    const u = try begin(unit);
    defer u.busy = false;
    if (u.read_only) return error.ReadOnly;
    if (lba + count > u.sectors or buf.len != count * SECTOR) return error.IoError;
    var done: usize = 0;
    while (done < count) {
        const n: usize = @min(count - done, MAX_SECTORS);
        try commandAgain(u, &sectorCommand(WRITE, lba + done, n), .{ .out = buf[done * SECTOR ..][0 .. n * SECTOR] });
        done += n;
    }
}

pub fn flush(unit: usize) Error!void {
    const u = try begin(unit);
    defer u.busy = false;
    if (u.no_sync) return;
    commandAgain(u, &sectorCommand(SYNCHRONIZE_CACHE, 0, 0), .none) catch |err| {
        // Many sticks don't know this one: they have written everything already.
        if (err != error.Unsupported) return err;
        u.no_sync = true;
    };
}

// A stick for the tests, that answers at once. `faults` makes one command fail.
const TestStick = struct {
    const config = [_]u8{ 9, 2, 32, 0, 1, 1, 0, 0x80, 50, 9, 4, 0, 0, 2, 8, 6, 0x50, 0, 7, 5, 0x81, 2, 0, 2, 0, 7, 5, 0x02, 2, 0, 2, 0 };
    const Fault = enum { none, stall_data, bad_tag, silent, refuse, unplug, take_less, wedged };

    var disk: [32 * SECTOR]u8 = undefined;
    var fault: Fault = .none;
    var fault_op: u8 = 0;
    var sense_key: u8 = 0;
    var sense_asc: u8 = 0;
    var protected = false;
    var cbw: [31]u8 = undefined;
    var stage: enum { command, data, status } = .command;
    var answer: [usb.MAX_BULK]u8 = undefined;
    var answer_len: usize = 0;
    var status: u8 = 0;
    var resets: usize = 0;
    var commands: usize = 0;
    var toggles_ok = true;
    var in_toggle = false;
    var out_toggle = false;

    fn setUp() !void {
        for (&disk, 0..) |*b, i| b.* = @truncate(i *% 13 +% i / SECTOR);
        fault = .none;
        sense_key = UNIT_ATTENTION; // as after power on
        sense_asc = ASC_RESET;
        protected = false;
        stage = .command;
        resets = 0;
        commands = 0;
        toggles_ok = true;
        in_toggle = false;
        out_toggle = false;
        units = @splat(.{});
        usb.host = &test_host;
        usb.delay = wait;
        init(.{ .irq = .{ .disable = irqOff, .restore = irqOn }, .wake = nothing });
        setWaitHandler(waitUnit);
        try std.testing.expect(try attach(1, .{ .addr = 2 }, &config));
    }

    fn irqOff() usize {
        return 0;
    }
    fn irqOn(_: usize) void {}
    fn nothing() void {}
    /// Time passes, and the process of the bus has its turn.
    fn wait(_: u64) void {
        tick();
    }
    fn waitUnit(_: usize) void {
        tick();
        for (&units) |*u| if (u.recover) look();
    }

    fn control(_: usb.Target, s: [8]u8, _: []u8, _: usb.DelayFn) usb.Error!usize {
        if (s[1] == 0xFF) {
            resets += 1;
            if (fault == .wedged) fault = .none;
            stage = .command;
        }
        if (s[1] == 1 and s[4] == 0x81) in_toggle = false;
        if (s[1] == 1 and s[4] == 0x02) out_toggle = false;
        return 0;
    }

    fn openBulk(_: []const *const usb.Bulk, _: usb.DelayFn) ?u8 {
        return 0;
    }
    fn closeBulk(_: u8) void {}

    fn finish(b: *usb.Bulk, state: @TypeOf(b.state), len: usize) void {
        b.state = state;
        b.len = len;
        if (state == .done) {
            const mine = if (b.in) &in_toggle else &out_toggle;
            if (b.toggle != mine.*) toggles_ok = false;
            if ((@max(len, 1) + 511) / 512 % 2 == 1) mine.* = !mine.*;
            b.toggle = mine.*;
        }
        b.on_done();
    }

    fn start(_: u8, b: *usb.Bulk, data: []const u8, len: usize) void {
        b.state = .busy;
        const hit = fault != .none and (if (stage == .command) data[15] else cbw[15]) == fault_op;
        if (fault == .wedged) return finish(b, .stalled, 0);
        if (hit and fault == .silent) {
            fault = .none;
            return;
        }
        switch (stage) {
            .command => {
                commands += 1;
                @memcpy(&cbw, data);
                run(if (hit) fault else .none);
                stage = if (std.mem.readInt(u32, cbw[8..12], .little) > 0) .data else .status;
                finish(b, .done, data.len);
            },
            .data => {
                stage = .status;
                if (hit and fault == .unplug) {
                    fault = .none;
                    detach(1);
                    return;
                }
                if (hit and fault == .stall_data) {
                    fault = .none;
                    return finish(b, .stalled, 0);
                }
                if (b.in) return finish(b, .done, @min(len, answer_len));
                const lba = std.mem.readInt(u32, cbw[17..21], .big);
                @memcpy(disk[lba * SECTOR ..][0..data.len], data);
                finish(b, .done, data.len);
            },
            .status => {
                stage = .command;
                answer[0..4].* = "USBS".*;
                answer[4..8].* = cbw[4..8].*;
                if (hit and fault == .bad_tag) {
                    fault = .none;
                    answer[4] ^= 1;
                }
                @memset(answer[8..12], 0);
                if (hit and fault == .take_less) std.mem.writeInt(u32, answer[8..12], SECTOR, .little);
                answer[12] = status;
                finish(b, .done, 13);
            },
        }
    }

    fn run(f: Fault) void {
        status = 0;
        answer_len = 0;
        const op = cbw[15];
        if (op == REQUEST_SENSE) {
            @memset(answer[0..18], 0);
            answer[2] = sense_key;
            answer[12] = sense_asc;
            answer_len = 18;
            sense_key = 0;
            return;
        }
        if (f == .refuse) fault = .none;
        if (f == .refuse or (sense_key != 0 and op == TEST_UNIT_READY)) {
            status = 1;
            return;
        }
        switch (op) {
            READ_CAPACITY => {
                answer[0..8].* = .{ 0, 0, 0, 31, 0, 0, 2, 0 };
                answer_len = 8;
            },
            MODE_SENSE => {
                answer[0..4].* = .{ 3, 0, if (protected) 0x80 else 0, 0 };
                answer_len = 4;
            },
            READ => {
                const lba = std.mem.readInt(u32, cbw[17..21], .big);
                answer_len = std.mem.readInt(u16, cbw[22..24], .big) * @as(usize, SECTOR);
                @memcpy(answer[0..answer_len], disk[lba * SECTOR ..][0..answer_len]);
            },
            else => {},
        }
    }

    fn read(_: u8, out: []u8) void {
        @memcpy(out, answer[0..out.len]);
    }

    fn startHost(_: usb.DelayFn) usb.Error!void {}
    fn openInterrupt(_: usb.Target, _: u4, _: u8, _: usb.DataFn, _: usb.DelayFn) ?u8 {
        return null;
    }

    const test_host: usb.Host = .{
        .start = startHost,
        .stop = nothing,
        .control = control,
        .openInterrupt = openInterrupt,
        .closeInterrupt = closeBulk,
        .openBulk = openBulk,
        .cancelBulk = closeBulk,
        .closeBulk = closeBulk,
        .startBulk = start,
        .readBulk = read,
    };

    fn getReady() !void {
        try setUp();
        look(); // reads the "attention" that every stick starts with
        try std.testing.expectEqual(@as(u64, 0), info(0).?.sector_count);
        look();
        try std.testing.expectEqual(@as(u64, 32), info(0).?.sector_count);
        try std.testing.expectEqual(@as(u32, 1), info(0).?.media);
    }
};

test "a stick gets ready, and is read and written in pieces" {
    try TestStick.getReady();
    var buf: [20 * SECTOR]u8 = undefined;
    try readSectors(0, 3, 20, &buf);
    try std.testing.expectEqualSlices(u8, TestStick.disk[3 * SECTOR ..][0..buf.len], &buf);
    @memset(&buf, 0xA5);
    try writeSectors(0, 5, 20, &buf);
    try std.testing.expectEqualSlices(u8, &buf, TestStick.disk[5 * SECTOR ..][0..buf.len]);
    try flush(0);
    try std.testing.expect(TestStick.toggles_ok);
    try std.testing.expectEqual(@as(usize, 0), TestStick.resets);
    try std.testing.expectError(error.IoError, readSectors(0, 31, 2, buf[0 .. 2 * SECTOR]));
    try std.testing.expectError(error.NotReady, readSectors(1, 0, 1, buf[0..SECTOR]));
}

test "a stalled, garbled or silent command is done again after a reset" {
    for ([_]TestStick.Fault{ .stall_data, .bad_tag, .silent }) |f| {
        for ([_]u8{ READ, WRITE }) |op| {
            try TestStick.getReady();
            TestStick.fault = f;
            TestStick.fault_op = op;
            var buf: [2 * SECTOR]u8 = @splat(0x77);
            if (op == READ) {
                try readSectors(0, 1, 2, &buf);
            } else {
                try writeSectors(0, 1, 2, &buf);
            }
            try std.testing.expectEqualSlices(u8, TestStick.disk[SECTOR..][0..buf.len], &buf);
            try std.testing.expectEqual(@as(usize, 1), TestStick.resets);
            try std.testing.expect(TestStick.toggles_ok);
            try std.testing.expectEqual(@as(u32, 1), info(0).?.media);
        }
    }
}

test "a stick that takes less than it was sent" {
    try TestStick.getReady();
    TestStick.fault = .take_less;
    TestStick.fault_op = WRITE;
    const buf: [2 * SECTOR]u8 = @splat(0x77);
    try std.testing.expectError(error.IoError, writeSectors(0, 1, 2, &buf));
    // For a read it means nothing.
    TestStick.fault_op = READ;
    var in: [2 * SECTOR]u8 = undefined;
    try readSectors(0, 1, 2, &in);
}

test "a stick that waits for a reset when it is plugged in" {
    try TestStick.setUp();
    TestStick.fault = .wedged;
    for (0..4) |_| look();
    try std.testing.expectEqual(@as(usize, 1), TestStick.resets);
    try std.testing.expectEqual(@as(u64, 32), info(0).?.sector_count);
}

test "how long a stick counts as one that gets ready" {
    try TestStick.setUp();
    try std.testing.expect(isStarting(0) and !isStarting(1) and !isStarting(UNITS));
    for (0..LONGEST_START - 1) |_| tick();
    try std.testing.expect(isStarting(0));
    tick();
    try std.testing.expect(!isStarting(0));

    try TestStick.getReady();
    try std.testing.expect(!isStarting(0));
    try TestStick.setUp();
    detach(units[0].place.?);
    try std.testing.expect(!isStarting(0));
}

test "a stick that is pulled out during a read" {
    try TestStick.getReady();
    TestStick.fault = .unplug;
    TestStick.fault_op = READ;
    var buf: [SECTOR]u8 = undefined;
    units[0].busy = false;
    // `detach` waits for the process that reads; here both are one.
    usb.delay = struct {
        fn f(_: u64) void {
            units[0].busy = false;
        }
    }.f;
    try std.testing.expectError(error.NotReady, readSectors(0, 0, 1, &buf));
    try std.testing.expectEqual(@as(u64, 0), info(0).?.sector_count);
    try std.testing.expectEqual(@as(u32, 2), info(0).?.media);
    try std.testing.expectError(error.NotReady, readSectors(0, 0, 1, &buf));
    // The next one has another number again.
    try std.testing.expect(try attach(3, .{ .addr = 4 }, &TestStick.config));
    TestStick.stage = .command;
    TestStick.in_toggle = false;
    TestStick.out_toggle = false;
    look();
    try std.testing.expectEqual(@as(u32, 3), info(0).?.media);
}

test "what a refused command means" {
    const cases = [_]struct { u8, u8, Error, u32 }{
        .{ 3, 0x11, error.IoError, 1 }, // a sector that can't be read
        .{ NOT_READY, 0x3A, error.NotReady, 2 }, // no medium in the card reader
        .{ UNIT_ATTENTION, 0x28, error.NotReady, 2 }, // another medium
        .{ DATA_PROTECT, 0x27, error.ReadOnly, 1 },
    };
    for (cases) |c| {
        try TestStick.getReady();
        TestStick.fault = .refuse;
        TestStick.fault_op = READ;
        TestStick.sense_key = c[0];
        TestStick.sense_asc = c[1];
        var buf: [SECTOR]u8 = undefined;
        try std.testing.expectError(c[2], readSectors(0, 0, 1, &buf));
        try std.testing.expectEqual(c[3], info(0).?.media);
    }
}

test "a stick with its write protection on" {
    try TestStick.setUp();
    TestStick.protected = true;
    look();
    look();
    try std.testing.expect(info(0).?.read_only);
    const buf: [SECTOR]u8 = @splat(0);
    try std.testing.expectError(error.ReadOnly, writeSectors(0, 0, 1, &buf));
}

test "only SCSI disks with the bulk-only protocol" {
    try std.testing.expectEqual(Endpoints{ .interface = 0, .in = 1, .in_packet = 512, .out = 2, .out_packet = 512 }, findStorage(&TestStick.config).?);
    var other = TestStick.config;
    other[16] = 0x62; // UAS
    try std.testing.expectEqual(null, findStorage(&other));
}
