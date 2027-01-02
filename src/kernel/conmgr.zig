//! TurboDOS Console Manager (`CONMGR`) & Input Line Editor (`INPLN`).
//!
//! Strictly CPU- and board-independent: uses only `hal`, `dspchr`, and `netreq`.
//! - Interrupt-driven console RX via `hal.setInterruptHandler(.console_rx, ...)`
//!   and `dspchr.Semaphore` (zero polling loops).
//! - TurboDOS Attention (`ATNCHR`, default `0x13` Ctrl-S) handling (`ATTEND`):
//!   when `ATNCHR` arrives, the ISR records `atn_pending = true` and wakes the
//!   attention process (`session.attentionProc`). That process rings the bell
//!   (`0x07`) and reads the attention key through `nextAttentionKey()`, so it
//!   also answers while the session's own process waits in the kernel.
//!   `checkAttention()` suspends the session's process until the request ends:
//!   `Ctrl-Q`/`Ctrl-P`/`Ctrl-L` (resume), `Ctrl-C` (flush type-ahead & abort),
//!   or a switch to another session, which lets the program run on.
//! - Back-pressure: stops draining hardware RX when `conmgr`'s ring is full so
//!   `uart16550` masks `ERBFI` and QEMU holds back pasted input without loss.
//! - `INPLN` line editor (`BS`/`DEL`, `Ctrl-U`/`Ctrl-X`, `CR`/`LF`, echo).
//! - Registers console disk-error prompt (`Retry, Ignore, Abort?`) with `netreq`.

const std = @import("std");
const build_options = @import("build_options");
const hal = @import("hal");
const dspchr = @import("dspchr.zig");
const netreq = @import("netreq.zig");
const domgr = @import("domgr.zig");
const cmdint = @import("cmdint.zig");
const vterm = @import("vterm.zig");
const svctab = @import("svctab.zig");

pub const Error = error{
    Aborted,
    EndOfInput,
};

const RX_CAP: usize = 256;
const RX_MASK: usize = RX_CAP - 1;
const TX_CAP: usize = 512;
const TX_MASK: usize = TX_CAP - 1;
const LINE_CAP: usize = 160;
/// Those of the sessions here, and of a second core.
const MAX_SCREENS = 8;
/// How often a process that waits for the holder of its terminal looks if it
/// should end, in ticks.
const LOOK_TICKS: u64 = 50;
/// How long a disk error waits for an answer from the holder of a terminal, in
/// ticks. The disk is not available to others meanwhile.
const REMOTE_PROMPT_TICKS: u64 = 60 * 50;

/// The unfinished line at the cursor, such as the prompt and what was typed
/// after it. It is shown again after a session switch or a session list.
/// `len > LINE_CAP` means that it can't be shown again (too long, or it holds
/// control codes such as escape sequences).
const CursorLine = struct {
    buf: [LINE_CAP]u8 = @splat(0),
    len: usize = 0,

    fn note(self: *CursorLine, ch: u8) void {
        switch (ch) {
            '\r', '\n' => self.len = 0,
            0x07 => {},
            0x08 => {
                if (self.len > 0 and self.len <= LINE_CAP) self.len -= 1;
            },
            0x20...0x7E => {
                if (self.len < LINE_CAP) self.buf[self.len] = ch;
                if (self.len <= LINE_CAP) self.len += 1;
            },
            else => self.len = LINE_CAP + 1,
        }
    }

    fn text(self: *const CursorLine) []const u8 {
        return if (self.len <= LINE_CAP) self.buf[0..self.len] else "";
    }
};

const Code = vterm.Code;
const CODE_END = "\x1b\\";
/// The attention process waits for the end of a code, but not longer than this: a
/// piece of a picture has up to 4096 bytes and its keys.
const CODE_MAX: u32 = 8192;
/// Nor longer than this without another byte of it, in ticks.
const CODE_TICKS: u64 = 50;

pub const ConsoleState = struct {
    vterm: vterm.VTerm = .{},
    atn_pending: bool = false,
    /// The bell for the open attention request has been rung.
    attending: bool = false,
    /// The session list was shown during this attention request.
    listed: bool = false,
    abort_requested: bool = false,
    /// Set with `abort_requested` when `Ctrl-C` came as an attention key: the
    /// session's own process still has to cancel its do-files and saved lines.
    abort_cancels_lines: bool = false,
    /// A disk error prompt waits for its answer on this console.
    prompting: bool = false,
    /// `switchUart` is still showing earlier output; new output has to wait.
    replaying: bool = false,
    line: CursorLine = .{},
    /// Its screen on the machine's display, which keeps all that it writes.
    screen: ?u8 = null,
    /// A service has no terminal: its output goes to this log, and it can't
    /// read the keyboard.
    log: ?*svctab.LogRing = null,
    /// The program of a service was aborted because it read the keyboard.
    wanted_keyboard: bool = false,
    last_was_cr: bool = false,
    col_cnt: u8 = 0,
    rx_buf: [RX_CAP]u8 = @splat(0),
    rx_head: usize = 0,
    rx_tail: usize = 0,
    tx_buf: [TX_CAP]u8 = @splat(0),
    tx_head: usize = 0,
    tx_tail: usize = 0,
    tx_lost: bool = false,
    /// Which bytes of `tx_buf` the session has written, and not the attention
    /// process. Only those make up `line`.
    tx_own: std.StaticBitSet(TX_CAP) = .empty,
    /// The code that the session is writing.
    code: Code = .{},
    /// The terminal was told that this code has ended, or never saw its start: the
    /// rest of it is dropped.
    cut: bool = false,
    /// Only the buffer has lost the start of this code: the session's own screen has
    /// it, and still gets the rest.
    on_screen: bool = false,
    /// The end of a code got lost, because the buffer of a holder was full.
    unclosed: bool = false,
    /// The attention process is writing: the session may only end its code.
    quiet: bool = false,
    /// The program is over, and its code is being ended.
    closing: bool = false,
    /// The code at `tx_tail`.
    tx_code: Code = .{},
    /// A holder has come to a console with the UART in the middle of a code: it
    /// gets what follows.
    joined_inside: bool = false,
    /// The program that holds this console as a terminal (`ptymgr`).
    holder: ?*dspchr.Process = null,
    /// The console can have the UART at the same time as the holder. Both see all
    /// output, and both type.
    shared: bool = false,
    /// The holder waits for output or for room for input.
    holder_waits: bool = false,
    /// The holder is asked to disconnect (attention key `D`).
    leave: bool = false,
    /// How much of `line` a new holder has read. Null: it is not shown (again).
    line_shown: ?usize = null,
    /// The process that waits until the holder has read some output.
    writer: ?*dspchr.Process = null,
    /// The next key for the attention process, on a console without the UART.
    atn_key: ?u8 = null,
    /// The holder has opened the attention request, and not the UART.
    atn_held: bool = false,
    /// The last attention key came from the holder, and not from the UART.
    atn_key_held: bool = false,
    /// A console of the second core (`cpucon`) has no process that reads `rx_sem`.
    on_input: ?*const fn () void = null,
    rx_sem: dspchr.Semaphore = dspchr.Semaphore.init(0),
    atn_sem: dspchr.Semaphore = dspchr.Semaphore.init(0),
};

var fallback_console: ConsoleState = .{};
var uart_console: ?*ConsoleState = null;
/// While the system starts, Esc skips the services (`svcmgr`) and the cold-start
/// file (`autlod`). This is how many of them still look for it.
var esc_watch: u8 = 0;
var esc_seen: bool = false;
/// Wakes the attention process.
var attention_sem: dspchr.Semaphore = dspchr.Semaphore.init(0);

/// The session that a key of its own asks for (Alt-F1 is 1). Until the attention
/// process has done it, the keys typed since wait in the UART's ring, as they are
/// for that session.
var session_key: ?u8 = null;
var screen_consoles: [MAX_SCREENS]?*ConsoleState = @splat(null);

pub const ConsoleProvider = *const fn () ?*ConsoleState;
var console_provider: ?ConsoleProvider = null;

pub fn setConsoleProvider(p: ?ConsoleProvider) void {
    console_provider = p;
}

pub const ExitingProvider = *const fn () bool;
var exiting_provider: ?ExitingProvider = null;

pub fn setExitingProvider(p: ?ExitingProvider) void {
    exiting_provider = p;
}

fn isExiting() bool {
    return if (exiting_provider) |f| f() else false;
}

fn activeConsole() *ConsoleState {
    return if (console_provider) |f| (f() orelse &fallback_console) else &fallback_console;
}

fn isUartConsole(con: *const ConsoleState) bool {
    return uart_console == con;
}

fn hasRxSpaceLocked(con: *const ConsoleState) bool {
    return ((con.rx_head + 1) & RX_MASK) != con.rx_tail;
}

fn pushRxLocked(con: *ConsoleState, ch: u8) bool {
    const next = (con.rx_head + 1) & RX_MASK;
    if (next == con.rx_tail) {
        return false;
    }
    con.rx_buf[con.rx_head] = ch;
    con.rx_head = next;
    if (con.on_input) |f| f() else con.rx_sem.signal();
    return true;
}

/// Takes the next key from the UART, without an Esc that skips something.
fn readHardwareLocked() ?u8 {
    while (true) {
        const ch = hal.consoleTryRead() orelse return null;
        if (esc_watch == 0 or ch != 0x1B) return ch;
        esc_seen = true;
    }
}

/// How long after its file was read Esc still skips something.
pub const ESC_WINDOW: u64 = 1 * svctab.TICKS_PER_SECOND;

/// Watches for Esc while the system starts. Each caller ends that for itself.
pub fn watchEsc() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    esc_watch += 1;
}

/// True: Esc came. It counts for all that watch for it.
pub fn endWatchEsc() bool {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    esc_watch -= 1;
    return esc_seen;
}

fn popRxLocked(con: *ConsoleState) ?u8 {
    if (con.rx_tail == con.rx_head) return null;
    const ch = con.rx_buf[con.rx_tail];
    con.rx_tail = (con.rx_tail + 1) & RX_MASK;
    wakeHolderLocked(con);
    return ch;
}

/// Nobody holds a terminal in a system without `PTYMGR`.
pub fn isHeld(con: *const ConsoleState) bool {
    return build_options.has_ptymgr and con.holder != null;
}

/// Held, and not for the UART as well.
pub fn isHeldAlone(con: *const ConsoleState) bool {
    return isHeld(con) and !con.shared;
}

fn wakeHolderLocked(con: *ConsoleState) void {
    if (!build_options.has_ptymgr or !con.holder_waits) return;
    con.holder_waits = false;
    if (con.holder) |p| dspchr.wakeDelayed(p);
}

fn isTxFull(con: *const ConsoleState) bool {
    return ((con.tx_head + 1) & TX_MASK) == con.tx_tail;
}

/// `own`: written by the session, not by the attention process. False: no room.
noinline fn pushTxLocked(con: *ConsoleState, ch: u8, own: bool) bool {
    makeRoomLocked(con);
    // A holder gets all output in order: `waitForHolder` has waited for
    // room, unless the program is being ended.
    if (isTxFull(con)) return false;
    con.tx_buf[con.tx_head] = ch;
    con.tx_own.setValue(con.tx_head, own);
    con.tx_head = (con.tx_head + 1) & TX_MASK;
    wakeHolderLocked(con);
    return true;
}

/// Circular drop-oldest so detached/background sessions never deadlock.
noinline fn makeRoomLocked(con: *ConsoleState) void {
    if (!isTxFull(con) or isHeld(con)) return;
    _ = popTxLocked(con);
    con.tx_lost = true;
    skipCodeLocked(con);
}

/// What is left of a code without its start would be shown as letters.
noinline fn skipCodeLocked(con: *ConsoleState) void {
    while (con.tx_code.open()) {
        _ = popTxLocked(con) orelse {
            con.tx_code = .{};
            con.cut = con.code.open();
            con.on_screen = con.cut and con.screen != null and hal.has_screens;
        };
    }
}

const TxByte = struct { ch: u8, own: bool };

noinline fn popTxLocked(con: *ConsoleState) ?TxByte {
    if (con.tx_tail == con.tx_head) return null;
    const b: TxByte = .{ .ch = con.tx_buf[con.tx_tail], .own = con.tx_own.isSet(con.tx_tail) };
    con.tx_tail = (con.tx_tail + 1) & TX_MASK;
    con.tx_code.note(b.ch);
    return b;
}

/// While somebody holds the terminal, no output is lost: the program waits until
/// the holder has read some. Not at a disk error prompt, which holds up others.
noinline fn waitForHolder(con: *ConsoleState) void {
    while (isHeld(con) and isTxFull(con) and !con.prompting and (con.closing or !con.abort_requested) and !isExiting()) {
        con.writer = dspchr.currentProcess();
        dspchr.delay(LOOK_TICKS);
        con.writer = null;
    }
}

/// On a second core the screens are reached through its console's output queue.
fn waitForScreens() void {
    while (!hal.screensReady()) hal.consoleWaitTx();
}

/// The output of a console that isn't in front goes to its own screen at once.
fn drawBehindLocked(con: *const ConsoleState, ch: u8) void {
    if (hal.has_screens) if (con.screen) |n| hal.screens.writeTo(n, &.{ch});
}

/// What a screen that isn't in front answers to its program. Interrupts are off.
fn onBackReply(screen: u8, bytes: []const u8) void {
    const con = screen_consoles[screen] orelse return;
    if (isHeld(con)) return; // the holder's terminal answers
    for (bytes) |ch| _ = pushRxLocked(con, ch);
}

/// The console of a session with a screen of its own. It starts empty, unless it
/// is the one in front: that has the messages of the start.
pub fn giveScreen(con: *ConsoleState, n: u8) void {
    if (!hal.has_screens) return;
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    con.screen = n;
    screen_consoles[n] = con;
    hal.screens.backReply = onBackReply;
    if (hal.screens.front != n) hal.screens.clear(n);
    hal.screens.setInUse(n, true);
}

/// The session is over, and its pictures may take much memory. The screen in front
/// stays as it is.
pub fn emptyScreen(con: *const ConsoleState) void {
    if (!hal.has_screens) return;
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    const n = con.screen orelse return;
    if (hal.screens.front != n) hal.screens.clear(n);
    hal.screens.setInUse(n, false);
}

/// A console of the second core: no session here, and no attention character. It is for
/// the system there.
pub fn initFar(con: *ConsoleState, number: usize, screen: usize, on_input: *const fn () void) void {
    con.* = .{ .on_input = on_input };
    con.vterm = .{ .session_id = @intCast(number), .atn_char = 0, .transport_kind = .pty, .cols = hal.console_size.cols, .rows = hal.console_size.rows };
    giveScreen(con, @intCast(screen));
    setFarInUse(con, false);
}

pub fn setFarInUse(con: *const ConsoleState, on: bool) void {
    if (hal.has_screens) if (con.screen) |n| hal.screens.setInUse(n, on);
}

/// As `writeConsoleBytes`, from the process of `cpucon`.
pub fn writeFar(con: *ConsoleState, bytes: []const u8) void {
    writeConsoleBytes(con, bytes);
}

/// Another session or system begins on it, with an empty screen.
pub fn clearFar(con: *ConsoleState) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    con.line = .{};
    con.code = .{};
    con.cut = false;
    con.on_screen = false;
    con.unclosed = false;
    con.tx_tail = con.tx_head;
    con.tx_code = .{};
    con.tx_lost = false;
    if (hal.has_screens) if (con.screen) |n| hal.screens.clear(n);
}

pub fn takeFarKey(con: *ConsoleState) ?u8 {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    const key = popRxLocked(con);
    drainHardwareRxLocked(con);
    return key;
}

const Source = enum {
    /// New output of the session.
    session,
    /// Output of the session from the buffer.
    buffer,
    /// Not part of the session's output.
    other,
};

/// The session can't write now.
fn mustWait(con: *const ConsoleState) bool {
    return con.replaying or (con.quiet and !con.code.open());
}

/// Writes one byte to the UART. Returns false, with nothing written, if `con`
/// does not have the UART (any more), or if the session can't write this now.
noinline fn writeUartByte(con: *ConsoleState, ch: u8, from: Source) bool {
    while (true) {
        const irq = hal.disableInterrupts();
        if (!isUartConsole(con) or (from == .session and (con.cut or mustWait(con)))) {
            hal.restoreInterrupts(irq);
            return false;
        }
        if (if (con.replaying and con.screen != null) hal.consoleTryWriteSerial(ch) else hal.consoleTryWrite(ch)) {
            if (!con.code.open()) con.joined_inside = false;
            if (from != .other) con.line.note(ch);
            if (from == .session) con.code.note(ch);
            // At once, so that a new holder gets each byte exactly once.
            if (isHeld(con) and !con.replaying and !con.joined_inside) {
                if (!pushTxLocked(con, ch, false) and con.code.open()) con.unclosed = true;
            }
            hal.restoreInterrupts(irq);
            return true;
        }
        hal.restoreInterrupts(irq);
        hal.consoleWaitTx();
    }
}

noinline fn writeConsoleBytes(con: *ConsoleState, bytes: []const u8) void {
    if (con.log) |log| return log.write(bytes);
    for (bytes) |ch| while (true) {
        while (mustWait(con)) dspchr.delay(1);
        if (con.cut) {
            dropByte(con, ch);
            break;
        }
        if (con.shared) waitForHolder(con);
        // The focus can change while a write waits for the UART: the rest then
        // belongs to the session's buffer, not on the other session's screen.
        if (writeUartByte(con, ch, .session)) break;
        waitForHolder(con);
        waitForScreens();
        const irq = hal.disableInterrupts();
        defer hal.restoreInterrupts(irq);
        makeRoomLocked(con);
        // Each wait can bring the UART, with a replay that this byte is not part
        // of, or the end of the code that it belongs to.
        if (isUartConsole(con) or con.cut or mustWait(con) or !hal.screensReady()) continue;
        const was_open = con.code.open();
        con.code.note(ch);
        if (!pushTxLocked(con, ch, true) and (was_open or con.code.open())) {
            con.unclosed = true;
            con.cut = con.code.open();
        }
        drawBehindLocked(con, ch);
        break;
    };
}

/// `ch` belongs to a code that the terminal doesn't get, or comes after it.
noinline fn dropByte(con: *ConsoleState, ch: u8) void {
    const before = con.code.state;
    con.code.note(ch);
    if (con.on_screen) drawOwn(con, ch);
    if (con.code.open()) return;
    con.cut = false;
    con.on_screen = false;
    if (con.unclosed) {
        waitForHolder(con);
        if (!isTxFull(con)) endCode(con);
    }
    // `ESC [` after it is a new one.
    const esc = before == .esc or before == .string_esc;
    if (esc and ch != '\\') writeConsoleBytes(con, &.{ 0x1B, ch });
}

/// To the session's own screen, in front or not.
noinline fn drawOwn(con: *const ConsoleState, ch: u8) void {
    waitForScreens();
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    drawBehindLocked(con, ch);
}

/// The rest of the code doesn't go to the session's own screen either.
noinline fn endOnScreen(con: *ConsoleState) void {
    if (!con.on_screen) return;
    for (CODE_END) |ch| drawOwn(con, ch);
    con.on_screen = false;
}

/// Ends the code that the terminal is in.
noinline fn endCode(con: *ConsoleState) void {
    con.cut = false;
    con.unclosed = false;
    con.code = .{ .state = .string };
    writeConsoleBytes(con, CODE_END);
}

/// Ends a code that a program has left open. The terminal would take the prompt and
/// all that follows for a part of it.
pub noinline fn closeCode() void {
    const con = activeConsole();
    if (con.unclosed or (con.code.open() and !con.cut)) {
        con.closing = true;
        endCode(con);
        con.closing = false;
    }
    endOnScreen(con);
    con.code = .{};
    con.cut = false;
}

/// Before something else than the session writes: waits for the end of the code that
/// the session is writing, or cuts it. The session then waits until `quiet` ends.
noinline fn beQuiet(con: *ConsoleState) void {
    con.quiet = true;
    endOnScreen(con);
    var len = con.code.len;
    var still: u64 = 0;
    while (con.code.open() and !con.cut) {
        if (con.code.len > CODE_MAX or still == CODE_TICKS) {
            con.cut = true;
            writeBetween(con, CODE_END);
            return;
        }
        dspchr.delay(1);
        still = if (con.code.len == len) still + 1 else 0;
        len = con.code.len;
    }
}

noinline fn writeBetween(con: *ConsoleState, bytes: []const u8) void {
    for (bytes) |ch| {
        if (writeUartByte(con, ch, .other)) continue;
        waitForScreens();
        const irq = hal.disableInterrupts();
        if (!pushTxLocked(con, ch, false) and con.cut) con.unclosed = true;
        drawBehindLocked(con, ch);
        hal.restoreInterrupts(irq);
    }
}

/// Writes text of the attention process (bell, session list) that is not part
/// of the session's own output.
pub noinline fn writeAttention(con: *ConsoleState, bytes: []const u8) void {
    beQuiet(con);
    writeBetween(con, bytes);
    con.quiet = false;
}

fn triggerAbortLocked(con: *ConsoleState) void {
    con.abort_requested = true;
    con.atn_pending = false;
    con.rx_head = 0;
    con.rx_tail = 0;
    wakeHolderLocked(con);
    if (con.writer) |p| dspchr.wakeDelayed(p);
    // Wake any blocked console reader immediately, then reset semaphore count.
    while (con.rx_sem.count < 0) {
        con.rx_sem.signal();
    }
    con.rx_sem.count = 0;
}

fn wakeAttentionProcLocked() void {
    if (attention_sem.count <= 0) attention_sem.signal();
}

fn beginAttentionLocked(con: *ConsoleState) void {
    con.atn_pending = true;
    con.atn_held = false;
    wakeAttentionProcLocked();
}

/// Ends the attention request and lets the session's process go on.
fn endAttentionLocked(con: *ConsoleState) void {
    con.atn_pending = false;
    con.attending = false;
    con.listed = false;
    con.atn_key = null;
    con.atn_held = false;
    wakeHolderLocked(con);
    if (isUartConsole(con)) hal.consoleEndAttention();
    // `checkAttention()` clears the count before each wait, so a signal that
    // nobody waits for does no harm.
    con.atn_sem.signal();
}

fn syncHardwareAttentionLocked(con: *ConsoleState) void {
    const eff_atn = con.vterm.effectiveAttentionChar();
    if (isUartConsole(con)) {
        hal.setAttentionChar(eff_atn);
    }
    if (eff_atn == null and con.atn_pending) endAttentionLocked(con);
}

/// Drains available hardware RX bytes into `conmgr`'s ring buffer, stopping as
/// soon as `rx_buf` is full so `uart16550` applies RX back-pressure without
/// dropping bytes. After `ATNCHR`, only what was typed ahead of it is taken: the
/// keys that follow belong to the attention process (`nextAttentionKey()`).
/// Caller MUST hold interrupts disabled.
noinline fn drainHardwareRxLocked(con: *ConsoleState) void {
    if (!isUartConsole(con) or session_key != null) return;
    const eff_atn = con.vterm.effectiveAttentionChar();
    const seen = hal.takeAttentionFlag();
    if (eff_atn != null and (con.atn_pending or seen)) {
        while (hal.consoleInputBeforeAttention() > 0 and hasRxSpaceLocked(con)) {
            _ = pushRxLocked(con, readHardwareLocked() orelse break);
        }
        // Only once: the attention process itself comes here, and would never wait.
        if (!con.atn_pending) beginAttentionLocked(con);
        return;
    }
    // Buffer full: stop draining so uart16550 masks ERBFI for back-pressure.
    while (hasRxSpaceLocked(con)) {
        const ch = readHardwareLocked() orelse break;
        if (eff_atn != null and ch == eff_atn.?) {
            hal.consoleBeginAttention();
            beginAttentionLocked(con);
            break;
        }
        _ = pushRxLocked(con, ch);
    }
}

fn onConsoleRx() void {
    const con = uart_console orelse return;
    // It can be the key that the attention process waits for.
    if (con.atn_pending) wakeAttentionProcLocked();
    drainHardwareRxLocked(con);
}

fn onSessionKey(number: u8) void {
    onConsoleRx(); // what was typed before it
    session_key = number;
    wakeAttentionProcLocked();
}

pub fn sessionKey() ?u8 {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return session_key;
}

/// The session in front stays, and gets what was typed since.
pub fn dropSessionKey() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    session_key = null;
    if (uart_console) |con| drainHardwareRxLocked(con);
}

pub fn init(atnchr: u8) void {
    const irq = hal.disableInterrupts();
    fallback_console = .{};
    fallback_console.vterm.atn_char = atnchr;
    uart_console = &fallback_console;
    syncHardwareAttentionLocked(&fallback_console);
    hal.setInterruptHandler(.console_rx, onConsoleRx);
    hal.setSessionKeyHandler(onSessionKey);
    drainHardwareRxLocked(&fallback_console);
    hal.restoreInterrupts(irq);

    netreq.setDiskErrorHandler(diskErrorPrompt);
}

fn transferPendingRxLocked(src: *ConsoleState, dst: *ConsoleState) void {
    while (popRxLocked(src)) |ch| {
        _ = pushRxLocked(dst, ch);
    }
    if (src.atn_pending) {
        src.atn_pending = false;
        beginAttentionLocked(dst);
    }
    src.rx_sem.count = 0;
}

pub fn attachUart(con: *ConsoleState, atnchr: u8) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    const prev = uart_console;
    const old = con.vterm;
    const screen = con.screen;
    con.* = .{};
    con.vterm.session_id = old.session_id;
    con.vterm.cols = old.cols;
    con.vterm.rows = old.rows;
    con.screen = screen;
    con.vterm.atn_char = atnchr;
    con.vterm.transport_kind = .uart;
    if (prev) |p| {
        if (p != con) {
            transferPendingRxLocked(p, con);
        }
    }
    uart_console = con;
    syncHardwareAttentionLocked(con);
    drainHardwareRxLocked(con);
}

pub fn detachUart(con: *const ConsoleState) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    if (uart_console == con) {
        uart_console = &fallback_console;
        syncHardwareAttentionLocked(&fallback_console);
    }
}

/// The console of a service: no terminal, no keyboard, no attention character.
pub fn initService(con: *ConsoleState, log: *svctab.LogRing) void {
    con.vterm.atn_char = 0;
    con.vterm.transport_kind = .detached;
    con.log = log;
}

/// A service that waits for a key would wait forever: end its program instead.
fn refuseKeyboard(con: *ConsoleState) Error!void {
    if (con.log == null) return;
    con.wanted_keyboard = true;
    return error.Aborted;
}

pub fn takeWantedKeyboard() bool {
    const con = activeConsole();
    defer con.wanted_keyboard = false;
    return con.wanted_keyboard;
}

pub fn initPty(con: *ConsoleState, atnchr: u8) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    con.vterm.atn_char = atnchr;
    con.vterm.transport_kind = .pty;
}

/// Makes `p` the holder of the terminal: it reads the output, first the line that
/// the session was left at, and types. Returns false if the terminal is in use.
/// `share`: the console keeps the UART, or can get it.
pub fn hold(con: *ConsoleState, p: *dspchr.Process, share: bool) bool {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    if (con.holder != null or con.replaying or (isUartConsole(con) and !share)) return false;
    con.shared = share;
    if (isUartConsole(con)) {
        // The buffer is empty, and the line is shorter.
        con.holder = p;
        con.line_shown = null;
        con.joined_inside = con.code.open();
        for (con.line.text()) |ch| _ = pushTxLocked(con, ch, false);
        return true;
    }
    // As in `switchUart`.
    skipCodeLocked(con);
    if (con.tx_lost) con.line.len = LINE_CAP + 1;
    con.tx_lost = false;
    con.line_shown = 0;
    con.holder = p;
    con.vterm.transport_kind = .pty;
    return true;
}

/// Nobody holds the terminal any more. The session goes on, and only its last
/// output is kept.
pub fn letGo(con: *ConsoleState, kind: vterm.TransportKind) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    if (con.holder == null) return;
    con.holder = null;
    con.holder_waits = false;
    con.leave = false;
    con.shared = false;
    if (isUartConsole(con)) {
        // It has been on the screen.
        con.tx_tail = con.tx_head;
        con.tx_code = .{};
        con.joined_inside = false;
    } else con.vterm.transport_kind = kind;
    // Nobody can answer the holder's attention request now.
    if (con.atn_pending and con.atn_held) endAttentionLocked(con);
    if (con.writer) |p| dspchr.wakeDelayed(p);
}

/// Attention key `D`. Returns false if nobody holds the terminal, or if the key came
/// from the machine's own keyboard.
pub fn askToLeave(con: *ConsoleState) bool {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    if (!isHeld(con) or !con.atn_key_held) return false;
    con.leave = true;
    endAttentionLocked(con);
    return true;
}

pub fn setHolderWaits(con: *ConsoleState, on: bool) void {
    con.holder_waits = on;
}

/// The session has ended, and the holder should know.
pub fn wakeHolder(con: *ConsoleState) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    wakeHolderLocked(con);
}

pub const PtyReady = struct { output: bool, room: bool };

pub fn ptyReady(con: *ConsoleState) PtyReady {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    const line_left = if (con.line_shown) |n| n < con.line.text().len else false;
    return .{
        .output = line_left or con.tx_tail != con.tx_head,
        .room = if (con.atn_pending) con.atn_key == null else hasRxSpaceLocked(con),
    };
}

/// Gives the UART to `con` and shows `banner`, the line that `con` was left at
/// and the output it has buffered since. An attention request that is still open
/// on the console that loses the UART ends, so that its program runs on.
pub noinline fn switchUart(con: *ConsoleState, banner: []const u8) void {
    if (isUartAttached(con)) return;
    // The next session's output must not end up in a code of this one.
    const from = uart_console;
    if (from) |p| beQuiet(p);
    defer if (from) |p| {
        p.quiet = false;
    };
    if (con.shared) return switchUartToShared(con, banner);
    {
        const irq = hal.disableInterrupts();
        defer hal.restoreInterrupts(irq);
        if (uart_console == con) return;
        giveUartLocked(con);
        skipCodeLocked(con);
        con.line_shown = null;
    }

    writeBetween(con, banner);
    // Without the output that was dropped, the old line would only mislead.
    if (con.tx_lost) con.line.len = LINE_CAP + 1;
    writeBetween(con, con.line.text());
    while (true) {
        const irq = hal.disableInterrupts();
        const b = (if (isUartConsole(con)) popTxLocked(con) else null) orelse {
            con.replaying = false;
            con.tx_lost = false;
            if (isUartConsole(con)) con.tx_code = .{};
            hal.restoreInterrupts(irq);
            return;
        };
        hal.restoreInterrupts(irq);
        _ = writeUartByte(con, b.ch, if (b.own) .buffer else .other);
    }
}

/// The new output can't be written before `replaying` ends.
fn giveUartLocked(con: *ConsoleState) void {
    if (uart_console) |p| {
        // Its screen has to end with the line at the cursor, as `line` isn't shown there again.
        if (p.listed) for ([_][]const u8{ "\r\n", p.line.text() }) |part| {
            for (part) |ch| drawBehindLocked(p, ch);
        };
        if (p.atn_pending) endAttentionLocked(p);
        if (p != &fallback_console) p.vterm.transport_kind = .pty;
        p.quiet = false;
    }
    uart_console = con;
    session_key = null;
    con.vterm.transport_kind = .uart;
    con.replaying = true;
    if (hal.has_screens) if (con.screen) |n| hal.screens.bringToFront(n);
    syncHardwareAttentionLocked(con);
    drainHardwareRxLocked(con);
}

/// As `switchUart`. The holder still gets the output that is buffered.
noinline fn switchUartToShared(con: *ConsoleState, banner: []const u8) void {
    var line: CursorLine = undefined;
    var text: [TX_CAP]u8 = undefined;
    var n: usize = 0;
    var code: Code = undefined;
    beQuiet(con);
    defer con.quiet = false;
    {
        const irq = hal.disableInterrupts();
        defer hal.restoreInterrupts(irq);
        if (uart_console == con) return;
        giveUartLocked(con);
        line = con.line;
        var at = con.tx_tail;
        code = con.tx_code;
        while (at != con.tx_head) : (at = (at + 1) & TX_MASK) {
            // The holder has the start of this code, and the UART hasn't.
            const rest = n == 0 and code.open();
            code.note(con.tx_buf[at]);
            if (!rest) {
                text[n] = con.tx_buf[at];
                n += 1;
            }
            // It is on the screen now.
            if (con.tx_own.isSet(at)) con.line.note(con.tx_buf[at]);
            con.tx_own.unset(at);
        }
        con.line_shown = null;
    }
    const end = if (code.open()) CODE_END else "";
    for ([_][]const u8{ banner, line.text(), text[0..n], end }) |part| {
        for (part) |ch| _ = writeUartByte(con, ch, .other);
    }
    con.replaying = false;
}

pub fn isUartAttached(con: *const ConsoleState) bool {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return isUartConsole(con);
}

pub fn setAbortFor(con: *ConsoleState) void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    triggerAbortLocked(con);
    endAttentionLocked(con);
}

pub fn ptyFeedRx(con: *ConsoleState, bytes: []const u8) usize {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    const eff_atn = con.vterm.effectiveAttentionChar();
    var accepted: usize = 0;
    for (bytes) |ch| {
        if (con.atn_pending) {
            // The keys after the attention character are not for the program,
            // and what was typed ahead of it is not for the attention process.
            if (con.atn_key != null) break;
            con.atn_key = ch;
            wakeAttentionProcLocked();
        } else if (eff_atn != null and eff_atn.? == ch) {
            if (isUartConsole(con)) hal.consoleBeginAttention();
            beginAttentionLocked(con);
            con.atn_held = true;
        } else if (!pushRxLocked(con, ch)) {
            break;
        }
        accepted += 1;
    }
    return accepted;
}

pub fn ptyReadTx(con: *ConsoleState, out: []u8) usize {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    var n: usize = 0;
    if (con.line_shown) |shown| {
        const rest = con.line.text()[shown..];
        n = @min(rest.len, out.len);
        @memcpy(out[0..n], rest[0..n]);
        con.line_shown = if (n < rest.len) shown + n else null;
        if (n < rest.len) return n;
    }
    while (n < out.len) {
        const b = popTxLocked(con) orelse break;
        if (b.own) con.line.note(b.ch);
        out[n] = b.ch;
        n += 1;
    }
    if (con.writer) |p| dspchr.wakeDelayed(p);
    return n;
}

pub fn getStatusFor(con: *const ConsoleState) vterm.ConCtlStatus {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return con.vterm.fillStatus();
}

pub fn getStatus() vterm.ConCtlStatus {
    return getStatusFor(activeConsole());
}

pub fn setProgramMode(mode: vterm.ConsoleMode) void {
    const con = activeConsole();
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    con.vterm.setProgramMode(mode);
    syncHardwareAttentionLocked(con);
}

pub fn clearProgramMode() void {
    const con = activeConsole();
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    con.vterm.clearProgramMode();
    syncHardwareAttentionLocked(con);
}

pub fn setSessionMode(mode: vterm.ConsoleMode) void {
    const con = activeConsole();
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    con.vterm.setSessionMode(mode);
    syncHardwareAttentionLocked(con);
}

pub fn setAttentionChar(ch: u8) void {
    const con = activeConsole();
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    con.vterm.setAttentionChar(ch);
    syncHardwareAttentionLocked(con);
}

/// Blocks the attention process until a console has an open attention request.
pub fn waitAttention() void {
    attention_sem.wait();
}

/// TurboDOS `ATTEND`, run by the attention process: rings the bell for a new
/// request on `con` and handles its keys. Returns a key that is not one of
/// `CONMGR`'s own (the caller handles it, or rings the bell for it), or null
/// when there is nothing more to do now.
pub fn nextAttentionKey(con: *ConsoleState) ?u8 {
    while (true) {
        const irq = hal.disableInterrupts();
        drainHardwareRxLocked(con);
        if (!con.atn_pending) {
            hal.restoreInterrupts(irq);
            return null;
        }
        if (!con.attending) {
            con.attending = true;
            hal.restoreInterrupts(irq);
            writeAttention(con, "\x07");
            continue;
        }
        const key = if (con.atn_key) |k| blk: {
            con.atn_key = null;
            con.atn_key_held = true;
            wakeHolderLocked(con);
            break :blk k;
        } else if (isUartConsole(con)) blk: {
            con.atn_key_held = false;
            break :blk hal.consoleTryReadAttentionKey();
        } else null;
        const ch = key orelse {
            hal.restoreInterrupts(irq);
            return null;
        };
        switch (ch) {
            0x11, 0x10, 0x0C => {
                // Ctrl-Q (resume), Ctrl-P / Ctrl-L (printer toggle stubs)
                hal.restoreInterrupts(irq);
                resumeAfterAttention(con);
            },
            0x03 => {
                // Ctrl-C: clear attention, flush type-ahead, cancel do-files/lines, abort
                con.abort_cancels_lines = true;
                triggerAbortLocked(con);
                if (isUartConsole(con)) {
                    while (hal.consoleTryRead() != null) {}
                }
                endAttentionLocked(con);
                hal.restoreInterrupts(irq);
            },
            else => {
                hal.restoreInterrupts(irq);
                return ch;
            },
        }
    }
}

/// True if the UART can leave `con` now. It can't while a disk error prompt
/// waits there, or while typed-ahead input for `con` does not fit into its
/// buffer: the session that gets the UART would read it. Nor when the key came from
/// a holder, who doesn't see the screen.
pub fn canLeaveUart(con: *ConsoleState) bool {
    beQuiet(con); // until the switch, or the message why not
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    drainHardwareRxLocked(con);
    // A full buffer can mean that there is more in the ring.
    if (session_key != null and !hasRxSpaceLocked(con)) return false;
    return isUartConsole(con) and (session_key != null or !con.atn_key_held) and !con.prompting and
        hal.consoleInputBeforeAttention() == 0;
}

/// Ends the attention request: the program runs on, and gets the keys again.
pub noinline fn resumeAfterAttention(con: *ConsoleState) void {
    if (con.listed) {
        con.listed = false;
        writeAttention(con, "\r\n");
        writeAttention(con, con.line.text());
    }
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    endAttentionLocked(con);
    drainHardwareRxLocked(con);
}

/// Shows `text` during an attention request. The line at the cursor is shown
/// again when the program resumes.
pub fn showAttentionList(con: *ConsoleState, text: []const u8) void {
    writeAttention(con, text);
    con.listed = true;
}

/// Ends the abort of an attention `Ctrl-C` in the session's own process.
fn finishAbort(con: *ConsoleState) void {
    if (!con.abort_cancels_lines) return;
    con.abort_cancels_lines = false;
    domgr.cancelAll();
    cmdint.clearSavedLines();
}

/// Checks for `abort_requested` and suspends the calling process while an
/// attention request is open on its console. A program in the middle of a code
/// first goes on to its end, for which the attention process waits.
pub noinline fn checkAttention() Error!void {
    return checkAttentionOf(activeConsole(), true);
}

noinline fn checkAttentionOf(con: *ConsoleState, end_code: bool) Error!void {
    // Nearly always. Each system call comes here more than once.
    if (!con.atn_pending and !con.abort_requested and (!isUartConsole(con) or hal.consoleQuiet()) and !isExiting()) return;
    while (true) {
        const irq = hal.disableInterrupts();
        drainHardwareRxLocked(con);
        if (isExiting() or con.abort_requested) {
            hal.restoreInterrupts(irq);
            finishAbort(con);
            return error.Aborted;
        }
        if (con.vterm.effectiveAttentionChar() == null or !con.atn_pending or
            (end_code and con.code.open() and !con.cut))
        {
            hal.restoreInterrupts(irq);
            return;
        }
        con.atn_sem.count = 0;
        hal.restoreInterrupts(irq);
        con.atn_sem.wait();
    }
}

pub fn isAbortRequested() bool {
    const con = activeConsole();
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    drainHardwareRxLocked(con);
    return con.abort_requested or isExiting();
}

/// Forgets an abort before the next command. An attention request that is still
/// open stays open.
pub fn clearAbort() void {
    const con = activeConsole();
    finishAbort(con);
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    con.abort_requested = isExiting();
}

pub fn setAbortRequested() void {
    setAbortFor(activeConsole());
}

pub fn hasInput() bool {
    const con = activeConsole();
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    drainHardwareRxLocked(con);
    if (con.abort_requested or isExiting() or con.atn_pending) return false;
    return con.rx_tail != con.rx_head;
}

pub fn tryReadChar() ?u8 {
    const con = activeConsole();
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    drainHardwareRxLocked(con);
    if (con.abort_requested or isExiting() or con.atn_pending) return null;
    if (popRxLocked(con)) |ch| {
        if (con.rx_sem.count > 0) {
            con.rx_sem.count -= 1;
        }
        drainHardwareRxLocked(con);
        return ch;
    }
    return null;
}

pub fn readChar() Error!u8 {
    return readCharOf(true);
}

/// As `readChar`, but a do-file isn't the keyboard.
pub fn readKeyboard() Error!u8 {
    return readCharOf(false);
}

fn readCharOf(do_file: bool) Error!u8 {
    const con = activeConsole();
    while (true) {
        // Here it can only wait, so the code is cut.
        try checkAttentionOf(con, false);

        {
            const irq = hal.disableInterrupts();
            drainHardwareRxLocked(con);
            if (con.abort_requested or isExiting()) {
                hal.restoreInterrupts(irq);
                finishAbort(con);
                return error.Aborted;
            }
            if (con.atn_pending) {
                hal.restoreInterrupts(irq);
                continue;
            }
            if (popRxLocked(con)) |ch| {
                if (con.rx_sem.count > 0) {
                    con.rx_sem.count -= 1;
                }
                drainHardwareRxLocked(con);
                if (!con.vterm.isRawPassthrough() and ch == 0x03 and (domgr.isActive() or cmdint.hasPendingOrSaved())) {
                    triggerAbortLocked(con);
                    if (isUartConsole(con)) {
                        while (hal.consoleTryRead() != null) {}
                    }
                    hal.restoreInterrupts(irq);
                    domgr.cancelAll();
                    cmdint.clearSavedLines();
                    return error.Aborted;
                }
                hal.restoreInterrupts(irq);
                return ch;
            }
            con.rx_sem.count = 0;
            hal.restoreInterrupts(irq);
        }

        if (do_file and domgr.isActive()) {
            return domgr.nextChar();
        }

        try refuseKeyboard(con);
        con.rx_sem.wait();
    }
}

/// Reads one raw byte (`0x00..0xFF`) without `.DO` diversion or `Ctrl-C`/`ATNCHR`
/// interception when `con.vterm.isRawPassthrough()` is active; otherwise
/// delegates to `readChar()`.
pub fn readRawByte() Error!u8 {
    const con = activeConsole();
    if (!con.vterm.isRawPassthrough()) {
        return readChar();
    }
    while (true) {
        // Here it can only wait, so the code is cut.
        try checkAttentionOf(con, false);
        {
            const irq = hal.disableInterrupts();
            drainHardwareRxLocked(con);
            if (con.abort_requested or isExiting()) {
                hal.restoreInterrupts(irq);
                finishAbort(con);
                return error.Aborted;
            }
            if (con.atn_pending and con.vterm.effectiveAttentionChar() != null) {
                hal.restoreInterrupts(irq);
                continue;
            }
            if (popRxLocked(con)) |ch| {
                if (con.rx_sem.count > 0) {
                    con.rx_sem.count -= 1;
                }
                drainHardwareRxLocked(con);
                hal.restoreInterrupts(irq);
                return ch;
            }
            con.rx_sem.count = 0;
            hal.restoreInterrupts(irq);
        }
        try refuseKeyboard(con);
        con.rx_sem.wait();
    }
}

/// As `COLCNT` in `CONMGR.A`, but 255 stays 255.
fn countColumn(con: *ConsoleState, ch: u8) void {
    if (ch == '\r') {
        con.col_cnt = 0;
    } else if (ch == 0x08) {
        con.col_cnt -|= 1;
    } else if (ch >= 0x20 and ch != 0x7F) {
        con.col_cnt +|= 1;
    }
}

pub fn writeRawByte(ch: u8) void {
    const con = activeConsole();
    countColumn(con, ch);
    writeConsoleBytes(con, &.{ch});
}

pub fn writeByte(ch: u8) void {
    const con = activeConsole();
    countColumn(con, ch);
    writeConsoleBytes(con, &.{ch});
}

pub fn writeStr(s: []const u8) void {
    const con = activeConsole();
    for (s) |ch| countColumn(con, ch);
    writeConsoleBytes(con, s);
}

/// Ends the line that a program has left open, if any. `CMDINT.A` always sends CR and
/// LF before its prompt, but programs here end their lines themselves.
pub fn freshLine() void {
    if (activeConsole().col_cnt != 0) writeStr("\r\n");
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
    const con = activeConsole();
    var count: usize = 0;

    while (true) {
        const ch = readChar() catch |err| {
            if (err == error.Aborted) {
                writeStr("^C\r\n");
            }
            return err;
        };

        // Handle CRLF sequence cleanly so LF following CR does not submit an empty line.
        if (ch == '\n' and con.last_was_cr) {
            con.last_was_cr = false;
            continue;
        }
        con.last_was_cr = (ch == '\r');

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
fn readConsoleChar(con: *ConsoleState) u8 {
    const deadline = hal.ticks50Hz() + REMOTE_PROMPT_TICKS;
    while (true) {
        {
            const irq = hal.disableInterrupts();
            drainHardwareRxLocked(con);
            if (con.abort_requested or isExiting()) {
                hal.restoreInterrupts(irq);
                return 'A';
            }
            if (popRxLocked(con)) |ch| {
                if (con.rx_sem.count > 0) {
                    con.rx_sem.count -= 1;
                }
                drainHardwareRxLocked(con);
                hal.restoreInterrupts(irq);
                return ch;
            }
            if (!isUartConsole(con)) {
                hal.restoreInterrupts(irq);
                if (!isHeld(con) or hal.ticks50Hz() >= deadline) return 'A';
                dspchr.delay(5);
                continue;
            }
            con.rx_sem.count = 0;
            hal.restoreInterrupts(irq);
        }
        con.rx_sem.wait();
    }
}

/// Drains waiting console RX bytes until no new byte arrives for `quiet_ticks`
/// (50 Hz ticks), capped at `max_ticks`, so trailing binary transfer data after
/// an aborted raw-mode disk error is discarded instead of executed as commands.
fn drainRxUntilQuiet(con: *ConsoleState, quiet_ticks: u16, max_ticks: u16) void {
    var quiet: u16 = 0;
    var total: u16 = 0;
    while (quiet < quiet_ticks and total < max_ticks) {
        var drained_any = false;
        {
            const irq = hal.disableInterrupts();
            endAttentionLocked(con);
            while (popRxLocked(con) != null) {
                drained_any = true;
            }
            con.rx_sem.count = 0;
            if (isUartConsole(con)) {
                while (hal.consoleTryRead() != null) {
                    drained_any = true;
                }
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
    endAttentionLocked(con);
    while (popRxLocked(con) != null) {}
    con.rx_sem.count = 0;
    if (isUartConsole(con)) {
        while (hal.consoleTryRead() != null) {}
    }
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
    const con = activeConsole();
    // Ctrl-S and a digit can't leave the session here: the disk error would
    // hold up the other sessions, or be answered without the user.
    con.prompting = true;
    defer con.prompting = false;
    // The program can be in the middle of a code. What follows of that is dropped.
    const code = con.code;
    closeCode();
    defer if (code.open()) {
        con.code = code;
        con.cut = true;
    };
    writeStr(msg);

    const auto_abort_raw = blk: {
        const irq = hal.disableInterrupts();
        defer hal.restoreInterrupts(irq);
        break :blk con.vterm.hasProgramRaw8Bit();
    };
    if (auto_abort_raw) {
        writeStr("A\r\n");
        drainRxUntilQuiet(con, 50, 500);
        return 'A';
    }
    if (!isUartAttached(con) and !isHeld(con)) {
        writeStr("A (background session)\r\n");
        return 'A';
    }

    while (true) {
        const ch = readConsoleChar(con);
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
