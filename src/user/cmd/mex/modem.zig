//! TurboDOS comm-channel modem I/O, after the MXH-TD overlay: T-34 to T-40.
//! When a TCP call is open, the same calls go to that connection.

const tdos = @import("libtdos");
const net = @import("net.zig");
const stop = @import("stop.zig");

const comm = tdos.comm;
const sys = tdos.sys;

pub var channel: u8 = 0;
pub var claimed: bool = false;
pub var baud_code: u8 = 14; // 9600 in this system's T-37 table
/// The session console is the line, as `rz` and `sz` use stdin and stdout.
pub var console_line: bool = false;

pub fn uartPresent() bool {
    return comm.rate(channel) != null;
}

pub fn present() bool {
    return console_line or net.active() or uartPresent();
}

fn consoleHas() bool {
    return sys.cRawIo(0xFE) != 0;
}

fn consoleRead() ?u8 {
    if (!consoleHas()) return null;
    return sys.cRawIo(0xFD);
}

pub fn onTcp() bool {
    return net.active();
}

pub fn tryClaim() void {
    comm.claim(channel) catch {
        claimed = false;
        return;
    };
    claimed = true;
}

pub fn release() void {
    if (claimed) comm.release(channel);
    claimed = false;
    net.disconnect();
}

var pending: u8 = 0;
var has_pending: bool = false;

pub fn unread(ch: u8) void {
    pending = ch;
    has_pending = true;
}

pub fn hasInput() bool {
    if (has_pending) return true;
    if (console_line) return consoleHas();
    if (net.active()) return net.hasInput();
    if (!uartPresent()) return false;
    if (claimed) {
        var b: [1]u8 = undefined;
        const n = comm.readBlock(channel, &b) catch return false;
        if (n == 0) return false;
        pending = b[0];
        has_pending = true;
        return true;
    }
    return comm.hasInput(channel);
}

pub fn read() ?u8 {
    if (has_pending) {
        has_pending = false;
        return pending;
    }
    if (console_line) return consoleRead();
    if (net.active()) return net.read();
    if (!hasInput()) return null;
    if (has_pending) {
        has_pending = false;
        return pending;
    }
    return comm.read(channel);
}

pub fn write(ch: u8) void {
    if (console_line) {
        sys.cRawWrite(ch);
        return;
    }
    if (net.active()) {
        net.write(ch);
        return;
    }
    if (!uartPresent()) return;
    if (claimed) {
        const b = [_]u8{ch};
        var sent: usize = 0;
        while (sent < 1) {
            sent += comm.writeBlock(channel, b[sent..]) catch break;
            if (sent < 1) {
                if (stop.hit()) return;
                _ = sys.pDelay(1);
            }
        }
        return;
    }
    comm.write(channel, ch);
}

pub fn writeStr(s: []const u8) void {
    for (s) |ch| write(ch);
}

pub fn setBaudRate(bits_per_sec: u32) bool {
    if (net.active()) return false;
    for (comm.bauds, 0..) |rate, i| {
        if (rate == bits_per_sec) {
            comm.setRate(channel, @intCast(i));
            if (comm.rate(channel)) |code| {
                baud_code = code & 15;
                return (code & 15) == i;
            }
            return false;
        }
    }
    return false;
}

pub fn currentBaud() u32 {
    if (comm.rate(channel)) |code| {
        baud_code = code & 15;
        return comm.bauds[baud_code];
    }
    return comm.bauds[baud_code];
}

pub fn carrier() bool {
    if (net.active()) return net.carrier();
    return comm.signals(channel) & comm.DCD != 0;
}

pub fn hangup() void {
    if (net.active()) {
        net.disconnect();
        return;
    }
    // Hayes disconnect from MXM-SM15: pause, +++, ATH. Then drop DTR.
    _ = sys.pDelay(100);
    writeStr("+++");
    _ = sys.pDelay(100);
    writeStr("ATH\r");
    comm.setControls(channel, 0);
    _ = sys.pDelay(15);
    comm.setControls(channel, comm.RTS | comm.DTR);
}

pub fn dtrOn() void {
    if (net.active() or !uartPresent()) return;
    comm.setControls(channel, comm.RTS | comm.DTR);
}

/// Wait up to `ticks` of 20 ms for a modem character.
pub fn waitChar(ticks: u16) ?u8 {
    if (net.active() and !console_line) return net.waitChar(ticks);
    var left = ticks;
    while (left > 0) : (left -= 1) {
        if (read()) |ch| return ch;
        if (consoleCtrlC()) return null;
        _ = sys.pDelay(1);
    }
    return null;
}

pub fn consoleCtrlC() bool {
    if (console_line) return false;
    return stop.hit();
}

/// A transfer has to end: Ctrl-C, or the TCP connection is gone.
/// On the console the protocol bytes are the line, so Ctrl-C is not taken from them.
pub fn ended() bool {
    if (console_line) return false;
    return stop.hit() or (net.active() and !net.carrier() and !hasInput());
}

/// Lets the rest of a damaged block go by, until the line is quiet.
pub fn settle() void {
    for (0..16384) |_| _ = waitChar(5) orelse return;
}

pub fn flushInput() void {
    while (read()) |_| {}
}

pub fn prepareTransfer() void {
    net.prepareTransfer();
}
