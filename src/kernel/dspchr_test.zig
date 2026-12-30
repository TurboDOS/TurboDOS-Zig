//! Exhaustive Step 1.2 Dispatcher & Memory Manager self-test (`-Dtest_dspchr=true`).
//!
//! Verifies all Step 1.2 acceptance gates on both RV64 and RV32:
//! 1. Semaphore FIFO wakeup order (A -> B -> C) + counting behavior.
//! 2. `delay(ticks)` accuracy within +/- 1 tick against `hal.ticks50Hz()`.
//! 3. `MessageNode` send/receive FIFO across two processes with 256 B `MsgBuf`s.
//! 4. `linkPoll` runs at dispatch, signals once, and `unlinkPoll`s cleanly.
//! 5. Idle machine sits in `wfi` across a 10-tick sleep with no runnable tasks.
//! 6. 100,000 context switches between two yielding processes + `checkAllStacks()`.
//! 7. Poll routine runs continuously while idle (`wfi` skipped when `active_polls > 0`).
//! 8. Unique PID allocation across 300 spawns while a sleeper process stays alive.
//! 9. Clean SBI shutdown with `DSPCHR_TEST_PASS`.

const std = @import("std");
const hal = @import("hal");
const memmgr = @import("memmgr.zig");
const dspchr = @import("dspchr.zig");

fn printFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch "<fmt overflow>";
    hal.consoleWrite(s);
}

fn require(cond: bool, msg: []const u8) void {
    if (!cond) {
        hal.consoleWrite("\r\nDSPCHR_TEST_FAIL: ");
        hal.consoleWrite(msg);
        hal.consoleWrite("\r\n");
        @panic(msg);
    }
}

// --- Test 1 state: Semaphore FIFO ---
var fifo_sem: dspchr.Semaphore = dspchr.Semaphore.init(0);
var fifo_done: dspchr.Semaphore = dspchr.Semaphore.init(0);
var wake_log: [3]u8 = @splat(0);
var wake_idx: usize = 0;

fn fifoWaiter(tag: usize) callconv(.c) void {
    fifo_sem.wait();
    const irq = hal.disableInterrupts();
    if (wake_idx < wake_log.len) {
        wake_log[wake_idx] = @truncate(tag);
        wake_idx += 1;
    }
    hal.restoreInterrupts(irq);
    fifo_done.signal();
}

// --- Test 3 state: MessageNode FIFO ---
const MSG_COUNT: usize = 5;
var msg_node: dspchr.MessageNode = .{};
var sender_done: dspchr.Semaphore = dspchr.Semaphore.init(0);

fn msgSender(_: usize) callconv(.c) void {
    var i: usize = 0;
    while (i < MSG_COUNT) : (i += 1) {
        const buf = memmgr.allocMsgBuf() orelse @panic("allocMsgBuf failed");
        buf[0] = @intCast(i);
        buf[1] = 0xA0 +% @as(u8, @intCast(i));
        buf[memmgr.MSG_BUF_SIZE - 1] = @intCast(255 - i);
        msg_node.send(buf) catch @panic("MessageNode.send failed");
        if (i == 2) {
            dspchr.delay(0);
        }
    }
    sender_done.signal();
}

// --- Test 4 state: Poll routine ---
const POLL_CTX_MAGIC: usize = 0x5A5A;
var poll_sem: dspchr.Semaphore = dspchr.Semaphore.init(0);
var poll_calls: usize = 0;

fn testPollRoutine(ctx: usize) void {
    require(ctx == POLL_CTX_MAGIC, "poll ctx mismatch");
    poll_calls += 1;
    poll_sem.signal();
    dspchr.unlinkPoll(testPollRoutine, ctx);
}

// --- Test 6 state: 100,000 context switches ---
const SWITCH_ITERS_EACH: usize = 50_000;
var yield_done: dspchr.Semaphore = dspchr.Semaphore.init(0);
var ping_count: usize = 0;
var pong_count: usize = 0;

fn pingProc(_: usize) callconv(.c) void {
    var i: usize = 0;
    while (i < SWITCH_ITERS_EACH) : (i += 1) {
        ping_count += 1;
        dspchr.delay(0);
    }
    yield_done.signal();
}

fn pongProc(_: usize) callconv(.c) void {
    var i: usize = 0;
    while (i < SWITCH_ITERS_EACH) : (i += 1) {
        pong_count += 1;
        dspchr.delay(0);
    }
    yield_done.signal();
}

// --- Test 7 state: Continuous poll while idle ---
const FAST_POLL_CTX: usize = 0x7777;
var fast_poll_calls: usize = 0;

fn fastPollRoutine(ctx: usize) void {
    require(ctx == FAST_POLL_CTX, "fast poll ctx mismatch");
    fast_poll_calls += 1;
}

// --- Test 8 state: Unique PID allocation ---
var sleeper_stop: dspchr.Semaphore = dspchr.Semaphore.init(0);
var sleeper_done: dspchr.Semaphore = dspchr.Semaphore.init(0);
var short_done: dspchr.Semaphore = dspchr.Semaphore.init(0);

fn sleeperProc(_: usize) callconv(.c) void {
    sleeper_stop.wait();
    sleeper_done.signal();
}

fn shortLivedProc(_: usize) callconv(.c) void {
    short_done.signal();
}

pub fn runnerProc(_: usize) callconv(.c) void {
    const mm = memmgr.stats();
    printFmt("MEMMGR: managed=0x{x}..0x{x}, pages={d} free={d}, bitmap=0x{x} ({d} pg)\r\n", .{
        mm.managed_start,
        mm.ram_end,
        mm.total_pages,
        mm.free_pages,
        mm.bitmap_start,
        mm.bitmap_pages,
    });

    // Gate 1: Semaphore FIFO wakeup order (A -> B -> C) + counting
    wake_log = @splat(0);
    wake_idx = 0;
    _ = dspchr.createProcess("waiterA", fifoWaiter, 'A') catch @panic("create waiterA");
    _ = dspchr.createProcess("waiterB", fifoWaiter, 'B') catch @panic("create waiterB");
    _ = dspchr.createProcess("waiterC", fifoWaiter, 'C') catch @panic("create waiterC");
    dspchr.delay(0); // let A, B, C run and block in order A, B, C

    require(fifo_sem.count == -3, "expected 3 waiters blocked on fifo_sem");
    fifo_sem.signal();
    fifo_sem.signal();
    fifo_sem.signal();
    fifo_done.wait();
    fifo_done.wait();
    fifo_done.wait();
    require(wake_idx == 3 and std.mem.eql(u8, &wake_log, "ABC"), "semaphore FIFO order mismatch");

    // Counting check: 2 signals before 2 waits must not block
    fifo_sem.signal();
    fifo_sem.signal();
    require(fifo_sem.count == 2, "counting semaphore increment mismatch");
    fifo_sem.wait();
    fifo_sem.wait();
    require(fifo_sem.count == 0, "counting semaphore decrement mismatch");
    hal.consoleWrite("[1/8] Semaphore FIFO (A->B->C) & counting: PASS\r\n");

    // Gate 2: delay(ticks) accuracy within +/- 1 tick
    dspchr.delay(1); // align near tick boundary
    const t5_start = hal.ticks50Hz();
    dspchr.delay(5);
    const dt5 = hal.ticks50Hz() - t5_start;
    require(dt5 >= 4 and dt5 <= 6, "delay(5) out of +/-1 tick tolerance");

    const t10_start = hal.ticks50Hz();
    dspchr.delay(10);
    const dt10 = hal.ticks50Hz() - t10_start;
    require(dt10 >= 9 and dt10 <= 11, "delay(10) out of +/-1 tick tolerance");
    printFmt("[2/8] Delay accuracy (delay(5)={d}, delay(10)={d}): PASS\r\n", .{ dt5, dt10 });

    // Gate 3: MessageNode send/receive FIFO between two processes
    _ = dspchr.createProcess("sender", msgSender, 0) catch @panic("create sender");
    var idx: usize = 0;
    while (idx < MSG_COUNT) : (idx += 1) {
        const raw = msg_node.receive();
        const buf: *memmgr.MsgBuf = @ptrCast(@alignCast(raw));
        require(buf[0] == @as(u8, @intCast(idx)), "MessageNode seq mismatch");
        require(buf[1] == (0xA0 +% @as(u8, @intCast(idx))), "MessageNode payload mismatch");
        require(buf[memmgr.MSG_BUF_SIZE - 1] == @as(u8, @intCast(255 - idx)), "MessageNode tail mismatch");
        memmgr.freeMsgBuf(buf);
    }
    sender_done.wait();
    hal.consoleWrite("[3/8] MessageNode FIFO send/receive (5x256B): PASS\r\n");

    // Gate 4: linkPoll runs at dispatch, signals once, unlinkPoll removes cleanly
    poll_calls = 0;
    dspchr.linkPoll(testPollRoutine, POLL_CTX_MAGIC) catch @panic("linkPoll failed");
    poll_sem.wait();
    var y: usize = 0;
    while (y < 5) : (y += 1) {
        dspchr.delay(0);
    }
    dspchr.delay(2);
    require(poll_calls == 1, "poll routine ran more or less than once");
    hal.consoleWrite("[4/8] linkPoll/unlinkPoll single-shot dispatch: PASS\r\n");

    // Gate 5: Idle machine sits in WFI while sleeping 10 ticks with no runnable tasks
    dspchr.delay(1); // ensure helper processes finished exiting
    require(dspchr.readyCount() == 0, "expected no other runnable tasks during idle test");
    const wfi_before = dspchr.idleWfiCount();
    dspchr.delay(10);
    const wfi_delta = dspchr.idleWfiCount() - wfi_before;
    require(wfi_delta >= 8 and wfi_delta <= 25, "idle WFI count outside expected range for 10 ticks");
    printFmt("[5/8] Idle WFI sleep (10 ticks, wfi_delta={d}): PASS\r\n", .{wfi_delta});

    // Gate 6: 100,000 context switches + checkAllStacks + page allocator round-trip
    const pages_before = memmgr.freePageCount();
    const test_pages = memmgr.allocPages(4) orelse @panic("allocPages(4) failed");
    const pages_addr = @intFromPtr(test_pages);
    require((pages_addr & (memmgr.PAGE_SIZE - 1)) == 0, "allocPages(4) not 4KB aligned");
    const dtb = hal.dtbRange();
    if (dtb.size > 0) {
        require(pages_addr + 4 * memmgr.PAGE_SIZE <= dtb.start or pages_addr >= dtb.start + dtb.size, "allocPages overlapped DTB");
    }
    test_pages[0] = 0x5A;
    test_pages[4 * memmgr.PAGE_SIZE - 1] = 0xA5;
    require(test_pages[0] == 0x5A and test_pages[4 * memmgr.PAGE_SIZE - 1] == 0xA5, "allocPages memory RW check failed");
    memmgr.freePages(test_pages, 4);
    require(memmgr.freePageCount() == pages_before, "freePages leak detected");

    ping_count = 0;
    pong_count = 0;
    const sw_before = dspchr.switchCount();
    _ = dspchr.createProcess("ping", pingProc, 0) catch @panic("create ping");
    _ = dspchr.createProcess("pong", pongProc, 0) catch @panic("create pong");
    yield_done.wait();
    yield_done.wait();
    const sw_delta = dspchr.switchCount() - sw_before;

    require(ping_count == SWITCH_ITERS_EACH and pong_count == SWITCH_ITERS_EACH, "ping/pong count mismatch");
    require(sw_delta >= 100_000, "fewer than 100,000 context switches");
    require(dspchr.checkAllStacks(), "stack canary corrupted");
    printFmt("[6/8] 100k switches (delta={d}) & stack canaries intact: PASS\r\n", .{sw_delta});

    // Gate 7: Poll routine speed while idle (must NOT block in WFI when active_polls > 0)
    dspchr.delay(1);
    require(dspchr.readyCount() == 0, "expected no other runnable tasks during fast poll test");
    fast_poll_calls = 0;
    const wfi_poll_before = dspchr.idleWfiCount();
    dspchr.linkPoll(fastPollRoutine, FAST_POLL_CTX) catch @panic("linkPoll fast failed");
    dspchr.delay(5);
    dspchr.unlinkPoll(fastPollRoutine, FAST_POLL_CTX);
    const wfi_poll_delta = dspchr.idleWfiCount() - wfi_poll_before;
    require(fast_poll_calls > 200, "poll routine ran too few times while idle");
    require(wfi_poll_delta == 0, "idle executed WFI while poll routine was active");
    printFmt("[7/8] Poll while idle (calls={d}, wfi_delta={d}): PASS\r\n", .{ fast_poll_calls, wfi_poll_delta });

    // Gate 8: Unique PID allocation across 300 short-lived processes while sleeper stays alive
    const sleeper = dspchr.createProcess("sleeper", sleeperProc, 0) catch @panic("create sleeper");
    const sleeper_pid = sleeper.id;
    require(sleeper_pid != 0, "sleeper PID must be non-zero");

    var spawn_i: usize = 0;
    while (spawn_i < 300) : (spawn_i += 1) {
        const p = dspchr.createProcess("short", shortLivedProc, 0) catch @panic("create short");
        require(p.id != 0, "short PID must be non-zero");
        require(p.id != sleeper_pid, "sleeper PID was reassigned to short-lived process");
        short_done.wait();
        dspchr.delay(0);
    }
    require(sleeper.id == sleeper_pid, "sleeper PID changed");
    sleeper_stop.signal();
    sleeper_done.wait();
    require(dspchr.checkAllStacks(), "stack canary corrupted after PID wrap test");
    printFmt("[8/8] Unique PID allocation (sleeper={d}, 300 spawns): PASS\r\n", .{sleeper_pid});

    hal.consoleWrite("DSPCHR_TEST_PASS\r\n");
    hal.shutdown();
}
