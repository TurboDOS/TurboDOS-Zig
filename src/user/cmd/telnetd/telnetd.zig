//! `TELNETD {port}`: a Telnet server, on port 23 if none is given. Each connection
//! gets a session of its own, which begins with `LOGON`. `src/user/remote/server.zig`
//! has what it shares with `SSHD`.

const std = @import("std");
const tdos = @import("libtdos");
const remote = @import("remote");
const protocol = @import("protocol.zig");

const io = tdos.io;
const socket = tdos.socket;
const Socket = socket.Socket;

const DEFAULT_PORT = 23;

const Link = struct {
    pub const NAME = "TELNETD";
    pub const TITLE = "Telnet";

    s: Socket,
    telnet: protocol.Telnet,
    /// From the network, `rx[rx_at..rx_len]` not yet looked at.
    rx: [512]u8,
    rx_at: usize,
    rx_len: usize,
    /// For the network.
    out: [2048]u8,
    out_at: usize,
    out_len: usize,

    pub fn start(self: *Link, s: Socket) !void {
        self.* = .{
            .s = s,
            .telnet = .{},
            .rx = undefined,
            .rx_at = 0,
            .rx_len = 0,
            .out = undefined,
            .out_at = 0,
            .out_len = 0,
        };
    }

    pub fn stop(self: *Link) void {
        @memset(&self.rx, 0);
    }

    pub fn refuse(s: Socket) void {
        _ = s.send(remote.BUSY, 0) catch {};
    }

    pub fn newSession(_: *Link) ?remote.NewSession {
        return .{ .options = .{ .log_on = true } };
    }

    pub fn wants(self: *const Link, keys_wanted: bool) tdos.wait.Events {
        return .{ .readable = keys_wanted and self.rx_len == 0, .writable = self.out_len > 0 };
    }

    /// Room for answers and a full text.
    pub fn canSay(self: *const Link) bool {
        return self.out_len == 0;
    }

    pub fn say(self: *Link, text: []const u8) void {
        if (self.out.len - self.out_len < protocol.Telnet.longest(text.len)) return;
        self.out_len += self.telnet.output(text, self.out[self.out_len..]);
    }

    pub fn finish(_: *Link) void {}

    pub fn finished(self: *const Link) bool {
        return self.out_len == 0;
    }

    pub fn pump(self: *Link) socket.Error!bool {
        // An answer goes between two pieces of output, never into one.
        if (self.out_len == 0) self.out_len = self.telnet.takeAnswers(&self.out);
        if (self.out_len == 0) return false;
        const n = self.s.send(self.out[self.out_at..self.out_len], 0) catch |err|
            return if (err == error.Again) false else err;
        self.out_at += n;
        if (self.out_at == self.out_len) {
            self.out_at = 0;
            self.out_len = 0;
        }
        return true;
    }

    pub fn keys(self: *Link, buf: []u8, some: *bool) socket.Error!usize {
        if (self.rx_len == 0) {
            self.rx_len = self.s.receive(&self.rx, 0) catch |err| return if (err == error.Again) 0 else err;
            if (self.rx_len == 0) return error.Reset; // the other side has finished
            some.* = true;
        }
        var rest: []const u8 = self.rx[self.rx_at..self.rx_len];
        const before = rest.len;
        const n = self.telnet.input(&rest, buf);
        if (rest.len != before) some.* = true;
        self.rx_at = self.rx_len - rest.len;
        if (rest.len == 0) {
            self.rx_at = 0;
            self.rx_len = 0;
            @memset(&self.rx, 0); // it can be a password
        }
        return n;
    }

    pub fn takeSize(self: *Link) ?remote.Size {
        const size = self.telnet.size orelse return null;
        self.telnet.size = null;
        return .{ .cols = size.cols, .rows = size.rows };
    }
};

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    const port = if (tdos.args.nextToken(&rest)) |a| std.fmt.parseInt(u16, a, 10) catch 0 else DEFAULT_PORT;
    if (port == 0 or tdos.args.nextToken(&rest) != null) {
        io.writeLine("Usage: TELNETD {port}");
        return 1;
    }
    return remote.Server(Link).run(port);
}
