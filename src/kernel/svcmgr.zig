//! Service manager (`SVCMGR`): starts the programs that the services file names
//! when the system starts, starts them again when they end, and stops them
//! before a shutdown.
//!
//! A service is a session without a terminal (`session.startService`) in which
//! the command interpreter runs one command line. It has the command line, the
//! do-files, the open files and the memory protection of any other session. It
//! is not one of the sessions 1 to 4: no key or `SESSION` command reaches it.
//!
//! One process does all the work (`managerProc`). System calls and ending
//! services only change a state and wake it. The kernel is not preempted, so
//! the table needs no lock.

const std = @import("std");
const build_options = @import("build_options");
const hal = @import("hal");
const dspchr = @import("dspchr.zig");
const link_v3 = @import("link_v3.zig");
const sysgen_par = @import("sysgen_par.zig");
const netreq = @import("netreq.zig");
const autlod = @import("autlod.zig");
const drvmgr = @import("drvmgr.zig");
const conmgr = @import("conmgr.zig");
const osntry = @import("osntry.zig");
const session = @import("session.zig");
const svctab = @import("svctab.zig");
const sysdsk = @import("sysdsk.zig");

pub const enabled = build_options.has_svcmgr;

/// How long a service that asks for the stop request has to end by itself.
const POLITE_STOP: u64 = 5 * svctab.TICKS_PER_SECOND;
/// How long to wait for a service whose session was told to end.
const FORCED_STOP: u64 = 5 * svctab.TICKS_PER_SECOND;

pub const State = enum(u8) {
    /// Not started, by `OFF` or Esc.
    off = 0,
    /// For the server or for the service of its `AFTER=`.
    waiting = 1,
    /// It runs, and has not reported yet that it is ready.
    starting = 2,
    running = 3,
    stopping = 4,
    /// Before it is started again.
    pausing = 5,
    ended = 6,
    stopped = 7,
    failed = 8,

    fn isLive(self: State) bool {
        return switch (self) {
            .starting, .running, .stopping => true,
            else => false,
        };
    }
};

const Service = struct {
    state: State = .off,
    /// Starts since the last good run, for `svctab.afterEnd`.
    retries: u8 = 0,
    /// All starts after the first one, for the list.
    restarts: u8 = 0,
    reason: svctab.Reason = .none,
    code: u16 = 0,
    /// When it was started, or when it ended.
    since: u64 = 0,
    wake_at: u64 = 0,
    /// The program has asked if it should stop, so it will notice the request.
    asks: bool = false,
    stop_asked_at: u64 = 0,
    forced_at: ?u64 = null,
    start_again: bool = false,
    log: svctab.LogRing = .{},
};

var table: svctab.Table = .{};
var services: [svctab.MAX_SERVICES]Service = @splat(.{});
var manager_log: svctab.LogRing = .{};
var manager: ?*dspchr.Process = null;
var manager_sleeps: bool = false;
var shutting_down: bool = false;
var problems: u16 = 0;

fn hasServicesFile() bool {
    return sysgen_par.readConfig().svcfn[1] != 0;
}

/// From the first key on, Esc skips the services, and the drivers in files: called
/// before `conmgr.init`.
pub fn watchForSkip() void {
    if (drvmgr.enabled) conmgr.watchEsc();
    if (hasServicesFile()) conmgr.watchEsc();
}

/// Creates the manager's process. Without a services file in the `.PAR` file
/// it only loads drivers and notes the system disk, and not even that when no loader
/// has named it.
pub fn start() void {
    if (!hasServicesFile() and !drvmgr.enabled and hal.bootSector() == null) return;
    manager = dspchr.createProcess("svcmgr", managerProc, 0) catch
        @panic("failed to create service manager process");
}

fn managerProc(_: usize) callconv(.c) void {
    while (!link_v3.isUp()) {
        stepDrivers();
        dspchr.delay(if (drvmgr.enabled) 5 else 1);
    }
    _ = skipsDrivers();
    noteSystemDisk();
    if (!hasServicesFile()) {
        while (drvmgr.enabled and !shutting_down) {
            stepDrivers();
            sleep(svctab.TICKS_PER_SECOND);
        }
        return;
    }
    if (!file_read) {
        loadFile();
        if (looked_for_drivers and (drvmgr.table.drivers.given or drvmgr.table.count > 0)) say(null, &.{"The lines about drivers come too late for the start: this file is on a drive of the server"});
    }

    const window_end = hal.ticks50Hz() + conmgr.ESC_WINDOW;
    while (table.count > 0 and hal.ticks50Hz() < window_end) dspchr.delay(1);
    const skip = conmgr.endWatchEsc();
    if (skip) problem(null, &.{"not started: Esc was pressed"});
    for (services[0..table.count], table.defs[0..table.count]) |*s, *d| {
        if (!skip and !d.options.off and !shutting_down and s.state == .off) s.state = .waiting;
    }

    while (true) {
        if (!shutting_down) stepDrivers();
        const pause = if (shutting_down) stepShutdown() else step();
        sleep(if (drvmgr.enabled) @min(pause, svctab.TICKS_PER_SECOND) else pause);
    }
}

fn sleep(ticks: u64) void {
    manager_sleeps = true;
    dspchr.delay(ticks);
    manager_sleeps = false;
}

var file_read = false;
var looked_for_drivers = false;
/// Null: Esc can still be pressed.
var drivers_skipped: ?bool = null;

/// Loads drivers for devices that need one: at the start, and for an adapter that is
/// plugged in later. The network card may be one of them, so this comes before the
/// network. The services file can say something about drivers. When it is on a drive of
/// the server, that counts only for devices that come later.
fn stepDrivers() void {
    if (!drvmgr.enabled or !drvmgr.isNeeded()) return;
    if (!looked_for_drivers and !file_read and hasServicesFile()) {
        const drive = sysgen_par.readConfig().svcfn[0];
        if (drvmgr.waitForDrive(if (drive == 0) sysdsk.drive() else drive - 1)) loadFile();
    }
    looked_for_drivers = true;
    // The stick needs longer than a key does, so nobody has to wait for that.
    _ = sysdsk.drive();
    drvmgr.load(skipsDrivers());
    netreq.resetSession() catch {};
}

fn skipsDrivers() bool {
    if (!drvmgr.enabled) return false;
    if (drivers_skipped == null) drivers_skipped = conmgr.endWatchEsc();
    return drivers_skipped.?;
}

/// Lets the manager look at the table now.
pub fn wake() void {
    if (manager_sleeps) if (manager) |p| dspchr.wakeDelayed(p);
}

fn noteSystemDisk() void {
    const letter = [_]u8{'A' + sysdsk.drive()};
    switch (sysdsk.how) {
        .not_passed => {},
        .found => say(null, &.{ "system disk ", &letter }),
        .has_copy => say(null, &.{ "system disk ", &letter, ", and another drive has a copy of it" }),
        .missing => say(null, &.{ "system disk ", &letter, ": the disk that this started from is on no drive" }),
    }
}

// --- The services file ---

fn loadFile() void {
    file_read = true;
    var fcb_name = sysgen_par.readConfig().svcfn;
    if (fcb_name[0] == 0) fcb_name[0] = sysdsk.drive() + 1;
    var tries: usize = 0;
    while (true) : (tries += 1) {
        table = .{};
        if (drvmgr.enabled) drvmgr.table = .{};
        readFile(&fcb_name) catch |err| {
            if (tries < 3) {
                dspchr.delay(svctab.TICKS_PER_SECOND);
                continue;
            }
            problem(null, &.{ "services file: ", @errorName(err) });
        };
        break;
    }
    netreq.resetSession() catch {};
}

/// For the manager's own file operations.
pub fn becomeSystem() netreq.Error!void {
    const sess = try netreq.currentSession();
    sess.user = 0;
    sess.privileged = true;
    sess.logged_on = true;
}

fn readFile(fcb_name: *const [12]u8) !void {
    try becomeSystem();

    var fcb: [36]u8 = @splat(0);
    fcb[0..12].* = fcb_name.*;
    fcb[6] |= 0x80; // read only
    if (try osntry.fOpen(&fcb) > 3) {
        var name: [16]u8 = undefined;
        problem(null, &.{ autlod.nameOf(fcb_name, &name), " not found" });
        return;
    }
    defer _ = osntry.fClose(&fcb) catch {};

    var reader: svctab.LineReader = .{};
    var line_no: usize = 0;
    while (!reader.ended and try osntry.fReadSeq(&fcb) == 0) {
        for (osntry.dmaBuf().*) |ch| {
            if (reader.feed(ch)) |line| addLine(line, &line_no);
        }
    }
    if (reader.finish()) |line| addLine(line, &line_no);
}

fn addLine(line: svctab.LineReader.Line, line_no: *usize) void {
    line_no.* += 1;
    const res = if (line.too_long) error.LineTooLong else addText(line.text);
    _ = res catch |err| {
        var buf: [20]u8 = undefined;
        const number = std.fmt.bufPrint(&buf, "{d}", .{line_no.*}) catch "?";
        problem(null, &.{ "line ", number, " skipped: ", svctab.describe(err) });
    };
}

fn addText(text: []const u8) svctab.LineError!bool {
    // Without the module LODDRV the lines about drivers say nothing.
    if (!drvmgr.enabled) return svctab.DriverTable.split(text) == null and try table.addLine(text);
    return try drvmgr.table.addLine(text) or try table.addLine(text);
}

// --- Messages ---

/// Notes a message with the time in the manager's log, and in that of service
/// `i`. It comes in parts, because one copy of this for each format string
/// would take several KB.
pub noinline fn say(i: ?usize, parts: []const []const u8) void {
    var buf: [160]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const t = osntry.currentDosDateTimeAt(hal.ticks50Hz()).time;
    for ([_]u16{ t >> 11, (t >> 5) & 0x3F, (t & 0x1F) * 2 }, ":: ") |n, sep| {
        w.writeAll(&.{ '0' + @as(u8, @intCast(n / 10)), '0' + @as(u8, @intCast(n % 10)), sep }) catch {};
    }
    if (i) |n| {
        w.writeAll(table.defs[n].name()) catch {};
        w.writeByte(' ') catch {};
    }
    for (parts) |part| w.writeAll(part) catch {};
    manager_log.write(w.buffered());
    manager_log.write("\r\n");
    if (i) |n| {
        const log = &services[n].log;
        log.write("[");
        log.write(w.buffered());
        log.write("]\r\n");
    }
}

/// As `say`, and the user hears of it before the next prompt.
pub fn problem(i: ?usize, parts: []const []const u8) void {
    say(i, parts);
    problems +|= 1;
}

/// The command interpreter asks for this before a prompt. Problems are not
/// written to a terminal by themselves, because someone may be working there.
pub fn takeNotice() ?[]const u8 {
    if (problems == 0) return null;
    const sess = netreq.currentSession() catch return null;
    if (!sess.privileged) return null;
    problems = 0;
    return "Service problem: type SERVICE or SERVICE LOG\r\n";
}

fn whyText(buf: []u8, s: *const Service) []const u8 {
    return switch (s.reason) {
        .none => "",
        .exited => if (s.code == 0) "ended by itself" else std.fmt.bufPrint(buf, "return code {d}", .{s.code}) catch "",
        .fault => "program fault",
        .not_found => "command not found",
        .no_memory => "not enough memory",
        .load_error => "can't be loaded",
        .keyboard => "it read the keyboard",
        .aborted => "aborted",
        .server_lost => "server lost",
        .stopped => "stopped",
        .other_error => "error, see its log",
    };
}

// --- Starting, ending and stopping ---

/// One look at all services. Returns the ticks until the next one is due.
fn step() u64 {
    const now = hal.ticks50Hz();
    var pause: u64 = 10 * svctab.TICKS_PER_SECOND;
    for (services[0..table.count], 0..) |*s, i| {
        if (s.state == .pausing) {
            if (now < s.wake_at) {
                pause = @min(pause, s.wake_at - now);
                continue;
            }
            s.state = .waiting;
        }
        switch (s.state) {
            .waiting => if (!link_v3.isUp()) {
                pause = @min(pause, svctab.TICKS_PER_SECOND);
            } else if (isDependencyReady(i)) {
                launch(i);
                pause = 1; // others may wait for this one
            },
            .stopping => {
                stepStop(i, now);
                pause = @min(pause, 5);
            },
            else => {},
        }
    }
    return pause;
}

fn isDependencyReady(i: usize) bool {
    const after = table.defs[i].options.after orelse return true;
    return switch (services[after].state) {
        // A command that only sets something up is ready when it is done.
        .running, .ended => true,
        else => false,
    };
}

fn launch(i: usize) void {
    const s = &services[i];
    const d = &table.defs[i];
    s.asks = false;
    s.forced_at = null;
    s.start_again = false;
    s.since = hal.ticks50Hz();
    s.state = if (d.options.ready) .starting else .running;
    say(i, &.{"started"});
    session.startService(i, d, &s.log) catch {
        serviceEnded(i, .no_memory, 0);
    };
}

/// The service's own process calls this last, when its session is gone.
pub fn serviceEnded(i: usize, reason: svctab.Reason, code: u16) void {
    const s = &services[i];
    const now = hal.ticks50Hz();
    const ran = now - s.since;
    s.since = now;
    const was_stopped = s.state == .stopping;
    s.reason = if (was_stopped) .stopped else reason;
    s.code = if (was_stopped) 0 else code;

    var buf: [24]u8 = undefined;
    const why = whyText(&buf, s);
    if (was_stopped) {
        say(i, &.{"stopped"});
        s.state = if (s.start_again and !shutting_down) .waiting else .stopped;
    } else switch (svctab.afterEnd(table.defs[i].options.restart, &s.retries, ran, reason, code, link_v3.isUp())) {
        .ended => {
            say(i, &.{"ended"});
            s.state = .ended;
        },
        .failed => {
            problem(i, &.{ "failed: ", why });
            s.state = .failed;
        },
        .retry => |ticks| {
            say(i, &.{ "ended: ", why, ", starts again" });
            s.wake_at = now + ticks;
            s.restarts +|= 1;
            s.state = if (shutting_down) .stopped else .pausing;
        },
    }
    wake();
}

fn beginStop(i: usize) void {
    const s = &services[i];
    switch (s.state) {
        .starting, .running => {
            s.state = .stopping;
            s.stop_asked_at = hal.ticks50Hz();
        },
        .waiting, .pausing => {
            s.state = .stopped;
            say(i, &.{"stopped"});
        },
        else => {},
    }
}

fn stepStop(i: usize, now: u64) void {
    const s = &services[i];
    if (s.forced_at != null) return;
    // A program that never asked would not notice: end its session at once.
    if (s.asks and now - s.stop_asked_at < POLITE_STOP) return;
    s.forced_at = now;
    if (s.asks) say(i, &.{"did not end by itself"});
    session.endService(i);
}

/// Stops the services one by one, the last one of the file first.
fn stepShutdown() u64 {
    const now = hal.ticks50Hz();
    var i = table.count;
    while (i > 0) {
        i -= 1;
        beginStop(i);
        if (services[i].state != .stopping) continue;
        stepStop(i, now);
        if (services[i].forced_at) |t| if (now - t >= FORCED_STOP) continue; // it hangs in the kernel
        return 1;
    }
    return svctab.TICKS_PER_SECOND;
}

/// Before the system goes down: ends every service, except the one that asks
/// for the shutdown.
pub fn stopAll() void {
    if (shutting_down) return;
    const self = session.currentServiceIndex();
    if (self) |i| services[i].state = .off;
    shutting_down = true;
    const deadline = hal.ticks50Hz() + svctab.MAX_SERVICES * (POLITE_STOP + FORCED_STOP);
    while (hal.ticks50Hz() < deadline) {
        var live = false;
        for (services[0..table.count]) |*s| {
            const hangs = if (s.forced_at) |t| hal.ticks50Hz() - t >= FORCED_STOP else false;
            if (s.state.isLive() and !hangs) live = true;
        }
        if (!live) return;
        wake();
        dspchr.delay(1);
    }
}

// --- System calls (`T-41 "SVCCTL  "`) ---

pub const MODULE_BASE: u8 = 64;

/// Result codes of `control`.
pub const RC_OK: u16 = 0;
pub const RC_NOT_PRIVILEGED: u16 = 1;
pub const RC_TIMEOUT: u16 = 2;
pub const RC_ALREADY: u16 = 3;
/// A driver, and there is no device that needs one.
pub const RC_NO_DEVICE: u16 = 4;
pub const RC_NONE: u16 = 0xFF;

pub const SvcEntry = extern struct {
    name: [svctab.NAME_LEN]u8 = @splat(' '),
    state: u8 = 0,
    reason: u8 = 0,
    code: u16 align(1) = 0,
    restarts: u8 = 0,
    /// Index of the service of `AFTER=`, or 0xFF.
    after: u8 = 0xFF,
    mem_mb: u16 align(1) = 0,
    /// Since the start when it runs, otherwise since the end.
    seconds: u32 align(1) = 0,
    /// Why it ended last, in words.
    why: [24]u8 = @splat(0),
    command: [84]u8 = @splat(0),
};

comptime {
    if (@sizeOf(SvcEntry) != 128) @compileError("SvcEntry must be 128 bytes");
}

pub fn fillEntry(i: usize, out: *SvcEntry) bool {
    if (i >= table.count) return false;
    const s = &services[i];
    const d = &table.defs[i];
    out.* = .{
        .state = @intFromEnum(s.state),
        .reason = @intFromEnum(s.reason),
        .code = s.code,
        .restarts = s.restarts,
        .after = d.options.after orelse 0xFF,
        .mem_mb = d.options.mem_mb,
        .seconds = if (s.since == 0) 0 else @truncate((hal.ticks50Hz() - s.since) / svctab.TICKS_PER_SECOND),
    };
    @memcpy(out.name[0..d.name().len], d.name());
    var buf: [24]u8 = undefined;
    const why = whyText(&buf, s);
    @memcpy(out.why[0..why.len], why);
    const n = @min(d.command().len, out.command.len);
    @memcpy(out.command[0..n], d.command()[0..n]);
    return true;
}

/// Starts (0), stops (1) or restarts (2) service `i`. Stopping waits until the
/// service has ended.
pub fn control(op: u8, i: usize) osntry.Error!u16 {
    if (!(try netreq.currentSession()).privileged) return RC_NOT_PRIVILEGED;
    if (i >= table.count or op > 2 or shutting_down) return RC_NONE;
    const s = &services[i];
    if (!s.state.isLive()) {
        if (op == 1) {
            if (s.state != .waiting and s.state != .pausing) return RC_ALREADY;
            beginStop(i);
            return RC_OK;
        }
        s.retries = 0;
        s.state = .waiting;
        wake();
        return RC_OK;
    }
    if (op == 0) return RC_ALREADY;

    s.start_again = (op == 2);
    s.retries = 0;
    beginStop(i);
    wake();
    const deadline = hal.ticks50Hz() + POLITE_STOP + FORCED_STOP;
    while (s.state == .stopping) {
        // A service that stops itself leaves here, because its session ends.
        try osntry.checkAbort();
        if (hal.ticks50Hz() >= deadline) return RC_TIMEOUT;
        dspchr.delay(1);
    }
    return RC_OK;
}

/// Reads the log of service `i`, or the manager's own for 0xFF.
pub fn readLog(i: u8, from: u32, out: []u8, next: *u32) ?usize {
    const log = if (i == 0xFF) &manager_log else if (i < table.count) &services[i].log else return null;
    const res = log.read(from, out);
    next.* = res.next;
    return res.n;
}

/// The calling service reports that it is ready (`ready`), or asks if it should
/// stop. Returns null when the caller is not a service.
pub fn ownStatus(ready: bool) ?bool {
    const i = session.currentServiceIndex() orelse return null;
    const s = &services[i];
    if (ready) {
        if (s.state == .starting) {
            s.state = .running;
            say(i, &.{"ready"});
            wake();
        }
    } else {
        s.asks = true;
    }
    return s.state == .stopping;
}
