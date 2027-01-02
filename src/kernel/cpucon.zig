//! The sessions of the second core (`CPUPAN`) on this core's console: each has a screen,
//! and a key that leads there (Alt-F5 to Alt-F8), as the processors of TurboDOS 86 PC SMP
//! have (`CONVC.A`). To `conmgr` they are consoles like those of the sessions here. What
//! the second core writes goes into them, and the keys of the one in front go to the
//! second core: that is this module's process. The codes are in `con_link.zig`.
//!
//! Without the codes (a system without `CONCPU`, and every system while it starts), all of
//! it is one screen, the first.

const std = @import("std");
const hal = @import("hal");
const conmgr = @import("conmgr.zig");
const dspchr = @import("dspchr.zig");
const session = @import("session.zig");
const link = hal.second_cpu.link;

pub const enabled = hal.has_second_cpu;
pub const SCREENS: u8 = link.SCREENS;

const PORT = hal.second_cpu.CONSOLE_PORT;
const ESCAPE = 0x1D; // Ctrl-]
/// How often to look if the system there has ended, in ticks.
const LOOK_TICKS = 25;
/// The queue to the second core has 512 bytes. So many may wait there.
const UNSENT_MAX = 400;

var consoles: [SCREENS]conmgr.ConsoleState = undefined;
var me: ?*dspchr.Process = null;
/// Something has happened since the process has looked.
var woken: bool = false;
/// It is being started again: what the old system wrote is over.
var starting: bool = false;
/// It sends the codes of `con_link.zig`.
var coded: bool = false;
/// The console that has the keyboard there, and the sessions there are.
var front: u8 = 0;
var in_use: u8 = 1;
var reader: link.OutputReader = .{};
/// Where its output goes.
var target: u8 = 0;
/// Ctrl-] came before the next key.
var escaped: bool = false;
var leaving: bool = false;

/// Before the first session. The process that `proc` is comes after it.
pub fn init() void {
    if (!hal.second_cpu.isAvailable()) return;
    for (&consoles, 0..) |*con, i| {
        conmgr.initFar(con, session.MAX_SESSIONS + 1 + i, session.MAX_SESSIONS + i, wake);
    }
    hal.showSecondCpu(.off);
}

pub fn wake() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    woken = true;
    if (me) |p| dspchr.wakeDelayed(p);
}

/// Starts the second core, or starts it again. Its screens are empty then.
pub fn start() void {
    begin();
    while (@as(*const volatile bool, &starting).*) dspchr.delay(1);
}

fn begin() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    hal.second_cpu.run(false);
    while (hal.commRead(PORT) != null) {}
    starting = true;
    coded = false;
    front = 0;
    in_use = 1;
    reader = .{};
    target = 0;
    hal.second_cpu.run(true);
    wake();
}

/// The console of session `n` there, from 1. Null: there is no such session. The first one
/// is always there: with a core that rests, `select` starts it.
pub fn find(n: usize) ?*conmgr.ConsoleState {
    if (!hal.second_cpu.isAvailable() or n == 0 or n > SCREENS) return null;
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    if (n != 1 and in_use >> @intCast(n - 1) & 1 == 0) return null;
    return &consoles[n - 1];
}

/// The keyboard goes to session `n` there. The caller then shows its console.
pub fn select(n: usize) void {
    if (!hal.second_cpu.state().running) return start();
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    const screen: u8 = @intCast(n - 1);
    sendKeysLocked(); // those typed before
    if (!coded or screen == front) return;
    front = screen;
    send(&.{ link.MARK, link.sessionCode(screen) });
}

/// The one that has the keyboard there.
pub fn current() usize {
    return @as(usize, @as(*const volatile u8, &front).*) + 1;
}

/// The one that this core's console shows, if it shows one.
pub fn shown() ?*conmgr.ConsoleState {
    for (&consoles) |*con| if (conmgr.isUartAttached(con)) return con;
    return null;
}

pub fn proc(_: usize) callconv(.c) void {
    me = dspchr.currentProcess();
    var was: hal.second_cpu.State = .{};
    while (true) {
        if (starting) {
            was = .{};
            for (&consoles, 0..) |*con, i| {
                conmgr.clearFar(con);
                setInUse(@intCast(i), i == 0);
            }
            if (shown()) |con| if (con != &consoles[0]) show(0);
            starting = false;
        }
        {
            const irq = hal.disableInterrupts();
            defer hal.restoreInterrupts(irq);
            woken = false;
            sendKeysLocked();
        }
        if (leaving) {
            leaving = false;
            session.leaveSecondCpu();
        }
        const now = hal.second_cpu.state();
        const some = receive();
        if (!some and !std.meta.eql(now, was)) {
            was = now;
            const on = now.running and now.power == 0;
            hal.showSecondCpu(if (on) .on else .off);
            if (!on) conmgr.writeFar(&consoles[front], describe(now));
        }
        const irq = hal.disableInterrupts();
        defer hal.restoreInterrupts(irq);
        if (!some and !woken and !starting) dspchr.delay(LOOK_TICKS);
    }
}

fn describe(now: hal.second_cpu.State) []const u8 {
    if (!now.running) return "\r\n[CPU 2 is stopped]\r\n";
    if (now.power == hal.second_cpu.DOWN) return "\r\n[The system of CPU 2 has shut down. CPU2 START starts it again]\r\n";
    return "\r\n[The system of CPU 2 has ended with a fault. CPU2 START starts it again]\r\n";
}

fn setInUse(screen: u8, on: bool) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    conmgr.setFarInUse(&consoles[screen], on);
}

/// The keyboard there has gone to `screen`.
fn show(screen: u8) void {
    var buf: [40]u8 = undefined;
    conmgr.switchUart(&consoles[screen], banner(&buf, screen + 1));
}

pub fn banner(buf: *[40]u8, n: usize) []const u8 {
    return std.fmt.bufPrint(buf, "\r\n[Session {d} on CPU 2]\r\n", .{n}) catch "\r\n";
}

/// Takes what the second core has written. False: nothing.
fn receive() bool {
    var text: [64]u8 = undefined;
    var len: usize = 0;
    var some = false;
    for (0..1024) |_| {
        if (starting) return true;
        const b = hal.commRead(PORT) orelse break;
        some = true;
        const what = reader.next(b) orelse continue;
        if (what == .byte) {
            text[len] = what.byte;
            len += 1;
            if (len < text.len) continue;
        }
        conmgr.writeFar(&consoles[target], text[0..len]);
        len = 0;
        switch (what) {
            .byte => {},
            .select => |n| target = n,
            .clear => |n| conmgr.clearFar(&consoles[n]),
            .front => |n| {
                front = n;
                if (shown()) |con| if (con != &consoles[n]) show(n);
            },
            .sessions => |mask| {
                coded = true;
                for (0..SCREENS) |i| {
                    const bit = @as(u8, 1) << @intCast(i);
                    if ((mask ^ in_use) & bit != 0) setInUse(@intCast(i), mask & bit != 0);
                }
                in_use = mask;
            },
        }
    }
    conmgr.writeFar(&consoles[target], text[0..len]);
    return some;
}

fn send(bytes: []const u8) void {
    for (bytes) |b| _ = hal.commWrite(PORT, b);
}

/// What was typed on the console in front, and what the terminals answer.
fn sendKeysLocked() void {
    const runs = hal.second_cpu.state().running;
    for (&consoles, 0..) |*con, i| {
        const screen: u8 = @intCast(i);
        while (!runs or hal.commState(PORT).unsent < UNSENT_MAX) {
            const key = conmgr.takeFarKey(con) orelse break;
            if (conmgr.isUartAttached(con) and !isForSecond(key)) continue;
            if (!runs) continue;
            if (screen != front) {
                if (coded) send(&.{ link.MARK, link.answerCode(screen), key });
            } else if (coded and key == link.MARK) {
                send(&.{ link.MARK, link.MARK });
            } else send(&.{key});
        }
    }
}

/// Ctrl-] D goes back to this core's session, for a console without the Alt keys. Ctrl-]
/// twice sends Ctrl-], and with any other key both go there.
fn isForSecond(key: u8) bool {
    if (!escaped) {
        escaped = key == ESCAPE;
        return !escaped;
    }
    escaped = false;
    if (key == 'D' or key == 'd') {
        leaving = true;
        return false;
    }
    if (key != ESCAPE) send(&.{ESCAPE});
    return true;
}
