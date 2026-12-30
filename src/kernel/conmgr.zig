//! TurboDOS Console Manager (`CONMGR`) & Input Line Editor (`INPLN`).
//!
//! Strictly CPU- and board-independent: uses only `hal`, `dspchr`, and `netreq`.
//! - Interrupt-driven console RX via `hal.setInterruptHandler(.console_rx, ...)`
//!   and `dspchr.Semaphore` (zero polling loops).
//! - TurboDOS Attention (`ATNCHR`, default `0x13` Ctrl-S) handling (`ATTEND`):
//!   when `ATNCHR` arrives, records `atn_pending = true` without dropping keys
//!   in the ISR; `checkAttention()` rings bell (`0x07`) and suspends until
//!   `Ctrl-Q`/`Ctrl-P`/`Ctrl-L` (resume) or `Ctrl-C` (flush type-ahead & abort).
//! - Back-pressure: stops draining hardware RX when `conmgr`'s ring is full so
//!   `uart16550` masks `ERBFI` and QEMU holds back pasted input without loss.
//! - `INPLN` line editor (`BS`/`DEL`, `Ctrl-U`/`Ctrl-X`, `CR`/`LF`, echo).
//! - Registers console disk-error prompt (`Retry, Ignore, Abort?`) with `netreq`.

const std = @import("std");
const hal = @import("hal");
const dspchr = @import("dspchr.zig");
const netreq = @import("netreq.zig");
const domgr = @import("domgr.zig");
const cmdint = @import("cmdint.zig");
const vterm = @import("vterm.zig");

pub const Error = error{
    Aborted,
    EndOfInput,
};

const RX_CAP: usize = 256;
const RX_MASK: usize = RX_CAP - 1;

var primary_vterm: vterm.VTerm = .{};
var atn_pending: bool = false;
var attending: bool = false;
var abort_requested: bool = false;
var last_was_cr: bool = false;
var col_cnt: u8 = 0;

var rx_buf: [RX_CAP]u8 = @splat(0);
var rx_head: usize = 0;
var rx_tail: usize = 0;
var rx_sem: dspchr.Semaphore = dspchr.Semaphore.init(0);
var atn_sem: dspchr.Semaphore = dspchr.Semaphore.init(0);

fn pushRxLocked(ch: u8) bool {
    const next = (rx_head + 1) & RX_MASK;
    if (next == rx_tail) {
        return false;
    }
    rx_buf[rx_head] = ch;
    rx_head = next;
    rx_sem.signal();
    return true;
}

fn popRxLocked() ?u8 {
    if (rx_tail == rx_head) return null;
    const ch = rx_buf[rx_tail];
    rx_tail = (rx_tail + 1) & RX_MASK;
    return ch;
}

fn triggerAbortLocked() void {
    abort_requested = true;
    atn_pending = false;
    rx_head = 0;
    rx_tail = 0;
    // Wake any blocked console reader immediately, then reset semaphore count.
    while (rx_sem.count < 0) {
        rx_sem.signal();
    }
    rx_sem.count = 0;
}

fn signalAttentionWakeupLocked() void {
    if (attending) {
        atn_sem.signal();
    } else if (rx_sem.count <= 0) {
        rx_sem.signal();
    }
}

fn syncHardwareAttentionLocked() void {
    const eff_atn = primary_vterm.effectiveAttentionChar();
    hal.setAttentionChar(eff_atn);
    if (eff_atn == null) {
        atn_pending = false;
        attending = false;
    }
}

/// Drains available hardware RX bytes into `conmgr`'s ring buffer, stopping as
/// soon as `rx_buf` is full so `uart16550` applies RX back-pressure without
/// dropping bytes. Recognizes `ATNCHR` without swallowing subsequent keys in
/// the ISR (`checkAttention()` / `attend()` handles them in process context).
/// Caller MUST hold interrupts disabled.
fn drainHardwareRxLocked() void {
    const eff_atn = primary_vterm.effectiveAttentionChar();
    while (true) {
        if (eff_atn != null) {
            if (hal.takeAttentionFlag()) {
                atn_pending = true;
                signalAttentionWakeupLocked();
                break;
            }
            if (atn_pending) {
                if (attending) {
                    atn_sem.signal();
                }
                break;
            }
        } else {
            _ = hal.takeAttentionFlag();
        }
        const next = (rx_head + 1) & RX_MASK;
        if (next == rx_tail) {
            // Buffer full: stop draining so uart16550 masks ERBFI for back-pressure.
            break;
        }
        const ch = hal.consoleTryRead() orelse break;
        if (eff_atn) |atn_ch| {
            if (ch == atn_ch) {
                atn_pending = true;
                signalAttentionWakeupLocked();
                break;
            }
        }
        _ = pushRxLocked(ch);
    }
}

fn onConsoleRx() void {
    drainHardwareRxLocked();
}

pub fn init(atnchr: u8) void {
    const irq = hal.disableInterrupts();
    primary_vterm = .{ .atn_char = atnchr };
    atn_pending = false;
    attending = false;
    abort_requested = false;
    last_was_cr = false;
    col_cnt = 0;
    rx_head = 0;
    rx_tail = 0;
    rx_sem = dspchr.Semaphore.init(0);
    atn_sem = dspchr.Semaphore.init(0);
    syncHardwareAttentionLocked();
    hal.setInterruptHandler(.console_rx, onConsoleRx);
    drainHardwareRxLocked();
    hal.restoreInterrupts(irq);

    netreq.setDiskErrorHandler(diskErrorPrompt);
}

pub fn getStatus() vterm.ConCtlStatus {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return primary_vterm.fillStatus();
}

pub fn setProgramMode(mode: vterm.ConsoleMode) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    primary_vterm.setProgramMode(mode);
    syncHardwareAttentionLocked();
}

pub fn clearProgramMode() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    primary_vterm.clearProgramMode();
    syncHardwareAttentionLocked();
}

pub fn setSessionMode(mode: vterm.ConsoleMode) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    primary_vterm.setSessionMode(mode);
    syncHardwareAttentionLocked();
}

pub fn setAttentionChar(ch: u8) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    primary_vterm.setAttentionChar(ch);
    syncHardwareAttentionLocked();
}

fn readAttendKey() u8 {
    while (true) {
        const irq = hal.disableInterrupts();
        _ = hal.takeAttentionFlag();
        if (hal.consoleTryRead()) |ch| {
            hal.restoreInterrupts(irq);
            return ch;
        }
        atn_sem.count = 0;
        hal.restoreInterrupts(irq);
        atn_sem.wait();
    }
}

/// TurboDOS `ATTEND`: checks for `abort_requested` or pending `ATNCHR`.
/// When `atn_pending` is set, rings the bell (`0x07`) and suspends the calling
/// process waiting on raw console input until `Ctrl-Q`/`Ctrl-P`/`Ctrl-L`
/// resumes or `Ctrl-C` flushes type-ahead and aborts.
pub fn checkAttention() Error!void {
    while (true) {
        const irq = hal.disableInterrupts();
        drainHardwareRxLocked();
        if (abort_requested) {
            hal.restoreInterrupts(irq);
            return error.Aborted;
        }
        if (primary_vterm.effectiveAttentionChar() == null) {
            hal.restoreInterrupts(irq);
            return;
        }
        if (!atn_pending) {
            hal.restoreInterrupts(irq);
            return;
        }
        attending = true;
        hal.restoreInterrupts(irq);

        writeByte(0x07);

        while (true) {
            const ch = readAttendKey();
            switch (ch) {
                0x11, 0x10, 0x0C => {
                    // Ctrl-Q (resume), Ctrl-P / Ctrl-L (printer toggle stubs)
                    const irq2 = hal.disableInterrupts();
                    atn_pending = false;
                    attending = false;
                    drainHardwareRxLocked();
                    hal.restoreInterrupts(irq2);
                    return;
                },
                0x03 => {
                    // Ctrl-C: clear attention, flush type-ahead, cancel do-files/lines, abort
                    const irq2 = hal.disableInterrupts();
                    attending = false;
                    triggerAbortLocked();
                    while (hal.consoleTryRead() != null) {}
                    hal.restoreInterrupts(irq2);
                    domgr.cancelAll();
                    cmdint.clearSavedLines();
                    return error.Aborted;
                },
                else => {
                    writeByte(0x07);
                },
            }
        }
    }
}

pub fn isAbortRequested() bool {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    drainHardwareRxLocked();
    return abort_requested;
}

pub fn clearAbort() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    abort_requested = false;
    atn_pending = false;
    attending = false;
    _ = hal.takeAttentionFlag();
}

pub fn setAbortRequested() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    attending = false;
    triggerAbortLocked();
}

pub fn hasInput() bool {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    drainHardwareRxLocked();
    if (abort_requested or atn_pending) return false;
    return rx_tail != rx_head;
}

pub fn tryReadChar() ?u8 {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    drainHardwareRxLocked();
    if (abort_requested or atn_pending) return null;
    if (popRxLocked()) |ch| {
        if (rx_sem.count > 0) {
            rx_sem.count -= 1;
        }
        drainHardwareRxLocked();
        return ch;
    }
    return null;
}

pub fn readChar() Error!u8 {
    while (true) {
        try checkAttention();

        {
            const irq = hal.disableInterrupts();
            drainHardwareRxLocked();
            if (abort_requested) {
                hal.restoreInterrupts(irq);
                return error.Aborted;
            }
            if (atn_pending) {
                hal.restoreInterrupts(irq);
                continue;
            }
            if (popRxLocked()) |ch| {
                if (rx_sem.count > 0) {
                    rx_sem.count -= 1;
                }
                drainHardwareRxLocked();
                if (!primary_vterm.isRawPassthrough() and ch == 0x03 and (domgr.isActive() or cmdint.hasPendingOrSaved())) {
                    triggerAbortLocked();
                    while (hal.consoleTryRead() != null) {}
                    hal.restoreInterrupts(irq);
                    domgr.cancelAll();
                    cmdint.clearSavedLines();
                    return error.Aborted;
                }
                hal.restoreInterrupts(irq);
                return ch;
            }
            rx_sem.count = 0;
            hal.restoreInterrupts(irq);
        }

        if (domgr.isActive()) {
            return domgr.nextChar();
        }

        rx_sem.wait();
    }
}

/// Reads one raw byte (`0x00..0xFF`) without `.DO` diversion or `Ctrl-C`/`ATNCHR`
/// interception when `primary_vterm.isRawPassthrough()` is active; otherwise
/// delegates to `readChar()`.
pub fn readRawByte() Error!u8 {
    if (!primary_vterm.isRawPassthrough()) {
        return readChar();
    }
    while (true) {
        try checkAttention();
        {
            const irq = hal.disableInterrupts();
            drainHardwareRxLocked();
            if (abort_requested) {
                hal.restoreInterrupts(irq);
                return error.Aborted;
            }
            if (atn_pending and primary_vterm.effectiveAttentionChar() != null) {
                hal.restoreInterrupts(irq);
                continue;
            }
            if (popRxLocked()) |ch| {
                if (rx_sem.count > 0) {
                    rx_sem.count -= 1;
                }
                drainHardwareRxLocked();
                hal.restoreInterrupts(irq);
                return ch;
            }
            rx_sem.count = 0;
            hal.restoreInterrupts(irq);
        }
        rx_sem.wait();
    }
}

pub fn writeRawByte(ch: u8) void {
    hal.consoleWrite(&.{ch});
}

pub fn writeByte(ch: u8) void {
    if (ch == '\r') {
        col_cnt = 0;
    } else if (ch == 0x08) {
        if (col_cnt > 0) col_cnt -= 1;
    } else if (ch >= 0x20 and ch != 0x7F) {
        col_cnt +%= 1;
    }
    hal.consoleWrite(&.{ch});
}

pub fn writeStr(s: []const u8) void {
    for (s) |ch| {
        if (ch == '\r') {
            col_cnt = 0;
        } else if (ch == 0x08) {
            if (col_cnt > 0) col_cnt -= 1;
        } else if (ch >= 0x20 and ch != 0x7F) {
            col_cnt +%= 1;
        }
    }
    hal.consoleWrite(s);
}

fn eraseOne(buf: []const u8, count: *usize) void {
    if (count.* == 0) return;
    count.* -= 1;
    const prev = buf[count.*];
    writeStr("\x08 \x08");
    if (prev < 0x20) {
        writeStr("\x08 \x08");
    }
}

/// `INPLN` line editor.
/// If `eof_on_empty_ctrl_d` is true, `Ctrl-D` (`0x04`) at column 0 returns `error.EndOfInput`.
pub fn readLineOpts(buf: []u8, eof_on_empty_ctrl_d: bool) Error!usize {
    var count: usize = 0;

    while (true) {
        const ch = readChar() catch |err| {
            if (err == error.Aborted) {
                writeStr("^C\r\n");
            }
            return err;
        };

        // Handle CRLF sequence cleanly so LF following CR does not submit an empty line.
        if (ch == '\n' and last_was_cr) {
            last_was_cr = false;
            continue;
        }
        last_was_cr = (ch == '\r');

        switch (ch) {
            '\r', '\n' => {
                writeStr("\r\n");
                return count;
            },
            0x03 => {
                // Bare Ctrl-C cancels the line being edited.
                writeStr("^C\r\n");
                return error.Aborted;
            },
            0x04 => {
                if (eof_on_empty_ctrl_d and count == 0) {
                    return error.EndOfInput;
                }
                if (count < buf.len) {
                    buf[count] = ch;
                    count += 1;
                    writeStr("^D");
                } else {
                    writeByte(0x07);
                }
            },
            0x08, 0x7F => {
                eraseOne(buf, &count);
            },
            0x15, 0x18 => {
                // Ctrl-U / Ctrl-X: erase entire line.
                while (count > 0) {
                    eraseOne(buf, &count);
                }
            },
            else => {
                if (count >= buf.len) {
                    writeByte(0x07); // BEL
                    continue;
                }
                buf[count] = ch;
                count += 1;
                if (ch < 0x20) {
                    writeByte('^');
                    writeByte(ch + 0x40);
                } else {
                    writeByte(ch);
                }
            },
        }
    }
}

pub fn readLine(buf: []u8) Error!usize {
    return readLineOpts(buf, false);
}

/// Reads one raw key directly from the console keyboard (never from an active
/// `.DO` file), for interactive operator prompts such as disk errors.
fn readConsoleChar() u8 {
    while (true) {
        {
            const irq = hal.disableInterrupts();
            drainHardwareRxLocked();
            if (popRxLocked()) |ch| {
                if (rx_sem.count > 0) {
                    rx_sem.count -= 1;
                }
                drainHardwareRxLocked();
                hal.restoreInterrupts(irq);
                return ch;
            }
            rx_sem.count = 0;
            hal.restoreInterrupts(irq);
        }
        rx_sem.wait();
    }
}

/// Drains waiting console RX bytes until no new byte arrives for `quiet_ticks`
/// (50 Hz ticks), capped at `max_ticks`, so trailing binary transfer data after
/// an aborted raw-mode disk error is discarded instead of executed as commands.
fn drainRxUntilQuiet(quiet_ticks: u16, max_ticks: u16) void {
    var quiet: u16 = 0;
    var total: u16 = 0;
    while (quiet < quiet_ticks and total < max_ticks) {
        var drained_any = false;
        {
            const irq = hal.disableInterrupts();
            _ = hal.takeAttentionFlag();
            atn_pending = false;
            while (popRxLocked() != null) {
                drained_any = true;
            }
            rx_sem.count = 0;
            while (hal.consoleTryRead() != null) {
                drained_any = true;
            }
            hal.restoreInterrupts(irq);
        }
        if (drained_any) {
            quiet = 0;
        } else {
            quiet += 1;
        }
        total += 1;
        dspchr.delay(1);
    }
    const irq = hal.disableInterrupts();
    _ = hal.takeAttentionFlag();
    atn_pending = false;
    while (popRxLocked() != null) {}
    rx_sem.count = 0;
    while (hal.consoleTryRead() != null) {}
    hal.restoreInterrupts(irq);
}

/// Operator prompt callback registered with `netreq.setDiskErrorHandler` and
/// shared by both remote `SVERR` and local disk backends (`server_node == 0xFFFF`).
/// Follows UG2 "Disk Errors":
/// - `err_type == 0`: `Read Error, Drive X, Track T, Sector S` `[Retry, Ignore, Abort]`
/// - `err_type == 1`: `Write Error, Drive X, Track T, Sector S` `[Retry, Ignore, Abort]`
/// - `err_type == 2`: `Not Ready Error, Drive X [Retry, Abort]`
/// When the running program has enabled `raw_8bit` via `program_mode`, incoming
/// console bytes are binary transfer data rather than an operator at the keyboard:
/// print the error message, auto-abort (`'A'`), and drain RX until quiet for 1 s
/// so transfer data can neither answer `'I'` nor be executed as shell commands.
pub fn diskErrorPrompt(info: *const netreq.DiskErrorInfo, server_node: u16) u8 {
    var msg_buf: [160]u8 = undefined;
    const drv_ch: u8 = 'A' + @as(u8, @intCast(info.drive & 0x0F));
    const is_not_ready = (info.err_type == 2);
    const msg = if (is_not_ready) blk: {
        break :blk if (server_node == 0xFFFF)
            std.fmt.bufPrint(
                &msg_buf,
                "\r\n\x07Not Ready Error, Drive {c} [Retry, Abort] ",
                .{drv_ch},
            ) catch "\r\n\x07Not Ready Error [Retry, Abort] "
        else
            std.fmt.bufPrint(
                &msg_buf,
                "\r\n\x07Not Ready Error, Drive {c} (node 0x{x:0>4}) [Retry, Abort] ",
                .{ drv_ch, server_node },
            ) catch "\r\n\x07Not Ready Error [Retry, Abort] ";
    } else if (info.err_type == 0 or info.err_type == 1) blk: {
        const op_label: []const u8 = if (info.err_type == 0) "Read" else "Write";
        break :blk if (server_node == 0xFFFF)
            std.fmt.bufPrint(
                &msg_buf,
                "\r\n\x07{s} Error, Drive {c}, Track {d}, Sector {d}\r\n[Retry, Ignore, Abort] ",
                .{ op_label, drv_ch, info.track, info.sector },
            ) catch "\r\n\x07Disk Error [Retry, Ignore, Abort] "
        else
            std.fmt.bufPrint(
                &msg_buf,
                "\r\n\x07{s} Error, Drive {c} (node 0x{x:0>4}), Track {d}, Sector {d}\r\n[Retry, Ignore, Abort] ",
                .{ op_label, drv_ch, server_node, info.track, info.sector },
            ) catch "\r\n\x07Disk Error [Retry, Ignore, Abort] ";
    } else blk: {
        break :blk std.fmt.bufPrint(
            &msg_buf,
            "\r\n\x07Disk Error {d}, Drive {c} (node 0x{x:0>4}), Track {d}, Sector {d}\r\n[Retry, Ignore, Abort] ",
            .{ info.err_type, drv_ch, server_node, info.track, info.sector },
        ) catch "\r\n\x07Disk Error [Retry, Ignore, Abort] ";
    };
    writeStr(msg);

    const auto_abort_raw = blk: {
        const irq = hal.disableInterrupts();
        defer hal.restoreInterrupts(irq);
        break :blk primary_vterm.hasProgramRaw8Bit();
    };
    if (auto_abort_raw) {
        writeStr("A\r\n");
        drainRxUntilQuiet(50, 500);
        return 'A';
    }

    while (true) {
        const ch = readConsoleChar();
        switch (ch) {
            'R', 'r' => {
                writeStr("R\r\n");
                return 'R';
            },
            'I', 'i' => {
                if (!is_not_ready) {
                    writeStr("I\r\n");
                    return 'I';
                }
            },
            'A', 'a', 0x03 => {
                writeStr("A\r\n");
                return 'A';
            },
            else => {},
        }
    }
}
