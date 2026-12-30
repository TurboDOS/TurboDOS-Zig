//! TurboDOS-Zig kernel entry point (Steps 1.1 & 1.2).
//!
//! Strictly CPU- and board-independent: communicates with hardware only through `hal`.

const std = @import("std");
const build_options = @import("build_options");
const hal = @import("hal");
const sysgen_par = @import("sysgen_par.zig");
const memmgr = @import("memmgr.zig");
const dspchr = @import("dspchr.zig");
const link_v3 = @import("link_v3.zig");

pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(msg: []const u8, ret_addr: ?usize) noreturn {
    hal.panic(msg, ret_addr);
}

fn printFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch "<fmt overflow>";
    hal.consoleWrite(s);
}

var console_rx_sem: dspchr.Semaphore = dspchr.Semaphore.init(0);

fn onConsoleRx() void {
    console_rx_sem.signal();
}

fn consoleEchoProc(_: usize) callconv(.c) void {
    // Verify 50 Hz timer interrupt advances reliably (~200 ms for 10 ticks).
    const start_ticks = hal.ticks50Hz();
    dspchr.delay(10);
    const now_ticks = hal.ticks50Hz();
    printFmt("Timer 50Hz OK: {d} -> {d} ticks\r\n", .{ start_ticks, now_ticks });

    hal.setInterruptHandler(.console_rx, onConsoleRx);
    hal.consoleWrite("Console IRQ echo ready (Ctrl-D to shutdown):\r\n");

    // Interrupt-driven UART echo loop backed by `dspchr` semaphore.
    while (true) {
        if (hal.consoleTryRead()) |ch| {
            if (ch == 0x04) {
                hal.consoleWrite("\r\nCtrl-D received, shutting down.\r\n");
                hal.shutdown();
            }
            hal.consoleWrite(&.{ch});
        } else {
            console_rx_sem.wait();
        }
    }
}

export fn kmain(boot_cpu_id: usize, boot_hw_info: usize) callconv(.c) noreturn {
    hal.init(boot_cpu_id, boot_hw_info);

    const cfg = sysgen_par.readConfig();
    if (!cfg.isValid()) {
        @panic("invalid .tdos_par configuration block");
    }

    const dtb = hal.dtbRange();
    const ram_mb = hal.ramSize() / (1024 * 1024);

    hal.consoleWrite("\r\n");
    printFmt("TurboDOS-Zig 0.1 ({s}, ext={s}, platform={s})\r\n", .{
        hal.arch_name,
        hal.arch_ext,
        hal.platform_name,
    });
    printFmt("DTB: RAM=0x{x}..0x{x} ({d} MiB), DTB=0x{x}+0x{x}, UART=0x{x}, TB={d} Hz\r\n", .{
        hal.ramStart(),
        hal.ramStart() + hal.ramSize(),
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

    memmgr.init();
    dspchr.init();

    if (build_options.test_dspchr) {
        const dspchr_test = @import("dspchr_test.zig");
        _ = dspchr.createProcess("dspchr_test", dspchr_test.runnerProc, 0) catch
            @panic("failed to create dspchr_test process");
    } else if (build_options.test_link) {
        const link_test = @import("link_test.zig");
        _ = dspchr.createProcess("link_test", link_test.runnerProc, 0) catch
            @panic("failed to create link_test process");
    } else {
        if (build_options.has_cktvio and hal.linkAvailable()) {
            link_v3.init(.{
                .par_node = cfg.cktast[0].addr,
                .default_peer_node = cfg.defdid,
            });
            link_v3.start();
        }
        _ = dspchr.createProcess("console", consoleEchoProc, 0) catch
            @panic("failed to create console process");
    }

    dspchr.start();
}
