//! A TCP connection as the other end of MEX, in place of a comm channel.
//! Port 23 is Telnet; any other port is raw bytes. `TCPIP` must run.

const std = @import("std");
const tdos = @import("libtdos");
const telnet = @import("telnet.zig");
const stop = @import("stop.zig");

const socket = tdos.socket;
const wait = tdos.wait;
const io = tdos.io;

pub const Target = struct {
    addr: socket.Address,
    port: u16,
};

var sock: ?socket.Socket = null;
var lost: bool = false;
var telnet_on: bool = false;
var tel: telnet.Telnet = .{};
var raw: [256]u8 = undefined;
var raw_n: usize = 0;
var raw_i: usize = 0;
var decoded: [256]u8 = undefined;
var decoded_n: usize = 0;
var decoded_i: usize = 0;
var pending: u8 = 0;
var has_pending: bool = false;
var peer: Target = .{ .addr = @splat(0), .port = 0 };
var peer_text: [22]u8 = @splat(0);
var peer_len: u8 = 0;

pub fn active() bool {
    return sock != null;
}

pub fn carrier() bool {
    return sock != null and !lost;
}

pub fn peerText() []const u8 {
    return peer_text[0..peer_len];
}

pub fn isTelnet() bool {
    return telnet_on;
}

/// `a.b.c.d` or `a.b.c.d:port`. Without a port, 23.
pub fn parseTarget(text: []const u8) ?Target {
    var host = text;
    var port: u16 = 23;
    if (std.mem.lastIndexOfScalar(u8, text, ':')) |colon| {
        host = text[0..colon];
        const p = text[colon + 1 ..];
        if (p.len == 0) return null;
        port = std.fmt.parseInt(u16, p, 10) catch return null;
        if (port == 0) return null;
    }
    var addr: socket.Address = undefined;
    var parts = std.mem.splitScalar(u8, host, '.');
    for (&addr) |*b| {
        const part = parts.next() orelse return null;
        if (part.len == 0) return null;
        for (part) |ch| if (ch < '0' or ch > '9') return null;
        b.* = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (parts.next() != null) return null;
    return .{ .addr = addr, .port = port };
}

pub fn connect(target: Target) socket.Error!void {
    disconnect();
    const s = try socket.Socket.connect(target.addr, target.port);
    var items = [_]wait.Item{wait.Item.ofSocket(s, .{ .writable = true })};
    var ticks: u32 = 0;
    while (ticks < 1500) : (ticks += 1) {
        if (stop.hit()) {
            s.abort();
            return error.TimedOut;
        }
        const n = wait.wait(&items, 1) catch |err| {
            s.close();
            return err;
        };
        if (n != 0) break;
    } else {
        s.abort();
        return error.TimedOut;
    }
    raw_n = 0;
    if (s.receive(&raw, 0)) |n| {
        if (n == 0) {
            s.close();
            return error.Reset;
        }
        raw_n = n;
    } else |err| switch (err) {
        error.Again => {},
        else => {
            s.close();
            return err;
        },
    }
    sock = s;
    lost = false;
    peer = target;
    telnet_on = target.port == 23;
    tel = .{};
    raw_i = 0;
    decoded_n = 0;
    decoded_i = 0;
    has_pending = false;
    const printed = std.fmt.bufPrint(&peer_text, "{d}.{d}.{d}.{d}:{d}", .{
        target.addr[0], target.addr[1], target.addr[2], target.addr[3], target.port,
    }) catch peer_text[0..0];
    peer_len = @intCast(printed.len);
    if (telnet_on) {
        tel.start();
        flushAnswers();
    }
}

pub fn disconnect() void {
    if (sock) |s| s.close();
    sock = null;
    lost = false;
    telnet_on = false;
    raw_n = 0;
    raw_i = 0;
    decoded_n = 0;
    decoded_i = 0;
    has_pending = false;
    peer_len = 0;
}

pub fn unread(ch: u8) void {
    pending = ch;
    has_pending = true;
}

pub fn hasInput() bool {
    if (has_pending or decoded_i < decoded_n) return true;
    fill(0);
    return has_pending or decoded_i < decoded_n;
}

pub fn read() ?u8 {
    if (has_pending) {
        has_pending = false;
        return pending;
    }
    if (decoded_i >= decoded_n) fill(0);
    if (decoded_i >= decoded_n) return null;
    const ch = decoded[decoded_i];
    decoded_i += 1;
    return ch;
}

pub fn write(ch: u8) void {
    writeAll(&.{ch});
}

pub fn writeStr(s: []const u8) void {
    writeAll(s);
}

pub fn flushInput() void {
    has_pending = false;
    while (read()) |_| {}
}

/// Asks a Telnet server for BINARY both ways, and waits a little for the answer.
pub fn prepareTransfer() void {
    if (!telnet_on or sock == null) return;
    tel.askBinary();
    flushAnswers();
    var ticks: u16 = 0;
    while (ticks < 100 and !tel.binaryReady() and !lost) : (ticks += 1) {
        fill(1);
        flushAnswers();
    }
}

pub fn waitChar(ticks: u16) ?u8 {
    var left = ticks;
    while (left > 0) : (left -= 1) {
        if (read()) |ch| return ch;
        if (stop.hit()) return null;
        fill(1);
    }
    return read();
}

fn fill(ticks: u32) void {
    const s = sock orelse return;
    if (lost or decoded_i < decoded_n) return;
    decoded_n = 0;
    decoded_i = 0;
    if (raw_i >= raw_n) {
        const n = s.receive(&raw, ticks) catch |err| switch (err) {
            error.Again => return,
            else => {
                lost = true;
                return;
            },
        };
        if (n == 0) {
            lost = true;
            return;
        }
        raw_n = n;
        raw_i = 0;
    }
    if (!telnet_on) {
        const n = raw_n - raw_i;
        @memcpy(decoded[0..n], raw[raw_i..raw_n]);
        decoded_n = n;
        raw_i = raw_n;
        return;
    }
    var rest: []const u8 = raw[raw_i..raw_n];
    while (rest.len > 0 and decoded_n < decoded.len) {
        const before = rest.len;
        const got = tel.input(&rest, decoded[decoded_n..]);
        decoded_n += got;
        flushAnswers();
        if (got == 0 and rest.len == before) break;
    }
    raw_i = raw_n - rest.len;
}

fn writeAll(data: []const u8) void {
    const s = sock orelse return;
    if (lost) return;
    if (!telnet_on) {
        sendAll(s, data);
        return;
    }
    var out: [512]u8 = undefined;
    var i: usize = 0;
    while (i < data.len) {
        const chunk = data[i..@min(data.len, i + 200)];
        const n = tel.output(chunk, &out);
        sendAll(s, out[0..n]);
        i += chunk.len;
    }
}

fn sendAll(s: socket.Socket, data: []const u8) void {
    var off: usize = 0;
    var seconds: u8 = 0;
    while (off < data.len) {
        // The other end may be busy and take nothing for a while.
        off += s.send(data[off..], 50) catch |err| {
            seconds += 1;
            if (err == error.Again and seconds < 60 and !stop.hit()) continue;
            lost = true;
            return;
        };
        seconds = 0;
    }
}

fn flushAnswers() void {
    const s = sock orelse return;
    if (tel.answers_len == 0) return;
    var out: [64]u8 = undefined;
    const n = tel.takeAnswers(&out);
    sendAll(s, out[0..n]);
}

pub fn sayError(err: socket.Error) void {
    io.writeLine(socket.describe(err));
}
