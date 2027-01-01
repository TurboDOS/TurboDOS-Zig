//! `TCPIP {file}`: gives this machine an IPv4 address on its network card, beside
//! the tdfsd link. It answers ARP and ping, and has the TCP connections of other
//! programs (`connections.zig`).
//!
//! The protocols are those of zmoltcp (`third_party/zmoltcp`). The program is
//! made to run as a service, but also runs at the prompt, where Q ends it.

const std = @import("std");
const tdos = @import("libtdos");
const zmoltcp = @import("zmoltcp");
const config = @import("config.zig");
const connections = @import("connections.zig");

const io = tdos.io;
const net = tdos.net;
const Instant = zmoltcp.time.Instant;

const DEFAULT_CONFIG = "A:TCPIP.CFG";
const TICK_MS = 20;
/// How often to look for a request to stop, in ticks.
const LOOK_TICKS = 10;

/// zmoltcp checks what it does. A fault in it ends the program with this message
/// in its log, and the service manager starts it again.
pub const panic = std.debug.FullPanic(onPanic);

fn onPanic(message: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    io.writeStr("TCPIP: internal error: ");
    io.writeLine(message);
    _ = tdos.sys.pCode(2);
    tdos.sys.exit();
}

/// The network card, as zmoltcp wants it.
const Card = struct {
    frame: [net.MAX_FRAME]u8 = undefined,
    /// A frame that the main loop has waited for.
    len: usize = 0,
    budget: usize = 0,
    /// The frame above has waited for `connections.sync`.
    synced: bool = false,
    lost: u32 = 0,

    pub fn receive(self: *Card) ?[]const u8 {
        while (self.budget > 0) {
            self.budget -= 1;
            const frame = if (self.len > 0) self.frame[0..self.len] else (net.receive(&self.frame, 0) catch null) orelse return null;
            self.len = 0;
            if (!self.synced and connections.mayBeForNewListener(frame)) {
                // Look at the programs' sockets first, then go on with this frame.
                self.len = frame.len;
                self.synced = true;
                self.budget = 0;
                return null;
            }
            self.synced = false;
            if (connections.admits(frame)) return frame;
        }
        return null;
    }

    pub fn transmit(self: *Card, frame: []const u8) void {
        for (0..3) |_| {
            net.send(frame) catch |err| {
                if (err != error.Full) break;
                _ = tdos.sys.pDelay(1);
                continue;
            };
            return;
        }
        self.lost += 1; // as on any network: the other side asks again
    }
};

const Stack = zmoltcp.stack.Stack(Card, connections.Sockets);

var card: Card = .{};
var stack: Stack = undefined;
var config_text: [4096]u8 = undefined;

/// Milliseconds since the start of the system. The clock of the calls has 32
/// bits, which is 49 days.
const Clock = struct {
    last: u32 = 0,
    total: i64 = 0,

    fn now(self: *Clock) !Instant {
        const ms = (try net.status()).ms;
        self.total += ms -% self.last;
        self.last = ms;
        return Instant.fromMillis(self.total);
    }
};

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    const name = tdos.args.nextToken(&rest) orelse DEFAULT_CONFIG;
    if (tdos.args.nextToken(&rest) != null) {
        io.writeLine("Usage: TCPIP {d:filename}");
        return 1;
    }

    const st = net.claim() catch |err| {
        io.writeLine(switch (err) {
            error.NoInterface => "This system has no network card for TCPIP",
            error.Busy => "Another program has the network card",
            error.NotPrivileged => "Privileged users only",
            error.NoMemory => "Not enough memory",
            else => @errorName(err),
        });
        return 1;
    };
    defer net.release();
    const cfg = readConfig(name) orelse return 1;

    stack = Stack.init(st.mac, connections.sockets());
    stack.iface.setIpAddrs(&.{.{ .address = cfg.address, .prefix_len = cfg.prefix_len }});
    if (cfg.gateway) |g| _ = stack.iface.v4.routes.add(.newDefaultGateway(g));

    const a = cfg.address;
    io.writeFmt("TCPIP: address {d}.{d}.{d}.{d}/{d}\r\n", .{ a[0], a[1], a[2], a[3], cfg.prefix_len });
    if (!connections.attach(a)) io.writeLine("TCPIP: only ping, because this system has no SOCMGR");
    if (tdos.service.isService()) tdos.service.reportReady() else io.writeLine("Q ends it");
    serve(tdos.service.isService()) catch |err| {
        io.writeFmt("TCPIP: the network card is gone: {s}\r\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

fn serve(is_service: bool) !void {
    var clock: Clock = .{};
    var look_at: i64 = 0;
    while (true) {
        const now = try clock.now();
        card.budget = connections.FRAMES;
        _ = stack.poll(now, &card);
        const more = card.budget == 0;
        connections.sync(now.totalMillis());
        card.budget = 0;
        while (stack.poll(now, &card)) {}

        if (now.totalMillis() >= look_at) {
            if (if (is_service) tdos.service.shouldStop() else quitKey()) {
                connections.abortAll();
                _ = stack.poll(now, &card);
                return;
            }
            look_at = now.totalMillis() + LOOK_TICKS * TICK_MS;
        }

        if (more) continue;
        var wait: i64 = LOOK_TICKS;
        if (stack.pollAt()) |at| wait = std.math.clamp(@divFloor(at.totalMillis() - now.totalMillis(), TICK_MS) + 1, 1, wait);
        if (try net.receive(&card.frame, @intCast(wait))) |frame| card.len = frame.len;
    }
}

fn quitKey() bool {
    return tdos.sys.cStat() != 0 and (tdos.sys.cRawRead() | 0x20) == 'q';
}

fn readConfig(name: []const u8) ?config.Config {
    const text = readFile(name) catch |err| {
        io.writeFmt("{s}: {s}\r\n", .{ name, switch (err) {
            error.BadName => "invalid filename",
            error.NotFound => "file not found",
            error.TooLong => "too long",
        } });
        return null;
    };
    var line: usize = undefined;
    return config.parse(text, &line) catch |err| {
        io.writeFmt("{s}", .{name});
        if (line != 0) io.writeFmt(", line {d}", .{line});
        io.writeFmt(": {s}\r\n", .{config.describe(err)});
        return null;
    };
}

fn readFile(name: []const u8) error{ BadName, NotFound, TooLong }![]const u8 {
    const split = tdos.path.splitDirAndLeaf(name) catch return error.BadName;
    var file = tdos.path.parseFcb(split.leaf) catch return error.BadName;
    if (split.dir_path.len > 0 or !file.has_name or file.has_wild) return error.BadName;
    file.fcb[0] = (split.drive orelse tdos.sys.drvGet()) + 1;
    file.fcb[6] |= 0x80; // read-only
    if (tdos.sys.fOpen(&file.fcb) > 3) return error.NotFound;
    defer _ = tdos.sys.fClose(&file.fcb);
    var len: usize = 0;
    while (true) : (len += 128) {
        var record: [128]u8 = undefined;
        _ = tdos.sys.fDmaOff(&record);
        if (tdos.sys.fReadSeq(&file.fcb) != 0) return config_text[0..len];
        if (len + 128 > config_text.len) return error.TooLong;
        @memcpy(config_text[len..][0..128], &record);
    }
}
