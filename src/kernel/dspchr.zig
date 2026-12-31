//! TurboDOS Process Dispatcher (`DSPCHR`)
//!
//! Non-preemptive cooperative kernel dispatcher matching TurboDOS `DSPCHR`:
//! - All dispatcher state lives in a single `Dispatcher` struct (Phase 2 SMP ready).
//! - Context switches occur only in `wait()`, `delay()`, and process exit.
//! - Interrupts are masked while modifying ready/wait/delay queues or semaphores.
//! - `Semaphore.signal()`, `MessageNode.send()`, and `onTick()` are ISR-safe.

const std = @import("std");
const hal = @import("hal");
const memmgr = @import("memmgr.zig");

pub const Error = error{
    OutOfMemory,
    OutOfPollSlots,
    NoFreeProcessId,
};

pub const ProcessState = enum {
    ready,
    running,
    waiting,
    delayed,
    exited,
};

pub const Process = struct {
    id: u8 = 0,
    name: [16]u8 = @splat(0),
    name_len: u8 = 0,
    state: ProcessState = .ready,
    is_idle: bool = false,
    ctx: hal.Context = .{},
    stack_base: usize = 0,
    wake_tick: u64 = 0,
    session_ctx: ?*anyopaque = null,
    user_mmu: ?hal.UserMmu = null,
    fp_state: ?*hal.UserFpState = null,
    in_user_mode: bool = false,
    user_rsp0: usize = 0,
    q_next: ?*Process = null,
    q_prev: ?*Process = null,
    all_next: ?*Process = null,
    all_prev: ?*Process = null,

    pub fn nameSlice(self: *const Process) []const u8 {
        return self.name[0..self.name_len];
    }
};

const ProcessQueue = struct {
    head: ?*Process = null,
    tail: ?*Process = null,
    len: usize = 0,

    fn isEmpty(self: *const ProcessQueue) bool {
        return self.head == null;
    }

    fn pushBack(self: *ProcessQueue, proc: *Process) void {
        proc.q_next = null;
        proc.q_prev = self.tail;
        if (self.tail) |t| {
            t.q_next = proc;
        } else {
            self.head = proc;
        }
        self.tail = proc;
        self.len += 1;
    }

    fn popFront(self: *ProcessQueue) ?*Process {
        const first = self.head orelse return null;
        self.head = first.q_next;
        if (self.head) |h| {
            h.q_prev = null;
        } else {
            self.tail = null;
        }
        first.q_next = null;
        first.q_prev = null;
        self.len -= 1;
        return first;
    }

    fn remove(self: *ProcessQueue, proc: *Process) void {
        if (proc.q_prev) |p| {
            p.q_next = proc.q_next;
        } else {
            self.head = proc.q_next;
        }
        if (proc.q_next) |n| {
            n.q_prev = proc.q_prev;
        } else {
            self.tail = proc.q_prev;
        }
        proc.q_next = null;
        proc.q_prev = null;
        self.len -= 1;
    }
};

pub const PollFn = *const fn (ctx: usize) void;
pub const ProcessExitHook = *const fn (pid: u8) void;
const MAX_POLLS: usize = 32;

const PollSlot = struct {
    func: ?PollFn = null,
    ctx: usize = 0,
};

const MsgItem = struct {
    next: ?*MsgItem = null,
    payload: *anyopaque,
};

pub const Dispatcher = struct {
    started: bool = false,
    next_pid: u8 = 1,
    current: ?*Process = null,
    idle_proc: ?*Process = null,
    pending_exit: ?*Process = null,
    ready_queue: ProcessQueue = .{},
    preempt_queue: ProcessQueue = .{},
    delay_queue: ProcessQueue = .{},
    all_head: ?*Process = null,
    all_tail: ?*Process = null,
    polls: [MAX_POLLS]PollSlot = @splat(.{}),
    active_polls: usize = 0,
    process_exit_hook: ?ProcessExitHook = null,
    switch_count: u64 = 0,
    idle_wfi_count: u64 = 0,
    proc_pool: memmgr.Pool(Process) = .{},
    msg_item_pool: memmgr.Pool(MsgItem) = .{},

    fn linkAllProcsLocked(self: *Dispatcher, proc: *Process) void {
        proc.all_next = null;
        proc.all_prev = self.all_tail;
        if (self.all_tail) |t| {
            t.all_next = proc;
        } else {
            self.all_head = proc;
        }
        self.all_tail = proc;
    }

    fn unlinkAllProcsLocked(self: *Dispatcher, proc: *Process) void {
        if (proc.all_prev) |p| {
            p.all_next = proc.all_next;
        } else {
            self.all_head = proc.all_next;
        }
        if (proc.all_next) |n| {
            n.all_prev = proc.all_prev;
        } else {
            self.all_tail = proc.all_prev;
        }
        proc.all_next = null;
        proc.all_prev = null;
    }

    fn reapExitedLocked(self: *Dispatcher) void {
        if (self.pending_exit) |dead| {
            if (dead != self.current) {
                self.pending_exit = null;
                if (dead.stack_base != 0) {
                    memmgr.freeStack(dead.stack_base);
                    dead.stack_base = 0;
                }
                self.proc_pool.free(dead);
            }
        }
    }

    /// Runs registered poll routines with interrupts enabled so slow polls never
    /// delay UART or 50 Hz timer ticks. Caller MUST hold interrupts disabled on
    /// entry; interrupts are disabled again before returning.
    fn runPollsLocked(self: *Dispatcher) void {
        if (self.active_polls == 0) return;
        for (0..MAX_POLLS) |i| {
            const slot = self.polls[i];
            if (slot.func) |f| {
                hal.enableInterrupts();
                f(slot.ctx);
                _ = hal.disableInterrupts();
            }
        }
    }

    fn hasRunnableLocked(self: *const Dispatcher) bool {
        return !self.ready_queue.isEmpty() or !self.preempt_queue.isEmpty();
    }

    fn popNextRunnableLocked(self: *Dispatcher) ?*Process {
        return self.ready_queue.popFront() orelse self.preempt_queue.popFront();
    }

    /// Picks the next runnable process (or idle) and performs a context switch.
    /// Caller MUST hold interrupts disabled and have already placed `current`
    /// onto its target queue (or left `idle_proc` off `ready_queue`).
    fn dispatchLocked(self: *Dispatcher) void {
        self.runPollsLocked();

        const curr = self.current.?;
        const next = self.popNextRunnableLocked() orelse self.idle_proc.?;

        if (next == curr) {
            curr.state = .running;
            return;
        }

        if (curr.stack_base != 0) {
            if (!memmgr.checkStackCanary(curr.stack_base)) {
                @panic("dspchr: stack canary corrupted before context switch");
            }
            if (!memmgr.checkStackHeadroom(curr.stack_base, memmgr.STACK_MIN_HEADROOM)) {
                @panic("dspchr: kernel stack nearly full before context switch");
            }
        }

        next.state = .running;
        self.current = next;
        self.switch_count += 1;
        switchUserContextLocked(curr, next);
        hal.contextSwitch(&curr.ctx, &next.ctx);

        // Resumed back in `curr`.
        self.reapExitedLocked();
    }
};

fn switchUserContextLocked(curr: *Process, next: *Process) void {
    if (curr.in_user_mode) {
        curr.user_rsp0 = hal.getKernelRsp0();
        if (curr.fp_state) |fp| {
            hal.fpSave(fp);
        }
    }
    hal.mmuSwitchUser(next.user_mmu);
    if (next.in_user_mode) {
        if (next.user_rsp0 != 0) {
            hal.setKernelRsp0(next.user_rsp0);
        }
        if (next.fp_state) |fp| {
            hal.fpRestore(fp);
        } else {
            hal.fpClear();
        }
    }
}

/// Phase 1 single-CPU dispatcher instance (becomes per-CPU in Phase 2 SMP).
pub var disp: Dispatcher = .{};

pub const Semaphore = struct {
    count: isize = 0,
    waiters: ProcessQueue = .{},

    pub fn init(initial_count: isize) Semaphore {
        return .{ .count = initial_count };
    }

    /// `WAIT#`: decrements count; blocks in FIFO order if count < 0.
    pub fn wait(self: *Semaphore) void {
        const irq = hal.disableInterrupts();
        defer hal.restoreInterrupts(irq);

        self.count -= 1;
        if (self.count >= 0) return;

        const curr = disp.current orelse @panic("Semaphore.wait called before dispatcher start");
        if (curr.is_idle) @panic("idle process cannot wait on semaphore");

        curr.state = .waiting;
        self.waiters.pushBack(curr);
        disp.dispatchLocked();
    }

    /// `SIGNAL#`: increments count and wakes longest-waiting process (FIFO).
    /// Safe to call from ISRs.
    pub fn signal(self: *Semaphore) void {
        const irq = hal.disableInterrupts();
        defer hal.restoreInterrupts(irq);

        self.count += 1;
        if (self.waiters.popFront()) |waiter| {
            waiter.state = .ready;
            disp.ready_queue.pushBack(waiter);
        }
    }
};

pub const MessageNode = struct {
    sem: Semaphore = Semaphore.init(0),
    head: ?*MsgItem = null,
    tail: ?*MsgItem = null,

    /// `SNDMSG#`: appends `msg` to the FIFO queue and signals the semaphore.
    /// Safe to call from ISRs.
    pub fn send(self: *MessageNode, msg: *anyopaque) Error!void {
        const item = disp.msg_item_pool.alloc() orelse return error.OutOfMemory;
        item.* = .{
            .next = null,
            .payload = msg,
        };

        const irq = hal.disableInterrupts();
        if (self.tail) |t| {
            t.next = item;
        } else {
            self.head = item;
        }
        self.tail = item;
        hal.restoreInterrupts(irq);

        self.sem.signal();
    }

    /// `RCVMSG#`: waits until a message is queued and returns it in FIFO order.
    pub fn receive(self: *MessageNode) *anyopaque {
        self.sem.wait();

        const irq = hal.disableInterrupts();
        const item = self.head orelse @panic("MessageNode.receive: empty queue after semaphore wait");
        self.head = item.next;
        if (self.head == null) {
            self.tail = null;
        }
        hal.restoreInterrupts(irq);

        const payload = item.payload;
        disp.msg_item_pool.free(item);
        return payload;
    }
};

fn isPidInUseLocked(pid: u8) bool {
    var cur = disp.all_head;
    while (cur) |p| {
        if (p.id == pid) return true;
        cur = p.all_next;
    }
    return false;
}

fn allocPidLocked() Error!u8 {
    var candidate = disp.next_pid;
    if (candidate == 0) candidate = 1;
    var attempts: usize = 0;
    while (attempts < 255) : (attempts += 1) {
        if (!isPidInUseLocked(candidate)) {
            var next = candidate +% 1;
            if (next == 0) next = 1;
            disp.next_pid = next;
            return candidate;
        }
        candidate +%= 1;
        if (candidate == 0) candidate = 1;
    }
    return error.NoFreeProcessId;
}

fn spawnProcess(name: []const u8, entry: hal.ProcessEntry, arg: usize, is_idle: bool, queue_ready: bool) Error!*Process {
    const proc = disp.proc_pool.alloc() orelse return error.OutOfMemory;
    errdefer disp.proc_pool.free(proc);

    const stack = memmgr.allocStack() orelse return error.OutOfMemory;
    errdefer memmgr.freeStack(stack.base);

    var name_buf: [16]u8 = @splat(0);
    const copy_len: usize = @min(name.len, name_buf.len);
    @memcpy(name_buf[0..copy_len], name[0..copy_len]);

    proc.* = .{
        .id = 0,
        .name = name_buf,
        .name_len = @intCast(copy_len),
        .state = .ready,
        .is_idle = is_idle,
        .stack_base = stack.base,
    };
    hal.contextInit(&proc.ctx, stack.top, entry, arg);

    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    const pid = try allocPidLocked();
    proc.id = pid;
    disp.reapExitedLocked();
    disp.linkAllProcsLocked(proc);
    if (queue_ready) {
        disp.ready_queue.pushBack(proc);
    }
    return proc;
}

pub fn init() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    hal.setInterruptHandler(.timer, null);
    disp = .{};
}

/// `CRPROC#`: creates a process with a canary-guarded stack and queues it on `ready_queue`.
pub fn createProcess(name: []const u8, entry: hal.ProcessEntry, arg: usize) Error!*Process {
    return spawnProcess(name, entry, arg, false, true);
}

fn idleLoop(_: usize) callconv(.c) void {
    while (true) {
        const irq = hal.disableInterrupts();
        disp.reapExitedLocked();
        if (disp.hasRunnableLocked()) {
            disp.dispatchLocked();
            hal.restoreInterrupts(irq);
            continue;
        }
        disp.runPollsLocked();
        if (disp.hasRunnableLocked()) {
            disp.dispatchLocked();
            hal.restoreInterrupts(irq);
            continue;
        }
        if (disp.active_polls == 0) {
            disp.idle_wfi_count += 1;
            hal.waitInterrupt();
        }
        hal.restoreInterrupts(irq);
    }
}

/// Timer ISR hook: wakes delayed processes whose `wake_tick` has elapsed.
pub fn onTick() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    if (!disp.started) return;
    const now = hal.ticks50Hz();

    var cur = disp.delay_queue.head;
    while (cur) |proc| {
        const next = proc.q_next;
        if (now >= proc.wake_tick) {
            disp.delay_queue.remove(proc);
            proc.state = .ready;
            disp.ready_queue.pushBack(proc);
        }
        cur = next;
    }
}

/// Starts the dispatcher, creating the idle process, hooking the 50 Hz timer,
/// and switching into the first runnable process. Never returns.
pub fn start() noreturn {
    const idle = spawnProcess("idle", idleLoop, 0, true, false) catch
        @panic("dspchr: failed to allocate idle process");

    const irq = hal.disableInterrupts();
    disp.idle_proc = idle;
    disp.started = true;
    hal.setInterruptHandler(.timer, onTick);

    const first = disp.ready_queue.popFront() orelse idle;
    first.state = .running;
    disp.current = first;
    disp.switch_count += 1;

    var boot_dummy_ctx: hal.Context = .{};
    hal.contextSwitch(&boot_dummy_ctx, &first.ctx);
    _ = irq;

    while (true) {
        hal.waitInterrupt();
    }
}

/// `DELAY#`: `0` yields once (round-robin); `> 0` sleeps until `ticks50Hz() >= wake_tick`.
pub fn delay(ticks: u64) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    const curr = disp.current orelse @panic("dspchr.delay called before start");
    if (curr.is_idle) @panic("idle process cannot call delay");

    if (ticks == 0) {
        curr.state = .ready;
        disp.ready_queue.pushBack(curr);
    } else {
        curr.wake_tick = hal.ticks50Hz() + ticks;
        curr.state = .delayed;
        disp.delay_queue.pushBack(curr);
    }
    disp.dispatchLocked();
}

/// Yields a preempted user-mode process into the lower-priority `preempt_queue`
/// so I/O-woken kernel and interactive processes (`ready_queue`) always run
/// ahead of compute-bound user loops, while multiple compute-bound user loops
/// share the CPU fairly in FIFO round-robin order.
pub fn yieldUser() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    const curr = disp.current orelse @panic("dspchr.yieldUser called before start");
    if (curr.is_idle) @panic("idle process cannot call yieldUser");

    curr.state = .ready;
    disp.preempt_queue.pushBack(curr);
    disp.dispatchLocked();
}

/// `LNKPOL#`: registers a poll routine invoked on every dispatch cycle.
pub fn linkPoll(func: PollFn, ctx: usize) Error!void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    for (&disp.polls) |slot| {
        if (slot.func == func and slot.ctx == ctx) return;
    }
    for (&disp.polls) |*slot| {
        if (slot.func == null) {
            slot.* = .{ .func = func, .ctx = ctx };
            disp.active_polls += 1;
            return;
        }
    }
    return error.OutOfPollSlots;
}

/// `UNLINK#`: removes a registered poll routine.
pub fn unlinkPoll(func: PollFn, ctx: usize) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    for (&disp.polls) |*slot| {
        if (slot.func == func and slot.ctx == ctx) {
            slot.* = .{};
            if (disp.active_polls > 0) {
                disp.active_polls -= 1;
            }
        }
    }
}

pub fn setProcessExitHook(hook: ?ProcessExitHook) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    disp.process_exit_hook = hook;
}

/// Verifies that no live process's kernel stack canary was overwritten.
pub fn checkAllStacks() bool {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    var cur = disp.all_head;
    while (cur) |proc| {
        if (proc.stack_base != 0) {
            if (!memmgr.checkStackCanary(proc.stack_base)) {
                return false;
            }
        }
        cur = proc.all_next;
    }
    return true;
}

pub fn switchCount() u64 {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return disp.switch_count;
}

pub fn idleWfiCount() u64 {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return disp.idle_wfi_count;
}

pub fn readyCount() usize {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return disp.ready_queue.len + disp.preempt_queue.len;
}

pub fn currentPid() u8 {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    if (disp.current) |proc| return proc.id;
    return 0;
}

pub fn currentProcess() ?*Process {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return disp.current;
}

pub fn currentSessionCtx() ?*anyopaque {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return if (disp.current) |p| p.session_ctx else null;
}

pub fn setCurrentSessionCtx(ctx: ?*anyopaque) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    if (disp.current) |p| {
        p.session_ctx = ctx;
    }
}

pub fn setProcessSessionCtx(proc: *Process, ctx: ?*anyopaque) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    proc.session_ctx = ctx;
}

pub fn setCurrentUserMmu(ummu: ?hal.UserMmu) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    if (disp.current) |curr| {
        curr.user_mmu = ummu;
    }
    hal.mmuSwitchUser(ummu);
}

pub fn setCurrentUserMode(in_user: bool, fp_state: ?*hal.UserFpState) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    if (disp.current) |curr| {
        curr.in_user_mode = in_user;
        curr.fp_state = fp_state;
        if (!in_user) {
            curr.user_rsp0 = 0;
        }
    }
}

pub fn wakeDelayed(proc: *Process) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    if (proc.state == .delayed) {
        disp.delay_queue.remove(proc);
        proc.state = .ready;
        disp.ready_queue.pushBack(proc);
    }
}

export fn dspchr_process_exit() callconv(.c) noreturn {
    _ = hal.disableInterrupts();
    const curr = disp.current orelse @panic("dspchr_process_exit with no current process");
    if (curr.is_idle) @panic("idle process exited");

    if (curr.stack_base != 0 and !memmgr.checkStackCanary(curr.stack_base)) {
        @panic("stack canary corrupted on process exit");
    }

    disp.reapExitedLocked();
    disp.unlinkAllProcsLocked(curr);
    if (disp.process_exit_hook) |hook| {
        hook(curr.id);
    }
    curr.state = .exited;
    disp.pending_exit = curr;

    const next = disp.popNextRunnableLocked() orelse disp.idle_proc.?;
    next.state = .running;
    disp.current = next;
    disp.switch_count += 1;

    switchUserContextLocked(curr, next);
    hal.contextSwitch(&curr.ctx, &next.ctx);
    unreachable;
}

comptime {
    _ = &dspchr_process_exit;
}
