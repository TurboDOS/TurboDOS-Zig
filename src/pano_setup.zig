//! Setup program of the Pano Logic G1: chooses where TurboDOS starts from, the
//! network or a USB stick, once or as the default, and starts it from a stick.
//! `zig build pano-setup` makes `pano-setup.bin`.
//!
//! It lies in the flash next to the FPGA's design. The start program in the FPGA
//! (`monitor/start.c` of the FPGA project) copies it to 0x40F00000 and calls it, when
//! the Pano's button was touched or the saved default is the stick. It has the USB
//! drivers of the kernel, without the kernel: no interrupts, and two processes that
//! give the CPU to each other, the USB bus and the program.

const std = @import("std");
const isp1760 = @import("drivers/isp1760.zig");
const usb_bus = @import("drivers/usb_bus.zig");
const usb_kbd = @import("drivers/usb_kbd.zig");
const usb_msc = @import("drivers/usb_msc.zig");
const flash = @import("drivers/pano_flash.zig");
const fat = @import("platform/pano_g1/fat_read.zig");

const SYS = 0xF000_0000;
const CONSOLE = 0xF000_1000;
const VGA = 0xF000_7000;
const FLASH = 0xF000_E000;
const USB = 0xF004_0000;
const COLS = 80;
const ROWS = 30;

const FILE = "OSMASTERSYS";
/// Seconds without a key until it goes on by itself, and for a stick to appear.
const PATIENCE = 60;
const STICK_TIME = 15;

/// The saved default, in a block of the flash of its own. The start program reads it too.
const SETTING = 0xD0000;
const MAGIC = "PanoBOOT".*;
const Place = enum(u32) { network = 0, usb = 1, _ };
const Setting = extern struct { magic: [8]u8, place: Place, check: u32 };

/// Why the start program calls.
/// `failed`: the system from the stick was no good.
const Reason = enum(u32) { usb = 1, asked = 2, failed = 3, _ };

inline fn reg(addr: usize) *volatile u32 {
    return @ptrFromInt(addr);
}

// The entry, called as a C function: `u32 setup(u32 reason, u8 *kernel, u32 max)`.
comptime {
    asm (
        \\.section .text.entry, "ax", @progbits
        \\.global setup_entry
        \\setup_entry:
        \\    addi sp, sp, -64
        \\    sw ra, 0(sp)
        \\    sw s0, 4(sp)
        \\    sw s1, 8(sp)
        \\    sw s2, 12(sp)
        \\    sw s3, 16(sp)
        \\    sw s4, 20(sp)
        \\    sw s5, 24(sp)
        \\    sw s6, 28(sp)
        \\    sw s7, 32(sp)
        \\    sw s8, 36(sp)
        \\    sw s9, 40(sp)
        \\    sw s10, 44(sp)
        \\    sw s11, 48(sp)
        \\    la t0, __bss_start
        \\    la t1, __bss_end
        \\1:  bgeu t0, t1, 2f
        \\    sw zero, 0(t0)
        \\    addi t0, t0, 4
        \\    j 1b
        \\2:  mv s0, sp
        \\    la sp, main_stack + 8192
        \\    call setupMain
        \\    mv sp, s0
        \\    lw ra, 0(sp)
        \\    lw s0, 4(sp)
        \\    lw s1, 8(sp)
        \\    lw s2, 12(sp)
        \\    lw s3, 16(sp)
        \\    lw s4, 20(sp)
        \\    lw s5, 24(sp)
        \\    lw s6, 28(sp)
        \\    lw s7, 32(sp)
        \\    lw s8, 36(sp)
        \\    lw s9, 40(sp)
        \\    lw s10, 44(sp)
        \\    lw s11, 48(sp)
        \\    addi sp, sp, 64
        \\    ret
        \\.text
        \\bus_start:
        \\    call busProcess
        \\    j bus_start
    );
}

export var main_stack: [8192]u8 align(16) = undefined;
var bus_stack: [8192]u8 align(16) = undefined;

/// ra, sp, s0 to s11, as `arch/riscv/switch.S` has them.
const Context = [14]usize;
var main_context: Context = undefined;
var bus_context: Context = undefined;
extern fn context_switch(from: *Context, to: *const Context) callconv(.c) void;
extern const bus_start: u8;

/// `switch.S` also has the start of a kernel process, which isn't used here.
export fn dspchr_process_exit() callconv(.c) noreturn {
    while (true) {}
}

// Time, in ticks of 1/50 s

var tick_length: u32 = 0;
var last_tick: u32 = 0;
var ticks: u32 = 0;
var usb_on = false;

fn now() u32 {
    return reg(SYS + 0x100).*;
}

/// What interrupts do in the kernel. Then the USB bus may go on.
fn idle() void {
    while (now() -% last_tick >= tick_length) {
        last_tick +%= tick_length;
        ticks +%= 1;
        usb_bus.tick();
    }
    if (usb_on and pendingLines() & 1 << 3 != 0) isp1760.handleInterrupt();
    context_switch(&main_context, &bus_context);
}

/// The lines that are up, of VexRiscv's machine mode mask. They interrupt nothing here.
fn pendingLines() u32 {
    return asm volatile ("csrr %[ret], 0xFC0"
        : [ret] "=r" (-> u32),
    );
}

fn setLines(mask: u32) void {
    asm volatile ("csrw 0xBC0, %[mask]"
        :
        : [mask] "r" (mask),
    );
}

fn noInterrupts() usize {
    return 0;
}
fn asBefore(_: usize) void {}
fn nothing() void {}

const irq: usb_bus.IrqOps = .{ .disable = noInterrupts, .restore = asBefore };

fn usbReset(on: bool) void {
    reg(SYS + 0x18).* = if (on) 0 else 3;
}

fn usbInterrupt(on: bool) void {
    usb_on = on;
}

fn busDelay(n: u64) void {
    const start = ticks;
    while (true) {
        context_switch(&bus_context, &main_context);
        if (ticks -% start >= @as(u32, @truncate(n))) return;
    }
}

export fn busProcess() callconv(.c) void {
    usb_bus.run();
}

fn waitForDisk(_: usize) void {
    idle();
}

fn startUsb() void {
    isp1760.init(USB, .{ .irq = irq, .reset = usbReset, .enableInterrupt = usbInterrupt });
    usb_kbd.init(.{ .irq = irq, .typed = typed });
    usb_msc.init(.{ .irq = irq, .wake = nothing });
    usb_msc.setWaitHandler(waitForDisk);
    usb_bus.init(&isp1760.host, &.{ &usb_kbd.driver, &usb_msc.driver }, busDelay);
    bus_context = @splat(0);
    bus_context[0] = @intFromPtr(&bus_start);
    bus_context[1] = @intFromPtr(&bus_stack) + bus_stack.len;
    setLines(1 << 3);
}

fn stopUsb() void {
    setLines(0);
    usb_on = false;
    usbReset(true);
}

// Keys

var key: u8 = 0;

fn typed(bytes: []const u8) void {
    // Not the codes of the cursor keys
    if (bytes.len == 1) key = bytes[0];
}

/// The last key from the USB keyboard or the JTAG console, or 0.
fn takeKey() u8 {
    if (reg(CONSOLE + 20).* & 1 != 0) key = @truncate(reg(CONSOLE).*);
    defer key = 0;
    return std.ascii.toUpper(key);
}

// Messages, on the screen and the JTAG console

var row: u32 = 0;
var col: u32 = 0;

// Of the letters, as in `monitor/start.c` and the last line of `pano_vga.zig`
const GREY = 0x0700;
const WHITE = 0x0F00;
const YELLOW = 0x0B00;
const BAR = 0x4F00;
var colour: u32 = GREY;

/// An empty screen with the title.
fn title() void {
    for (0..ROWS) |r| clearRow(@intCast(r));
    for (0..COLS) |i| reg(VGA + 0x1000 + 4 * i).* = BAR | ' ';
    row = 0;
    col = 1;
    colour = BAR;
    print("TurboDOS setup on the Pano G1\n\n");
    colour = GREY;
}

/// What a line is about, and then the rest in the second column.
fn label(text: []const u8) void {
    if (col > 1) print("\n");
    colour = GREY;
    print(text);
    while (col < 13) put(' ');
    colour = WHITE;
}

/// Above the next menu: what has happened.
var notice: []const u8 = "";

fn clearRow(r: u32) void {
    for (0..COLS) |i| reg(VGA + 0x1000 + 4 * (r * COLS + i)).* = 0x0720;
}

fn put(c: u8) void {
    while (reg(CONSOLE + 20).* & 0x20 == 0) {}
    reg(CONSOLE).* = c;
    if (c == '\n') {
        col = 1; // as the text of the title
        row = if (row + 1 == ROWS) 0 else row + 1;
        clearRow(row);
    } else if (c != '\r') {
        if (col < COLS) reg(VGA + 0x1000 + 4 * (row * COLS + col)).* = colour | @as(u32, c);
        col += 1;
    }
}

fn print(text: []const u8) void {
    for (text) |c| {
        if (c == '\n') put('\r');
        put(c);
    }
}

fn led(colours: u32) void {
    reg(SYS + 0x14).* = colours;
}
const RED = 1;
const GREEN = 2;
const BLUE = 4;

// The default

fn readDefault() Place {
    var page: [flash.PAGE]u8 align(4) = undefined;
    flash.read(SETTING, &page);
    const s: *const Setting = @ptrCast(&page);
    if (!std.mem.eql(u8, &s.magic, &MAGIC) or s.check != ~@backingInt(s.place)) return .network;
    return if (s.place == .usb) .usb else .network;
}

fn waitForFlash() bool {
    const start = ticks;
    while (flash.isBusy()) {
        idle();
        if (ticks -% start > 10 * 50) return false;
    }
    return true;
}

fn saveDefault(place: Place) bool {
    var page: [flash.PAGE]u8 align(4) = @splat(0xFF);
    const s: *Setting = @ptrCast(&page);
    s.* = .{ .magic = MAGIC, .place = place, .check = ~@backingInt(place) };
    flash.allowChanges(true);
    defer flash.allowChanges(false);
    return flash.erase(SETTING) and waitForFlash() and flash.program(SETTING, &page) and waitForFlash() and readDefault() == place;
}

// The stick

fn readDisk(lba: u32, buf: []u8) error{DiskError}!void {
    usb_msc.readSectors(0, lba, buf.len / usb_msc.SECTOR, buf) catch return error.DiskError;
}

var reader: fat.Reader = .{ .read = readDisk };
var loaded: u32 = 0;

fn step() void {
    loaded +%= 1;
    if (loaded % 16 == 0) put('.');
}

fn hasStick() bool {
    return usb_msc.info(0).?.sector_count != 0;
}

/// The size of the system that is in memory now, or null.
fn load(out: []u8) ?u32 {
    led(BLUE);
    title();
    label("USB stick");
    print("Looking for it");
    const start = ticks;
    var shown: u32 = 0;
    while (!hasStick()) {
        idle();
        const seconds = (ticks -% start) / 50;
        if (seconds >= STICK_TIME) {
            notice = "There is no USB stick";
            return null;
        }
        if (seconds != shown) put('.');
        shown = seconds;
    }
    print(", found");
    label("System");
    print("OSMASTER.SYS ");
    reader.fat_at = 0;
    return reader.load(FILE, out, step) catch |err| {
        notice = switch (err) {
            error.NoVolume => "The stick has no FAT volume",
            error.NoFile => "The stick has no OSMASTER.SYS",
            error.TooLong => "The file is too long",
            error.Damaged => "The directory of the stick is damaged",
            error.DiskError => "The stick can't be read",
        };
        return null;
    };
}

fn nameOf(place: Place) []const u8 {
    return if (place == .usb) "USB stick" else "network";
}

fn menu(default: Place) void {
    title();
    if (notice.len != 0) {
        colour = YELLOW;
        print(notice);
        print("\n\n");
        notice = "";
    }
    item("1", "Start from the network", "OSSLAVEG.SYS of the server");
    item("2", "Start from the USB stick", "OSMASTER.SYS of the stick");
    item("D", "Change the default", "");
    print("now: ");
    print(nameOf(default));
    print("\n\n> ");
}

fn item(letter: []const u8, text: []const u8, more: []const u8) void {
    if (col > 1) print("\n");
    colour = YELLOW;
    print(letter);
    colour = WHITE;
    print("   ");
    print(text);
    while (col < 33) put(' ');
    colour = GREY;
    print(more);
}

/// Returns 0 to start from the network, or the size of the system from the stick.
export fn setupMain(reason: Reason, kernel: [*]u8, max: u32) callconv(.c) u32 {
    tick_length = reg(SYS + 8).* / 50;
    last_tick = now();
    title();
    _ = flash.init(FLASH);
    startUsb();
    defer stopUsb();
    const out = kernel[0..max];
    // Where it goes by itself
    var next: Place = readDefault();
    if (reason == .usb) {
        if (load(out)) |size| return size;
    }
    if (reason != .asked) next = .network;
    while (true) {
        led(if (reason != .asked) RED else BLUE);
        menu(readDefault());
        const start = ticks;
        const choice: Place = while (true) {
            idle();
            switch (takeKey()) {
                '1' => break .network,
                '2' => break .usb,
                'D' => {
                    const other: Place = if (readDefault() == .usb) .network else .usb;
                    led(RED | GREEN);
                    print("Saving: don't switch off ...");
                    notice = if (saveDefault(other)) "The new default is saved" else "Saving the default FAILED";
                    next = other;
                    menu(readDefault());
                },
                else => if (ticks -% start >= PATIENCE * 50) {
                    print("No key was pressed");
                    break next;
                },
            }
        };
        print("\n\n");
        if (choice != .usb) return 0;
        if (load(out)) |size| return size;
        next = .network;
    }
}

pub const panic = std.debug.FullPanic(onPanic);

fn onPanic(msg: []const u8, _: ?usize) noreturn {
    led(RED);
    print("\nSETUP: ");
    print(msg);
    while (true) {}
}
