//! Drivers in files (`LODDRV`): the service manager's process loads them, for the
//! devices that no driver in the kernel knows. See docs/TURBODOS_ZIG_DRIVERS.md.
//!
//! The directory is, the last one given wins: `DRIVERS` on the system disk, `DRVDIR`
//! of the `.PAR` file, or the line `DRIVERS = ` of the services file, where a line
//! `DRIVER name = ` can say something about a single one. Now there are only drivers for
//! network cards. So all of this happens while there is no network, and a drive of the
//! server can't be the place.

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
    /// By a line in the services file.
    off = 3,
};

const Driver = struct {
    /// As in the directory.
    file: [8]u8,
    /// Where the file is.
    place: Place,
    version: [8]u8 = @splat(0),
    state: State = .not_needed,
    /// The file can't be used.
    is_bad: bool = false,
    /// `SERVICE START`: then `OFF` and Esc don't count.
    wanted: bool = false,
    /// Its number in memory. It stays there when its device is pulled out.
    loaded: ?u8 = null,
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
var par_config: sysgen_par.SysConfig = undefined;
/// Of the manager.
var table: *const svctab.Table = undefined;
/// Esc was pressed at the start, or somebody has asked for one driver: no others.
var only_wanted = false;

/// Devices that all drivers have been asked about, the last ones.
var handled: [32]struct { bus: driver_file.Bus, place: u32 } = undefined;
var handled_count: usize = 0;

fn isHandled(dev: *const hal.DriverDevice) bool {
    for (handled[0..@min(handled_count, handled.len)]) |h| {
        if (h.bus == dev.bus and h.place == dev.place) return true;
    }
    return false;
}

fn setHandled(dev: *const hal.DriverDevice) void {
    handled[handled_count % handled.len] = .{ .bus = dev.bus, .place = dev.place };
    handled_count += 1;
}

/// There is a device without a driver that no driver has been looked for yet.
pub fn isNeeded() bool {
    if (!enabled) return false;
    if (!hal.driverIsRunning()) for (drivers[0..count]) |*d| {
        if (d.state != .running) continue;
        d.state = .not_needed;
        d.setText("");
        svcmgr.say(null, &.{ "driver ", d.name(), ": its device has been pulled out" });
    };
    for (hal.driverDevices()) |*dev| if (!isHandled(dev)) return true;
    return false;
}

/// Waits until a local drive has its disk. False: it has none, or is the server's.
pub fn waitForDrive(drive: u8) bool {
    if (!vfs.isLocalDrive(drive)) return false;
    while (true) {
        const last = hal.ticks50Hz() >= LONGEST_WAIT;
        if (enter(.{ .drive = drive, .path = "" }) catch false) return true;
        if (last) return false;
        dspchr.delay(5);
    }
}

/// For the log, and for the user, who gets no prompt as long as there is no network.
fn tell(parts: []const []const u8) void {
    svcmgr.say(null, parts);
    show(parts);
}

/// For the user only if it is about a network card. A PC can have a camera or so, and
/// nothing is wrong when that has no driver.
fn tellIf(ethernet: bool, parts: []const []const u8) void {
    if (ethernet) tell(parts) else svcmgr.say(null, parts);
}

fn show(parts: []const []const u8) void {
    if (link_v3.isUp()) return; // it would be in the middle of somebody's work
    for (parts) |p| hal.consoleWrite(p);
    hal.consoleWrite("\r\n");
}

/// Loads what the devices need. `services` has the lines of the services file, if that
/// could be read already. `skip`: Esc was pressed.
pub fn load(services: *const svctab.Table, skip: bool) void {
    if (!enabled) return;
    table = services;
    defer only_wanted = false;
    // A copy: `SERVICE START` can ask for the list while a driver starts here.
    const S = struct {
        var buf: [24]hal.DriverDevice = undefined;
    };
    const now = hal.driverDevices();
    const devices = S.buf[0..@min(now.len, S.buf.len)];
    @memcpy(devices, now[0..devices.len]);
    const ethernet = for (devices) |*dev| {
        if (dev.ethernet and !isHandled(dev)) break true;
    } else false;
    if (skip and !only_wanted) {
        tellIf(ethernet, &.{"Esc was pressed: no drivers are loaded"});
        only_wanted = true;
    }
    findFiles(ethernet) catch |err| tellIf(ethernet, &.{ "Drivers: ", @errorName(err) });
    for (devices) |*dev| {
        if (isHandled(dev)) continue;
        setHandled(dev);
        if (findDriver(dev)) return;
        if (only_wanted) continue;
        var buf: [60]u8 = undefined;
        const what = if (dev.bus == .pci) "Ethernet card" else if (dev.ethernet) "USB Ethernet adapter" else "USB device";
        tellIf(dev.ethernet, &.{std.fmt.bufPrint(&buf, "No driver for the {s} {x:0>4}:{x:0>4}", .{ what, dev.vendor, dev.device }) catch ""});
    }
}

/// Returns true if a driver has taken the device. One with its own numbers goes first.
fn findDriver(dev: *const hal.DriverDevice) bool {
    for ([_]driver_file.Match{ .device, .class }) |rating| for (0..count) |i| {
        if (rate(i, dev) == rating and start(i, dev)) return true;
    };
    return false;
}

/// Null: no driver is to be loaded, or there is no drive to load it from.
fn findPlace(ethernet: bool) ?Place {
    par_config = sysgen_par.readConfig();
    const from = &table.drivers;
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
            tellIf(ethernet, &.{"Drivers: the disk that this started from is not known"});
        } else if (!vfs.isLocalDrive(drive)) {
            tellIf(ethernet, &.{ "Drivers: ", &letter, ": is a drive of the server, and there is no network yet" });
        } else {
            if (waitForDrive(drive)) return .{ .drive = drive, .path = w.path };
            tellIf(ethernet, &.{ "Drivers: ", &letter, ": has no disk" });
            return null;
        }
    }
    return null;
}

/// Makes the directory the current one of its drive. False: it isn't there.
fn enter(place: Place) osntry.Error!bool {
    var buf: [3 + svctab.Drivers.MAX_PATH]u8 = undefined;
    const whole = std.fmt.bufPrint(&buf, "{c}:/{s}", .{ 'A' + place.drive, place.path }) catch return false;
    return try osntry.tdosChdir(whole) == 0;
}

fn leave(place: Place) void {
    _ = enter(.{ .drive = place.drive, .path = "" }) catch {};
}

/// Brings the list up to date: with the files in the directory, and with those that a
/// line of the services file has given a directory of their own.
fn findFiles(ethernet: bool) osntry.Error!void {
    try svcmgr.becomeSystem();
    for (table.driver_lines[0..table.driver_count]) |*line| {
        if (!line.dir.given) continue;
        const drive = if (line.dir.drive == 0) sysdsk.drive() else line.dir.drive - 1;
        _ = waitForDrive(drive);
        add(&line.name, .{ .drive = drive, .path = line.dir.path() });
    }
    const place = findPlace(ethernet) orelse return;
    defer leave(place);
    const letter = [_]u8{'A' + place.drive};
    if (!try enter(place)) {
        return tellIf(ethernet, &.{ "Drivers: there is no directory ", &letter, ":/", place.path });
    }
    var fcb = fcbFor(place.drive, "????????");
    var found = try osntry.fSearchFirst(&fcb);
    while (found <= 3) : (found = try osntry.fSearchNext(&fcb)) {
        var file: [8]u8 = osntry.dmaBuf()[@as(usize, found) * 32 + 1 ..][0..8].*;
        for (&file) |*c| c.* &= 0x7F;
        if (table.driverLine(&file)) |line| if (line.dir.given) continue;
        add(&file, place);
    }
}

/// In the order of their names, so that a copy of the stick does the same.
fn add(file: *const [8]u8, place: Place) void {
    var at: usize = 0;
    while (at < count) : (at += 1) switch (std.mem.order(u8, file, &drivers[at].file)) {
        .lt => break,
        .eq => {
            drivers[at].place = place;
            return;
        },
        .gt => {},
    };
    if (count == MAX_DRIVERS) return;
    std.mem.copyBackwards(Driver, drivers[at + 1 .. count + 1], drivers[at..count]);
    drivers[at] = .{ .file = file.*, .place = place };
    count += 1;
}

fn fcbFor(drive: u8, name: *const [8]u8) [36]u8 {
    var fcb: [36]u8 = @splat(0);
    fcb[0] = drive + 1;
    fcb[1..9].* = name.*;
    fcb[9..12].* = "DRV".*;
    return fcb;
}

/// Reads a driver's file from the start, as much as `out` takes.
fn read(i: usize, out: []u8) (osntry.Error || error{NoFile})![]u8 {
    const place = drivers[i].place;
    if (!vfs.isLocalDrive(place.drive) or !try enter(place)) return error.NoFile;
    defer leave(place);
    var fcb = fcbFor(place.drive, &drivers[i].file);
    fcb[6] |= 0x80; // read only
    if (try osntry.fOpen(&fcb) > 3) return error.NoFile;
    defer _ = osntry.fClose(&fcb) catch {};
    var n: usize = 0;
    while (n + RECORD <= out.len) : (n += RECORD) {
        if (try osntry.fReadSeq(&fcb) != 0) break;
        out[n..][0..RECORD].* = osntry.dmaBuf().*;
    }
    return out[0..n];
}

/// How well a driver fits a device, by the numbers in its header and the services file.
fn rate(i: usize, dev: *const hal.DriverDevice) driver_file.Match {
    const d = &drivers[i];
    const line = table.driverLine(&d.file);
    if (line) |l| if (l.off and !d.wanted and d.state == .not_needed) {
        d.state = .off;
    };
    if (d.is_bad or d.state == .off or (only_wanted and !d.wanted)) return .none;
    const S = struct {
        var head: [HEAD_RECORDS * RECORD]u8 = undefined;
    };
    const is_same = d.loaded != null and d.vendor == dev.vendor and d.device == dev.device;
    const head = read(i, &S.head) catch |err| {
        // The stick may be gone, but the driver is still in memory.
        if (is_same) return .device;
        if (d.loaded == null) reject(d, if (err == error.NoFile) "the file is not there" else "it can't be read");
        return .none;
    };
    const h = driver_file.header(head) catch |err| {
        if (d.loaded == null) reject(d, driver_file.describe(err));
        return .none;
    };
    d.version = h.version;
    if (line) |l| if (l.device) |numbers| {
        return if (numbers[0] == dev.vendor and numbers[1] == dev.device) .device else .none;
    };
    return driver_file.bestMatch(head, &h, dev.bus, dev.vendor, dev.device, dev.class);
}

/// The file can't be used for any device.
fn reject(d: *Driver, why: []const u8) void {
    d.is_bad = true;
    fail(d, why);
}

fn fail(d: *Driver, why: []const u8) void {
    d.state = .failed;
    d.wanted = false;
    d.setText(why);
    svcmgr.problem(null, &.{ "driver ", d.name(), ": ", why });
    show(&.{ "Driver ", d.name(), ": ", why });
}

/// Returns true if the driver has taken the device.
fn start(i: usize, dev: *const hal.DriverDevice) bool {
    const d = &drivers[i];
    d.vendor = dev.vendor;
    d.device = dev.device;
    const res = if (d.loaded) |number| hal.driverAgain(number, dev, dspchr.delay) else loadFile(i, dev) catch |err| {
        reject(d, switch (err) {
            error.NoMemory => "not enough memory",
            else => "it can't be read",
        });
        return false;
    };
    switch (res) {
        .started => |s| {
            d.state = .running;
            d.loaded = s.number;
            d.setText(s.text);
            tell(&.{ d.name(), " ", driver_file.abi.textOf(&d.version), ": ", s.text });
            return true;
        },
        .refused => tell(&.{ "Driver ", d.name(), " doesn't take the device" }),
        .failed => |why| fail(d, why),
    }
    return false;
}

fn loadFile(i: usize, dev: *const hal.DriverDevice) (osntry.Error || driver_file.Error || error{ NoMemory, NoFile })!hal.DriverLoad {
    var head: [RECORD]u8 = undefined;
    const h = try driver_file.header(try read(i, &head));
    // One page more: then a file that is longer than it says does no harm.
    const pages = h.file_size / memmgr.PAGE_SIZE + 1;
    const buf = memmgr.allocPages(pages) orelse return error.NoMemory;
    defer memmgr.freePages(buf, pages);
    return hal.driverLoad(try read(i, buf[0 .. pages * memmgr.PAGE_SIZE]), dev, dspchr.delay);
}

/// `SERVICE START`: also a driver that is `OFF`, or that has failed. The manager's process
/// does it.
pub fn startByName(i: usize) osntry.Error!u16 {
    if (!(try netreq.currentSession()).privileged) return svcmgr.RC_NOT_PRIVILEGED;
    if (i >= count) return svcmgr.RC_NONE;
    const d = &drivers[i];
    if (d.state == .running) return svcmgr.RC_ALREADY;
    if (hal.driverDevices().len == 0) return svcmgr.RC_NO_DEVICE;
    d.state = .not_needed;
    d.setText("");
    d.is_bad = false;
    d.wanted = true;
    only_wanted = true;
    handled_count = 0;
    svcmgr.wake();
    return svcmgr.RC_OK;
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
