//! Drivers in files (`LODDRV`): the service manager's process loads them, for the
//! devices that no driver in the kernel knows. See docs/TURBODOS_ZIG_DRIVERS.md.
//!
//! The directory is, the last one given wins: `DRIVERS` on the system disk, `DRVDIR`
//! of the `.PAR` file, or the line `DRIVERS = ` of the services file. Now there are only
//! drivers for network cards. So all of this happens before there is a network, and a
//! drive of the server can't be the place.

const std = @import("std");
const build_options = @import("build_options");
const hal = @import("hal");
const dspchr = @import("dspchr.zig");
const link_v3 = @import("link_v3.zig");
const memmgr = @import("memmgr.zig");
const netreq = @import("netreq.zig");
const osntry = @import("osntry.zig");
const svcmgr = @import("svcmgr.zig");
const svctab = @import("svctab.zig");
const sysdsk = @import("sysdsk.zig");
const sysgen_par = @import("sysgen_par.zig");
const vfs = @import("vfs.zig");

pub const enabled = build_options.has_loddrv;

const driver_file = hal.driver_file;
const RECORD = 128;
const MAX_DRIVERS = 16;
/// Enough for the header of a driver with all its device numbers.
const HEAD_RECORDS = driver_file.MAX_HEADER / RECORD;
/// After the start of the system: a stick needs some seconds until it is there.
const LONGEST_WAIT = 10 * svctab.TICKS_PER_SECOND;

pub const State = enum(u8) {
    /// No device here needs it, or another driver has that.
    not_needed = 0,
    running = 1,
    failed = 2,
};

const Driver = struct {
    /// As in the directory.
    file: [8]u8,
    version: [8]u8 = @splat(0),
    state: State = .not_needed,
    /// Of its device.
    vendor: u16 = 0,
    device: u16 = 0,
    /// What the device is, or why it failed.
    text: [64]u8 = @splat(0),

    fn name(self: *const Driver) []const u8 {
        return std.mem.trimEnd(u8, &self.file, " ");
    }

    fn setText(self: *Driver, text: []const u8) void {
        driver_file.abi.fillText(&self.text, text);
    }
};

const Place = struct {
    /// 0 is A.
    drive: u8,
    path: []const u8,
};

var drivers: [MAX_DRIVERS]Driver = undefined;
var count: usize = 0;
/// The drive with their files.
var current: u8 = 0;
var par_config: sysgen_par.SysConfig = undefined;

/// There is a device without a driver.
pub fn isNeeded() bool {
    return enabled and hal.driverDevices().len > 0;
}

/// Waits until a local drive has its disk. False: it has none, or is the server's.
pub fn waitForDrive(drive: u8) bool {
    if (!vfs.isLocalDrive(drive)) return false;
    while (true) {
        const last = hal.ticks50Hz() >= LONGEST_WAIT;
        if (enter(drive, "") catch false) return true;
        if (last) return false;
        dspchr.delay(5);
    }
}

/// For the log, and for the user, who gets no prompt as long as there is no network.
fn tell(parts: []const []const u8) void {
    svcmgr.say(null, parts);
    show(parts);
}

fn show(parts: []const []const u8) void {
    if (link_v3.isUp()) return; // it would be in the middle of somebody's work
    for (parts) |p| hal.consoleWrite(p);
    hal.consoleWrite("\r\n");
}

/// Loads what the devices need. `from` is from the services file, if that could be
/// read already. `skip`: Esc was pressed.
pub fn load(from: *const svctab.Drivers, skip: bool) void {
    if (!enabled) return;
    const devices = hal.driverDevices();
    const place = findPlace(from) orelse return noneFor(devices);
    if (skip) return tell(&.{"Esc was pressed: no drivers are loaded"});
    defer _ = enter(place.drive, "") catch {};
    readDirectory(place) catch |err| {
        tell(&.{ "Drivers: ", @errorName(err) });
        return noneFor(devices);
    };
    for (devices) |*dev| {
        for ([_]driver_file.Match{ .device, .class }) |rating| for (0..count) |i| {
            if (rate(i, dev) != rating) continue;
            // Over an adapter on USB, meanwhile.
            if (link_v3.isUp()) return svcmgr.say(null, &.{"Drivers: none loaded, the network is up already"});
            if (start(i, dev)) return;
        };
    }
    noneFor(devices);
}

fn noneFor(devices: []const hal.DriverDevice) void {
    for (devices) |dev| {
        var buf: [60]u8 = undefined;
        tell(&.{std.fmt.bufPrint(&buf, "No driver for the Ethernet card {x:0>4}:{x:0>4}", .{ dev.vendor, dev.device }) catch ""});
    }
}

/// Null: no driver is to be loaded, or there is no drive to load it from.
fn findPlace(from: *const svctab.Drivers) ?Place {
    par_config = sysgen_par.readConfig();
    const par: []const u8 = driver_file.abi.textOf(par_config.drvdir[1..]);
    const wanted = [_]struct { given: bool, drive: u8, path: []const u8 }{
        .{ .given = from.given, .drive = from.drive, .path = from.path() },
        .{ .given = true, .drive = par_config.drvdir[0], .path = par },
        .{ .given = true, .drive = 0, .path = "DRIVERS" },
    };
    for (wanted) |w| {
        if (!w.given) continue;
        if (w.path.len == 0) return null; // turned off
        const drive = if (w.drive == 0) sysdsk.drive() else w.drive - 1;
        const letter = [_]u8{'A' + drive};
        if (w.drive == 0 and (sysdsk.how == .missing or sysdsk.how == .not_passed)) {
            tell(&.{"Drivers: the disk that this started from is not known"});
        } else if (!vfs.isLocalDrive(drive)) {
            tell(&.{ "Drivers: ", &letter, ": is a drive of the server, and there is no network yet" });
        } else {
            if (waitForDrive(drive)) return .{ .drive = drive, .path = w.path };
            tell(&.{ "Drivers: ", &letter, ": has no disk" });
            return null;
        }
    }
    return null;
}

/// Makes the directory the current one of its drive. False: it isn't there.
fn enter(drive: u8, path: []const u8) osntry.Error!bool {
    var buf: [3 + svctab.Drivers.MAX_PATH]u8 = undefined;
    const whole = std.fmt.bufPrint(&buf, "{c}:/{s}", .{ 'A' + drive, path }) catch return false;
    return try osntry.tdosChdir(whole) == 0;
}

fn readDirectory(place: Place) osntry.Error!void {
    try svcmgr.becomeSystem();
    count = 0;
    current = place.drive;
    const letter = [_]u8{'A' + place.drive};
    if (!try enter(place.drive, place.path)) {
        return tell(&.{ "Drivers: there is no directory ", &letter, ":/", place.path });
    }
    var fcb = fcbFor(place.drive, "????????");
    var found = try osntry.fSearchFirst(&fcb);
    while (found <= 3) : (found = try osntry.fSearchNext(&fcb)) {
        var file: [8]u8 = osntry.dmaBuf()[@as(usize, found) * 32 + 1 ..][0..8].*;
        for (&file) |*c| c.* &= 0x7F;
        if (count == MAX_DRIVERS) break;
        // In the order of their names, so that a copy of the stick does the same.
        var at = count;
        while (at > 0 and std.mem.order(u8, &file, &drivers[at - 1].file) == .lt) : (at -= 1) drivers[at] = drivers[at - 1];
        drivers[at] = .{ .file = file };
        count += 1;
    }
}

fn fcbFor(drive: u8, name: *const [8]u8) [36]u8 {
    var fcb: [36]u8 = @splat(0);
    fcb[0] = drive + 1;
    fcb[1..9].* = name.*;
    fcb[9..12].* = "DRV".*;
    return fcb;
}

/// Reads a driver's file from the start, as much as `out` takes.
fn read(i: usize, out: []u8) osntry.Error![]u8 {
    var fcb = fcbFor(current, &drivers[i].file);
    fcb[6] |= 0x80; // read only
    if (try osntry.fOpen(&fcb) > 3) return out[0..0];
    defer _ = osntry.fClose(&fcb) catch {};
    var n: usize = 0;
    while (n + RECORD <= out.len) : (n += RECORD) {
        if (try osntry.fReadSeq(&fcb) != 0) break;
        out[n..][0..RECORD].* = osntry.dmaBuf().*;
    }
    return out[0..n];
}

/// How well a driver fits a device, by the numbers in its header.
fn rate(i: usize, dev: *const hal.DriverDevice) driver_file.Match {
    const d = &drivers[i];
    if (d.state == .failed) return .none;
    const S = struct {
        var head: [HEAD_RECORDS * RECORD]u8 = undefined;
    };
    const head = read(i, &S.head) catch {
        fail(d, "it can't be read");
        return .none;
    };
    const h = driver_file.header(head) catch |err| {
        fail(d, driver_file.describe(err));
        return .none;
    };
    d.version = h.version;
    return driver_file.bestMatch(head, &h, dev.vendor, dev.device, dev.class);
}

fn fail(d: *Driver, why: []const u8) void {
    d.state = .failed;
    d.setText(why);
    svcmgr.problem(null, &.{ "driver ", d.name(), ": ", why });
    show(&.{ "Driver ", d.name(), ": ", why });
}

/// Returns true if the driver has taken the device.
fn start(i: usize, dev: *const hal.DriverDevice) bool {
    const d = &drivers[i];
    d.vendor = dev.vendor;
    d.device = dev.device;
    const res = loadFile(i, dev) catch |err| {
        fail(d, switch (err) {
            error.NoMemory => "not enough memory",
            else => "it can't be read",
        });
        return false;
    };
    switch (res) {
        .started => |text| {
            d.state = .running;
            d.setText(text);
            tell(&.{ d.name(), " ", driver_file.abi.textOf(&d.version), ": ", text });
            return true;
        },
        .refused => tell(&.{ "Driver ", d.name(), " doesn't take the device" }),
        .failed => |why| fail(d, why),
    }
    return false;
}

fn loadFile(i: usize, dev: *const hal.DriverDevice) (osntry.Error || driver_file.Error || error{NoMemory})!hal.DriverLoad {
    var head: [RECORD]u8 = undefined;
    const h = try driver_file.header(try read(i, &head));
    // One page more: then a file that is longer than it says does no harm.
    const pages = h.file_size / memmgr.PAGE_SIZE + 1;
    const buf = memmgr.allocPages(pages) orelse return error.NoMemory;
    defer memmgr.freePages(buf, pages);
    return hal.driverLoad(try read(i, buf[0 .. pages * memmgr.PAGE_SIZE]), dev, dspchr.delay);
}

/// For `SERVICE`, 128 bytes.
pub const Entry = extern struct {
    name: [8]u8,
    version: [8]u8,
    state: u8,
    reserved: u8 = 0,
    vendor: u16,
    device: u16,
    reserved2: [2]u8 = @splat(0),
    text: [64]u8,
    unused: [40]u8 = @splat(0),
};

comptime {
    if (@sizeOf(Entry) != RECORD) @compileError("Entry must be 128 bytes");
}

pub fn entry(i: usize, out: *Entry) bool {
    if (i >= count) return false;
    const d = &drivers[i];
    out.* = .{
        .name = d.file,
        .version = d.version,
        .state = @intFromEnum(d.state),
        .vendor = d.vendor,
        .device = d.device,
        .text = d.text,
    };
    return true;
}
