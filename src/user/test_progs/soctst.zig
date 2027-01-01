//! Test program for functions 263 to 265 (`tests/run_sockets.py`):
//! `SOCTST mode {address} {port}`.

const std = @import("std");
const tdos = @import("libtdos");
const io = tdos.io;
const sys = tdos.sys;
const socket = tdos.socket;
const wait = tdos.wait;

var out: [100_000]u8 = undefined;
var in: [100_000]u8 = undefined;

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    const mode = tdos.args.nextToken(&rest) orelse return 99;
    run(mode, &rest) catch |err| {
        io.writeFmt("{s}: {s}\r\n", .{ mode, @errorName(err) });
        return 1;
    };
    return 0;
}

fn same(what: []const u8, got: anyerror!usize, want: anyerror!usize) void {
    const g: []const u8 = if (got) |_| "a value" else |e| @errorName(e);
    const w: []const u8 = if (want) |_| "a value" else |e| @errorName(e);
    if (!std.mem.eql(u8, g, w)) io.writeFmt("BAD {s}: {s}, not {s}\r\n", .{ what, g, w });
}

fn number(r: socket.Error!u31) socket.Error!usize {
    return try r;
}

fn handleOf(r: socket.Error!socket.Socket) socket.Error!usize {
    return (try r).handle;
}

fn place(rest: *[]const u8) !socket.Peer {
    var peer: socket.Peer = .{ .addr = undefined, .port = undefined };
    var parts = std.mem.splitScalar(u8, tdos.args.nextToken(rest) orelse return error.NoAddress, '.');
    for (&peer.addr) |*b| b.* = try std.fmt.parseInt(u8, parts.next() orelse "x", 10);
    peer.port = try std.fmt.parseInt(u16, tdos.args.nextToken(rest) orelse "x", 10);
    return peer;
}

fn run(mode: []const u8, rest: *[]const u8) !void {
    if (std.mem.eql(u8, mode, "INFO")) {
        const a = try socket.localAddress();
        io.writeFmt("ADDRESS {d}.{d}.{d}.{d}\r\n", .{ a[0], a[1], a[2], a[3] });
        return;
    }
    if (std.mem.eql(u8, mode, "ARGS")) return args();

    // SEND: everything to an echo server and back, then a normal end.
    if (std.mem.eql(u8, mode, "SEND")) {
        const peer = try place(rest);
        const s: socket.Socket = try .connect(peer.addr, peer.port);
        for (&out, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 8));
        var sent: usize = 0;
        var got: usize = 0;
        while (got < in.len) {
            var items = [_]wait.Item{.ofSocket(s, .{ .readable = true, .writable = sent < out.len })};
            if (try wait.wait(&items, 500) == 0) return error.Silence;
            if (items[0].got.writable) sent += try s.send(out[sent..], 0);
            if (items[0].got.readable or items[0].got.failed) {
                const n = try s.receive(in[got..], 0);
                if (n == 0) return error.EndOfData;
                got += n;
            }
        }
        s.close();
        io.writeLine(if (std.mem.eql(u8, &in, &out)) "SAME" else "DIFFERENT");
        return;
    }
    // TRY: opens a connection and says how it ends.
    if (std.mem.eql(u8, mode, "TRY")) {
        const peer = try place(rest);
        const s: socket.Socket = try .connect(peer.addr, peer.port);
        var b: [10]u8 = undefined;
        const n = try s.receive(&b, socket.FOREVER);
        io.writeFmt("RECEIVED {d}\r\n", .{n});
        return;
    }
    // FILL: sends more than the other side takes, and ends.
    if (std.mem.eql(u8, mode, "FILL")) {
        const peer = try place(rest);
        const s: socket.Socket = try .connect(peer.addr, peer.port);
        var sent: usize = 0;
        while (s.send(&out, 100)) |n| sent += n else |err| if (err != error.Again) return err;
        io.writeFmt("FILLED {d}\r\n", .{sent});
        return;
    }
    // DROP: closes 40 connections whose other side has sent data and is gone.
    if (std.mem.eql(u8, mode, "DROP")) {
        const peer = try place(rest);
        for (0..40) |_| {
            const s: socket.Socket = try .connect(peer.addr, peer.port);
            _ = try s.receive(in[0..1], 500);
            _ = sys.pDelay(3);
            _ = try s.receive(in[0..4096], 0); // the kernel's buffer is empty for a moment
            s.close();
        }
        io.writeLine("DROPPED");
        return;
    }
    // HOLD: takes one connection on a port and does nothing with it.
    if (std.mem.eql(u8, mode, "HOLD") or std.mem.eql(u8, mode, "FAULT") or std.mem.eql(u8, mode, "BYE")) {
        const port = try std.fmt.parseInt(u16, tdos.args.nextToken(rest) orelse "x", 10);
        const l: socket.Socket = try .listen(port, 1);
        io.writeLine("LISTENS");
        var peer: socket.Peer = undefined;
        const s = try l.accept(socket.FOREVER, &peer);
        io.writeFmt("FROM {d}.{d}.{d}.{d} {d}\r\n", .{ peer.addr[0], peer.addr[1], peer.addr[2], peer.addr[3], peer.port });
        if (mode[0] == 'F') @as(*volatile u8, @ptrFromInt(8)).* = 1;
        if (mode[0] == 'B') { // what was sent arrives although the program ends
            _ = try s.send("GOOD BYE", 50);
            return;
        }
        while (true) _ = sys.pDelay(50);
    }
    return error.UnknownMode;
}

fn args() !void {
    same("port 0", handleOf(.listen(0, 1)), error.BadParameter);
    same("no address", handleOf(.connect(@splat(0), 5)), error.BadParameter);
    same("bad handle", (socket.Socket{ .handle = 0xFFFF_FFFF }).receive(&in, 0), error.NotOwner);
    const l: socket.Socket = try .listen(2222, 1);
    same("same port", handleOf(.listen(2222, 1)), error.PortInUse);
    same("send to listener", l.send("x", 0), error.BadParameter);
    same("nobody", handleOf(l.accept(10, null)), error.Again);
    const outside: usize = 0xE000_0000;
    for ([_]usize{ 263, 264, 265 }) |f| {
        same("block outside", number(socket.check(sys.ecall(f, outside, 1, 0))), if (f == 264) error.NotOwner else error.BadParameter);
    }
    var items: [wait.MAX_ITEMS + 1]wait.Item = @splat(.ofSocket(l, .{ .readable = true }));
    same("no items", wait.wait(items[0..0], 0), error.BadParameter);
    same("too many items", wait.wait(&items, 0), error.BadParameter);
    same("all items", wait.wait(items[0..wait.MAX_ITEMS], 0), 0);
    var n: usize = 1;
    while (socket.Socket.listen(@intCast(3000 + n), 1)) |_| n += 1 else |err| {
        same("listeners", @as(anyerror!usize, err), error.TooMany);
    }
    io.writeFmt("{d} LISTENERS\r\n", .{n});
    l.close();
    same("closed", handleOf(l.accept(0, null)), error.NotOwner);
}
