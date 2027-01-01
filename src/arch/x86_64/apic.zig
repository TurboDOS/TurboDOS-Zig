//! The interrupt controller in the CPU (local APIC), for a PC that a UEFI has
//! started. Nobody has set up the old 8259 and 8254 there, and which lines the
//! devices have is only in the ACPI tables. So only the timer of the APIC is
//! used: it interrupts often, and the board looks at its devices each time.
//! Written from the AMD64 manual, volume 2, chapter 16.

const cpu = @import("cpu.zig");

const MSR_BASE: u32 = 0x1B;
const BASE_ENABLED: u64 = 1 << 11;
const BASE_X2: u64 = 1 << 10;
const MSR_X2: u32 = 0x800;

// Registers, from the base. In x2APIC mode they are MSRs, 16 bytes each.
const TPR: u32 = 0x80;
const EOI: u32 = 0xB0;
const SPURIOUS: u32 = 0xF0;
const LVT_TIMER: u32 = 0x320;
/// Thermal, performance, LINT0, LINT1 and error.
const LVT_OTHERS = [_]u32{ 0x330, 0x340, 0x350, 0x360, 0x370 };
const TIMER_INITIAL: u32 = 0x380;
const TIMER_CURRENT: u32 = 0x390;
const TIMER_DIVIDE: u32 = 0x3E0;

const SOFTWARE_ENABLE: u32 = 1 << 8;
const MASKED: u32 = 1 << 16;
const PERIODIC: u32 = 1 << 17;
const DIVIDE_BY_16: u32 = 3;

/// The I/O APIC that all PCs have at this address. Its registers are reached
/// through two others.
pub const IO_APIC: u64 = 0xFEC0_0000;

var regs: ?usize = null;
var on = false;

pub const Error = error{ NoApic, NoTimer };

fn read(offset: u32) u32 {
    if (regs) |base| return @as(*volatile u32, @ptrFromInt(base + offset)).*;
    return @truncate(cpu.readMsr(MSR_X2 + (offset >> 4)));
}

fn write(offset: u32, val: u32) void {
    if (regs) |base| {
        @as(*volatile u32, @ptrFromInt(base + offset)).* = val;
    } else cpu.writeMsr(MSR_X2 + (offset >> 4), val);
}

/// `vector` comes `hz` times a second when interrupts are on. `spurious` may come
/// without a cause, and then needs no `endOfInterrupt`. Its low four bits are 1.
pub fn start(vector: u8, spurious: u8, hz: u32, tsc_hz: u64, mapMmio: *const fn (phys: u64, len: u32) ?usize) Error!void {
    if (!cpu.hasApic() or tsc_hz == 0) return error.NoApic;
    var base = cpu.readMsr(MSR_BASE);
    if (base & BASE_ENABLED == 0) {
        base |= BASE_ENABLED;
        cpu.writeMsr(MSR_BASE, base);
    }
    regs = if (base & BASE_X2 != 0) null else mapMmio(base & 0x000F_FFFF_FFFF_F000, 0x400) orelse return error.NoApic;
    write(SPURIOUS, SOFTWARE_ENABLE | spurious);
    for (LVT_OTHERS) |lvt| write(lvt, MASKED);
    write(TPR, 0);

    write(LVT_TIMER, MASKED | vector);
    write(TIMER_DIVIDE, DIVIDE_BY_16);
    write(TIMER_INITIAL, 0xFFFF_FFFF);
    const from = cpu.readTsc();
    const wait = tsc_hz / 100;
    while (cpu.readTsc() -% from < wait) asm volatile ("pause");
    const counted = 0xFFFF_FFFF - read(TIMER_CURRENT);
    const count: u32 = @intCast(@as(u64, counted) * 100 / hz);
    if (count == 0) return error.NoTimer;
    write(LVT_TIMER, PERIODIC | vector);
    write(TIMER_INITIAL, count);
    on = true;
}

pub fn endOfInterrupt() void {
    if (on) write(EOI, 0);
}

/// Masks all lines of the I/O APIC, should the firmware have left one on.
pub fn silenceLines(base: usize) void {
    const select: *volatile u32 = @ptrFromInt(base);
    const window: *volatile u32 = @ptrFromInt(base + 0x10);
    select.* = 1;
    const version = window.*;
    if (version == 0 or version == 0xFFFF_FFFF) return;
    for (0..@min((version >> 16 & 0xFF) + 1, 240)) |line| {
        select.* = @intCast(0x10 + 2 * line);
        window.* = window.* | MASKED;
    }
}
