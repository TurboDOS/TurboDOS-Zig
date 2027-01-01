//! `ECHOD {port}`: sends back what others send to this TCP port, 7 if none is
//! given (RFC 862). A small example of a network service, and a test for `TCPIP`.

const std = @import("std");
const tdos = @import("libtdos");

const io = tdos.io;
const socket = tdos.socket;
const wait = tdos.wait;

const DEFAULT_PORT = 7;
const MAX_CLIENTS = 24;
/// How often to look for a request to stop, in ticks.
const LOOK_TICKS = 25;

const Client = struct {
    s: socket.Socket,
    buf: [2048]u8 = undefined,
    len: usize = 0,
    sent: usize = 0,

    /// Does what is possible without waiting. False when it is over.
    fn step(self: *Client) bool {
        while (true) {
            while (self.sent < self.len) {
                self.sent += self.s.send(self.buf[self.sent..self.len], 0) catch |err| return err == error.Again;
            }
            self.sent = 0;
            self.len = 0;
            self.len = self.s.receive(&self.buf, 0) catch |err| return err == error.Again;
            if (self.len == 0) return false; // the other side has finished
        }
    }
};

var clients: [MAX_CLIENTS]?Client = @splat(null);

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    const port = if (tdos.args.nextToken(&rest)) |t| std.fmt.parseInt(u16, t, 10) catch 0 else DEFAULT_PORT;
    if (port == 0 or tdos.args.nextToken(&rest) != null) {
        io.writeLine("Usage: ECHOD {port}");
        return 1;
    }

    const is_service = tdos.service.isService();
    while (true) {
        const listener = socket.Socket.listen(port, 16) catch |err| {
            // The service manager starts it again, when TCPIP is back.
            io.writeFmt("ECHOD: {s}\r\n", .{socket.describe(err)});
            return 1;
        };
        io.writeFmt("ECHOD: port {d}\r\n", .{port});
        if (is_service) tdos.service.reportReady() else io.writeLine("Q ends it");
        const stop = serve(listener, is_service);
        for (&clients) |*c| if (c.*) |*x| {
            x.s.close();
            c.* = null;
        };
        listener.close();
        if (stop) return 0;
        // TCPIP has ended. It may be back soon.
        io.writeLine("ECHOD: waits for TCPIP");
        while (true) {
            if (shouldStop(is_service)) return 0;
            _ = socket.localAddress() catch {
                _ = tdos.sys.pDelay(LOOK_TICKS);
                continue;
            };
            break;
        }
    }
}

fn shouldStop(is_service: bool) bool {
    if (is_service) return tdos.service.shouldStop();
    return tdos.sys.cStat() != 0 and (tdos.sys.cRawRead() | 0x20) == 'q';
}

/// True when it should stop, false when `TCPIP` is gone.
fn serve(listener: socket.Socket, is_service: bool) bool {
    while (true) {
        if (shouldStop(is_service)) return true;
        var items: [MAX_CLIENTS + 1]wait.Item = undefined;
        var who: [MAX_CLIENTS]usize = undefined;
        var n: usize = 0;
        for (&clients, 0..) |*c, i| if (c.*) |*x| {
            const waits_to_send = x.sent < x.len;
            items[n] = .ofSocket(x.s, .{ .readable = !waits_to_send, .writable = waits_to_send });
            who[n] = i;
            n += 1;
        };
        const count = n;
        if (count < MAX_CLIENTS) { // else the next one waits in the queue
            items[n] = .ofSocket(listener, .{ .readable = true });
            n += 1;
        }
        _ = wait.wait(items[0..n], LOOK_TICKS) catch return false;
        for (items[0..count], who[0..count]) |item, i| if (item.got.any()) {
            if (clients[i].?.step()) continue;
            clients[i].?.s.close();
            clients[i] = null;
        };
        if (n > count and items[count].got.any()) {
            const s = listener.accept(0, null) catch |err| if (err == error.Again) continue else return false;
            for (&clients) |*c| if (c.* == null) {
                c.* = .{ .s = s };
                break;
            };
        }
    }
}
