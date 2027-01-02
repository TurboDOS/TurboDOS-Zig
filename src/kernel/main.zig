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
const netmgr = @import("netmgr.zig");
const netreq = @import("netreq.zig");
const vfs = @import("vfs.zig");
const conmgr = @import("conmgr.zig");
const lod386 = @import("lod386.zig");
const osntry = @import("osntry.zig");
const cmdint = @import("cmdint.zig");
const session = @import("session.zig");
const svcmgr = @import("svcmgr.zig");
const cpucon = @import("cpucon.zig");
const autlod = @import("autlod.zig");
const netfrm = @import("netfrm.zig");
const usrsup = @import("usrsup.zig");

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
var console_tx_sem: dspchr.Semaphore = dspchr.Semaphore.init(0);
var console_tx_armed: bool = false;

fn onConsoleRx() void {
    console_rx_sem.signal();
}

fn onConsoleTx() void {
    if (console_tx_sem.count < 0 or console_tx_armed) {
        console_tx_armed = false;
        console_tx_sem.signal();
    }
}

fn waitConsoleTx() void {
    const irq = hal.disableInterrupts();
    if (hal.consoleTxReady()) {
        hal.restoreInterrupts(irq);
        return;
    }
    console_tx_armed = true;
    hal.restoreInterrupts(irq);
    console_tx_sem.wait();
}

fn driverProc(_: usize) callconv(.c) void {
    if (hal.driver_process) |run| run(dspchr.delay);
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

const user_hal_mem: osntry.UserMem = .{
    .isValidUserRange = hal.isValidUserRange,
    .copyFromUser = hal.copyFromUser,
    .copyToUser = hal.copyToUser,
};

fn onUserSyscall(func: usize, a0: usize, a1: usize, a2: usize) hal.SyscallResult {
    netreq.setInProgramCall(true);
    const outcome = if (lod386.enabled and lod386.isRunning())
        lod386.dispatchSyscall(@truncate(func), @truncate(a0))
    else
        osntry.dispatchSyscall(func, a0, a1, a2, user_hal_mem);
    netreq.setInProgramCall(false);
    switch (outcome) {
        .ok => |val| {
            conmgr.checkAttention() catch return .aborted;
            return .{ .continue_with_result = @bitCast(val) };
        },
        .terminated => return .{ .exit = osntry.lastReturnCode() },
        .aborted => return .aborted,
    }
}

fn onUserTick() bool {
    conmgr.checkAttention() catch return false;
    dspchr.yieldUser();
    conmgr.checkAttention() catch return false;
    return true;
}

fn printSignOn(cfg: *const sysgen_par.SysConfig) void {
    const dtb = hal.dtbRange();
    const ram_start: u64 = hal.ramPhysStart();
    const ram_size: u64 = hal.ramSize();
    const ram_end: u64 = ram_start + ram_size;
    const ram_mb: u64 = hal.ramInstalled() / (1024 * 1024);

    hal.consoleWrite("\r\n");
    if (hal.startScreen()) |on| {
        printFmt("TurboDOS-Zig 0.1 on the {s}\r\n\r\nCPU         {d} of {d}, RISC-V ({s})\r\nMemory      {d} MB\r\n", .{
            on.machine, on.cpu, on.cpus, hal.arch_name, ram_mb,
        });
        return;
    }
    printFmt("TurboDOS-Zig 0.1 ({s}, ext={s}, platform={s})\r\n", .{
        hal.arch_name,
        hal.arch_ext,
        hal.platform_name,
    });
    printFmt(hal.hw_info_name ++ ": RAM=0x{x}..0x{x} ({d} MiB), DTB=0x{x}+0x{x}, UART=0x{x}, TB={d} Hz\r\n", .{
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
}

export fn kmain(boot_cpu_id: usize, boot_hw_info: usize) callconv(.c) noreturn {
    hal.init(boot_cpu_id, boot_hw_info);

    const cfg = sysgen_par.readConfig();
    if (!cfg.isValid()) {
        @panic("invalid .tdos_par configuration block");
    }

    printSignOn(&cfg);

    memmgr.init();
    hal.mmuSetPageAllocator(memmgr.allocUserPages, memmgr.freePages);
    if (build_options.has_conpic) hal.setPictureMemory(memmgr.allocUserPages, memmgr.freePages, @as(usize, cfg.picmb) * (1024 * 1024 / memmgr.PAGE_SIZE));
    dspchr.init();
    @import("commgr.zig").init();
    if (build_options.has_disk) {
        const blkdev = @import("blkdev.zig");
        blkdev.init();
    }
    hal.setInterruptHandler(.console_tx, onConsoleTx);
    hal.setTxWaitHandler(waitConsoleTx);
    hal.setSyscallHandler(onUserSyscall);
    hal.setUserTickHandler(onUserTick);

    if (build_options.test_dspchr) {
        const dspchr_test = @import("dspchr_test.zig");
        _ = dspchr.createProcess("dspchr_test", dspchr_test.runnerProc, 0) catch
            @panic("failed to create dspchr_test process");
    } else if (build_options.test_link) {
        const link_test = @import("link_test.zig");
        _ = dspchr.createProcess("link_test", link_test.runnerProc, 0) catch
            @panic("failed to create link_test process");
    } else if (build_options.test_netreq) {
        const netreq_test = @import("netreq_test.zig");
        _ = dspchr.createProcess("netreq_test", netreq_test.runnerProc, 0) catch
            @panic("failed to create netreq_test process");
    } else if (build_options.test_blk) {
        const blk_test = @import("blk_test.zig");
        _ = dspchr.createProcess("blk_test", blk_test.runnerProc, 0) catch
            @panic("failed to create blk_test process");
    } else if (!build_options.has_network or (build_options.has_circuit and hal.linkAvailable())) {
        if (build_options.has_network) {
            link_v3.init(.{
                .par_node = cfg.cktast[0].addr,
                .default_peer_node = cfg.defdid,
            });
            if (netfrm.enabled) link_v3.other_frame_hook = netfrm.onFrame;
            link_v3.start();
            netmgr.init();
            if (usrsup.enabled) netmgr.request_hook = usrsup.onRequest;
            netmgr.start();
        }
        netreq.init();
        vfs.init();
        osntry.initSystem();
        if (svcmgr.enabled) svcmgr.watchForSkip();
        autlod.watchForSkip();
        conmgr.init(cfg.atnchr);
        session.init();
        if (cpucon.enabled) cpucon.init();
        const s1 = session.create() catch @panic("failed to create primary session");
        conmgr.attachUart(&s1.console, cfg.atnchr);
        const proc = dspchr.createProcess("cmdint", cmdint.shellProc, 0) catch
            @panic("failed to create cmdint process");
        session.attachProcess(s1, proc);
        _ = dspchr.createProcess("attend", session.attentionProc, 0) catch
            @panic("failed to create attention process");
        if (cpucon.enabled and hal.second_cpu.isAvailable()) {
            _ = dspchr.createProcess("cpu2", cpucon.proc, 0) catch
                @panic("failed to create process for the second core's console");
        }
        if (svcmgr.enabled) svcmgr.start();
    } else {
        _ = dspchr.createProcess("console", consoleEchoProc, 0) catch
            @panic("failed to create console process");
    }

    if (hal.driver_process != null) {
        _ = dspchr.createProcess("driver", driverProc, 0) catch
            @panic("failed to create driver process");
    }

    dspchr.start();
}
