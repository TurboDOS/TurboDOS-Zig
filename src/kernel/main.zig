//! TurboDOS-Zig kernel entry point (Step 1.1: Boot).
//!
//! Strictly CPU- and board-independent: communicates with hardware only through `hal`.

const std = @import("std");
const hal = @import("hal");
const sysgen_par = @import("sysgen_par.zig");

pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(msg: []const u8, ret_addr: ?usize) noreturn {
    hal.panic(msg, ret_addr);
}

fn printFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch "<fmt overflow>";
    hal.consoleWrite(s);
}

export fn kmain(boot_cpu_id: usize, boot_hw_info: usize) callconv(.c) noreturn {
    hal.init(boot_cpu_id, boot_hw_info);

    const cfg = sysgen_par.readConfig();
    if (!cfg.isValid()) {
        @panic("invalid .tdos_par configuration block");
    }

    const dtb = hal.dtbRange();
    const ram_start: u64 = hal.ramStart();
    const ram_size: u64 = hal.ramSize();
    const ram_end: u64 = ram_start + ram_size;
    const ram_mb: u64 = ram_size / (1024 * 1024);

    hal.consoleWrite("\r\n");
    printFmt("TurboDOS-Zig 0.1 ({s}, ext={s}, platform={s})\r\n", .{
        hal.arch_name,
        hal.arch_ext,
        hal.platform_name,
    });
    printFmt("DTB: RAM=0x{x}..0x{x} ({d} MiB), DTB=0x{x}+0x{x}, UART=0x{x}, TB={d} Hz\r\n", .{
        ram_start,
        ram_end,
        ram_mb,
        dtb.start,
        dtb.size,
        hal.consoleDeviceAddr(),
        hal.timebaseFrequency(),
    });
    printFmt(".tdos_par: magic={s} ver={d} DEFDID=0x{x:0>4} TPAMB={d} NMBCKT={d} CKTAST[0]=(0x{x:0>4}, {s}) AUTUSR=0x{x:0>2}\r\n", .{
        &cfg.magic,
        cfg.version,
        cfg.defdid,
        cfg.tpamb,
        cfg.nmbckt,
        cfg.cktast[0].addr,
        @tagName(cfg.cktast[0].driver),
        cfg.autusr,
    });

    // Verify 50 Hz timer interrupt advances reliably (~200 ms for 10 ticks).
    const start_ticks = hal.ticks50Hz();
    const target_ticks = start_ticks + 10;
    while (true) {
        const irq_state = hal.disableInterrupts();
        const now_ticks = hal.ticks50Hz();
        if (now_ticks >= target_ticks) {
            hal.restoreInterrupts(irq_state);
            printFmt("Timer 50Hz OK: {d} -> {d} ticks\r\n", .{ start_ticks, now_ticks });
            break;
        }
        hal.waitInterrupt();
        hal.restoreInterrupts(irq_state);
    }

    hal.consoleWrite("Console IRQ echo ready (Ctrl-D to shutdown):\r\n");

    // Interrupt-driven UART echo loop.
    while (true) {
        const irq_state = hal.disableInterrupts();
        if (hal.consoleTryRead()) |ch| {
            hal.restoreInterrupts(irq_state);
            if (ch == 0x04) {
                hal.consoleWrite("\r\nCtrl-D received, shutting down.\r\n");
                hal.shutdown();
            }
            hal.consoleWrite(&.{ch});
        } else {
            hal.waitInterrupt();
            hal.restoreInterrupts(irq_state);
        }
    }
}
