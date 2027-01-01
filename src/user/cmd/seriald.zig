//! `SERIALD port{=rate{/CTS}} ...`: gives serial ports (comm channels) sessions, as
//! `getty` does on Unix. RETURN on a port begins one, with `LOGON`.
//! `src/user/remote/server.zig` has what it shares with `TELNETD` and the others.

const std = @import("std");
const tdos = @import("libtdos");
const remote = @import("remote");

const comm = tdos.comm;
const io = tdos.io;
const wait = tdos.wait;

const HELLO = "\r\nPress RETURN to log on\r\n";
const CR = 0x0D;
/// After the greeting. What comes until then can be its echo, with a CR in it.
const DEAF_MS = 500;

const Port = struct {
    ours: bool = false,
    rate: ?u8 = null,
    /// The adapter is plugged in.
    there: bool = false,
    /// Somebody has pressed RETURN, and has not gone.
    connected: bool = false,
    /// The invitation, as far as the port has not taken it.
    greeting: []const u8 = "",
    /// It is on its way, or was a moment ago: input doesn't count.
    deaf: bool = false,
    /// When all of it was on the line.
    greeted: ?u32 = null,
    /// Its carrier has been seen in this connection, so its end means something.
    carrier: bool = false,
    over: bool = false,
    in: [256]u8 = undefined,
    in_len: usize = 0,
    out: [1024]u8 = undefined,
    out_len: usize = 0,

    fn greet(p: *Port) void {
        p.greeting = HELLO;
        p.deaf = true;
        p.greeted = null;
    }
};

const MAX_PORTS = 16;
/// By channel.
var ports: [MAX_PORTS]Port = @splat(.{});

/// A port that comes or goes is seen here, at least twice a second.
fn look(channel: u8, p: *Port) void {
    const there = comm.rate(channel) != null;
    if (there != p.there) {
        p.there = there;
        io.writeFmt("Port {d} {s}\r\n", .{ channel, if (there) "is there" else "is not there" });
        if (there) {
            if (p.rate) |r| comm.setRate(channel, r);
            if (comm.rate(channel)) |now| {
                if (p.rate != null and now != p.rate.?) io.writeFmt("Port {d} can't do this rate or CTS\r\n", .{channel});
            }
            p.greet();
        }
    }
    if (!there or p.connected or !p.deaf) return;
    const n = comm.writeBlock(channel, p.greeting) catch 0;
    p.greeting = p.greeting[n..];
    if (p.greeting.len > 0 or (comm.unsent(channel) catch 0) > 0) return;
    if (p.greeted) |at| {
        if (comm.now() -% at >= DEAF_MS) p.deaf = false;
    } else p.greeted = comm.now();
}

const SerialDoor = struct {
    pub const NEEDS = "its ports";
    pub const now = comm.now;
    pub const describe = comm.describe;

    pub const Handle = struct {
        channel: u8,

        fn port(self: Handle) *Port {
            return &ports[self.channel];
        }

        pub fn close(self: Handle) void {
            const p = self.port();
            @memset(&p.in, 0); // it can be a password
            p.in_len = 0;
            p.out_len = 0;
            p.connected = false;
            p.greet();
        }
    };

    pub const Conn = struct {
        s: Handle,

        pub fn writeName(self: *const Conn) void {
            io.writeFmt("port {d}", .{self.s.channel});
        }
    };

    pub fn open(_: u16) comm.Error!SerialDoor {
        for (&ports, 0..) |*p, i| if (p.ours) {
            const channel: u8 = @intCast(i);
            try comm.claim(channel);
            p.there = false;
            look(channel, p);
            if (!p.there) io.writeFmt("Port {d} is not there\r\n", .{channel});
        };
        return .{};
    }

    pub fn close(_: SerialDoor) void {
        for (&ports, 0..) |*p, i| if (p.ours) comm.release(@intCast(i));
    }

    /// The ports where nobody is connected.
    pub fn item(_: SerialDoor) wait.Item {
        var mask: u32 = 0;
        for (&ports, 0..) |*p, i| if (p.ours) {
            look(@intCast(i), p);
            if (!p.connected) mask |= @as(u32, 1) << @intCast(i);
        };
        return .ofChannels(mask, .{ .readable = true });
    }

    pub fn itemOf(s: Handle, want: wait.Events) ?wait.Item {
        return if (want.any()) .ofChannels(@as(u32, 1) << @intCast(s.channel), want) else null;
    }

    pub fn isBack() bool {
        return true;
    }

    /// The next port where somebody has pressed RETURN. What came before is noise.
    pub fn accept(_: SerialDoor) comm.Error!?Conn {
        for (&ports, 0..) |*p, i| if (p.ours and !p.connected) {
            const channel: u8 = @intCast(i);
            const n = comm.readBlock(channel, &p.in) catch |err| switch (err) {
                error.Gone => continue,
                else => return err,
            };
            if (p.deaf) continue;
            const at = std.mem.indexOfScalar(u8, p.in[0..n], CR) orelse continue;
            // Typed ahead: the user id, perhaps. The line feed belongs to the RETURN.
            var rest = p.in[at + 1 .. n];
            if (rest.len > 0 and rest[0] == '\n') rest = rest[1..];
            std.mem.copyForwards(u8, p.in[0..rest.len], rest);
            p.in_len = rest.len;
            p.connected = true;
            p.carrier = false;
            p.over = false;
            return .{ .s = .{ .channel = channel } };
        };
        return null;
    }
};

const Link = struct {
    pub const NAME = "SERIALD";
    pub const TITLE = "serial port";
    pub const Door = SerialDoor;

    s: SerialDoor.Handle,

    pub fn start(self: *Link, s: SerialDoor.Handle) !void {
        self.* = .{ .s = s };
    }

    pub fn stop(_: *Link) void {}

    pub fn refuse(s: SerialDoor.Handle) void {
        _ = comm.writeBlock(s.channel, remote.BUSY) catch {};
    }

    pub fn newSession(_: *Link) ?remote.NewSession {
        return .{ .options = .{ .log_on = true } };
    }

    pub fn wants(self: *const Link, keys_wanted: bool) wait.Events {
        const p = self.s.port();
        return .{ .readable = keys_wanted and p.in_len < p.in.len, .writable = p.out_len > 0 };
    }

    pub fn canSay(self: *const Link) bool {
        const p = self.s.port();
        return p.out.len - p.out_len >= remote.TEXT;
    }

    pub fn say(self: *Link, text: []const u8) void {
        const p = self.s.port();
        const n = @min(text.len, p.out.len - p.out_len);
        @memcpy(p.out[p.out_len..][0..n], text[0..n]);
        p.out_len += n;
    }

    pub fn finish(self: *Link) void {
        self.s.port().over = true;
    }

    pub fn finished(self: *const Link) bool {
        return self.s.port().out_len == 0;
    }

    pub fn pump(self: *Link) tdos.socket.Error!bool {
        const p = self.s.port();
        const channel = self.s.channel;
        if (comm.rate(channel) == null) return error.Reset;
        const carrier = comm.signals(channel) & comm.DCD != 0;
        if (p.carrier and !carrier) return error.Reset;
        p.carrier = carrier;
        const got = comm.readBlock(channel, p.in[p.in_len..]) catch return error.Reset;
        p.in_len += got;
        // After the last words, nobody takes the keys.
        if (p.over) p.in_len = 0;
        const sent = comm.writeBlock(channel, p.out[0..p.out_len]) catch return error.Reset;
        p.out_len -= sent;
        std.mem.copyForwards(u8, p.out[0..p.out_len], p.out[sent..][0..p.out_len]);
        return got > 0 or sent > 0;
    }

    pub fn keys(self: *Link, buf: []u8, some: *bool) tdos.socket.Error!usize {
        const p = self.s.port();
        const n = @min(buf.len, p.in_len);
        if (n == 0) return 0;
        some.* = true;
        @memcpy(buf[0..n], p.in[0..n]);
        p.in_len -= n;
        std.mem.copyForwards(u8, p.in[0..p.in_len], p.in[n..][0..p.in_len]);
        @memset(p.in[p.in_len..][0..n], 0); // it can be a password
        return n;
    }

    pub fn takeSize(_: *Link) ?remote.Size {
        return null;
    }
};

/// `0`, `1=9600` or `1=115200/CTS`. Null: it is wrong.
fn parsePort(text: []const u8) ?struct { channel: u8, rate: ?u8 } {
    var parts = std.mem.splitScalar(u8, text, '=');
    const channel = std.fmt.parseInt(u8, parts.first(), 10) catch return null;
    if (channel >= MAX_PORTS) return null;
    const rate = parts.next() orelse return .{ .channel = channel, .rate = null };
    if (parts.next() != null) return null;
    var options = std.mem.splitScalar(u8, rate, '/');
    const baud = std.fmt.parseInt(u32, options.first(), 10) catch return null;
    var code: u8 = for (comm.bauds, 0..) |b, i| {
        if (b == baud) break @intCast(i);
    } else return null;
    if (options.next()) |option| {
        if (!std.ascii.eqlIgnoreCase(option, "CTS") or options.next() != null) return null;
        code |= comm.CTS_HANDSHAKE;
    }
    return .{ .channel = channel, .rate = code };
}

fn usage() usize {
    io.writeLine("Usage: SERIALD port{=rate{/CTS}} ...");
    io.writeLine("  Ports 0 to 15. Rates 150 to 115200, such as SERIALD 0=9600 1=115200/CTS");
    return 1;
}

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    var some = false;
    while (tdos.args.nextToken(&rest)) |token| {
        const port = parsePort(token) orelse return usage();
        if (ports[port.channel].ours) return usage();
        ports[port.channel] = .{ .ours = true, .rate = port.rate };
        some = true;
    }
    if (!some) return usage();
    return remote.Server(Link).run(0);
}
