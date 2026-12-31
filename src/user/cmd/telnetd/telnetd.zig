//! `TELNETD {port}`: a Telnet server, on port 23 if none is given. Each connection
//! gets a session of its own (`PTYMGR`), which begins with `LOGON`.
//!
//! A session goes on when its connection ends, whatever the reason. Whoever logs on
//! again under the same name can go back to it.

const std = @import("std");
const tdos = @import("libtdos");
const protocol = @import("protocol.zig");

const io = tdos.io;
const socket = tdos.socket;
const terminal = tdos.terminal;
const wait = tdos.wait;
const Socket = socket.Socket;
const Terminal = terminal.Terminal;

const DEFAULT_PORT = 23;
const MAX_CLIENTS = 1 + terminal.LAST_NUMBER - terminal.FIRST_NUMBER;
/// Connections where nobody has logged on. The others are kept free of them.
const MAX_STRANGERS = 4;
/// To log on, in milliseconds.
const LOGON_TIME = 120_000;
/// Keys that the session doesn't take for so many milliseconds are thrown away, as at a
/// console. Else nobody could stop a program that has hung.
const KEYS_TIME = 10_000;
/// How often to look for a request to stop, in ticks.
const LOOK_TICKS = 25;

const Client = struct {
    s: Socket,
    peer: socket.Peer,
    term: Terminal,
    telnet: protocol.Telnet = .{},
    state: union(enum) {
        /// `LOGON` asks, since then.
        log_on: u32,
        /// Does the user want session `n` back?
        question: u32,
        running,
        /// The last words are on their way, since then.
        ending: u32,
    },
    /// From the network, `rx[rx_at..rx_len]` not yet looked at.
    rx: [512]u8 = undefined,
    rx_at: usize = 0,
    rx_len: usize = 0,
    /// Keys that the session has not taken since `keys_since`.
    keys: [512]u8 = undefined,
    keys_at: usize = 0,
    keys_len: usize = 0,
    keys_since: u32 = 0,
    /// It has taken none for `KEYS_TIME`, and more are thrown away at once.
    stuck: bool = false,
    /// From the session. Held back while there is a question.
    text: [512]u8 = undefined,
    text_len: usize = 0,
    /// For the network.
    out: [2048]u8 = undefined,
    out_at: usize = 0,
    out_len: usize = 0,

    fn say(self: *Client, text: []const u8) void {
        if (self.out.len - self.out_len < protocol.Telnet.longest(text.len)) return;
        self.out_len += self.telnet.output(text, self.out[self.out_len..]);
    }

    /// Room for answers and a full `text`.
    fn hasRoom(self: *const Client) bool {
        return self.out_len == 0;
    }

    fn items(self: *const Client, list: []wait.Item) usize {
        list[0] = .ofSocket(self.s, .{
            .readable = self.keys_len == 0 and self.rx_len == 0 and self.state != .ending,
            .writable = self.out_len > 0,
        });
        if (self.state == .ending or self.state == .question) return 1;
        const want: wait.Events = .{ .readable = self.hasRoom() and self.text_len == 0, .writable = self.keys_len > 0 };
        // The end of a session is always reported. Who waits for the network alone
        // can't do anything about it yet.
        if (!want.any()) return 1;
        list[1] = .ofTerminal(self.term, want);
        return 2;
    }

    /// Does what is possible without waiting. False when the connection is over.
    fn step(self: *Client) bool {
        // Not for ever: others want to be served too.
        for (0..8) |_| {
            var some = self.sendAll() catch return self.lost();
            if (self.state == .ending) return self.out_len > 0 and passed(self.state.ending) < KEYS_TIME;
            some = (self.takeInput() catch return self.lost()) or some;
            some = self.lookAtSession() or some;
            some = self.takeOutput() or some;
            if (!some) break;
        }
        return true;
    }

    fn sendAll(self: *Client) socket.Error!bool {
        // An answer goes between two pieces of output, never into one.
        if (self.hasRoom()) self.out_len = self.telnet.takeAnswers(&self.out);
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

    fn takeInput(self: *Client) socket.Error!bool {
        var some = false;
        if (self.keys_len == 0) {
            if (self.rx_len == 0) {
                self.rx_len = self.s.receive(&self.rx, 0) catch |err| return if (err == error.Again) false else err;
                if (self.rx_len == 0) return error.Reset; // the other side has finished
                some = true;
            }
            var rest: []const u8 = self.rx[self.rx_at..self.rx_len];
            const before = rest.len;
            self.keys_len = self.telnet.input(&rest, &self.keys);
            some = some or rest.len != before;
            self.rx_at = self.rx_len - rest.len;
            if (rest.len == 0) {
                self.rx_at = 0;
                self.rx_len = 0;
                @memset(&self.rx, 0); // it can be a password
            }
            if (self.telnet.size) |size| {
                self.telnet.size = null;
                self.term.setSize(size.cols, size.rows);
            }
            if (self.keys_len > 0) self.keys_since = now();
        }
        if (self.keys_len == 0) return some;
        if (self.state == .question) {
            const key = self.keys[self.keys_at];
            self.usedKeys(1);
            self.answerQuestion(key);
            return true;
        }
        const n = self.term.write(self.keys[self.keys_at..self.keys_len]) catch self.keys_len - self.keys_at;
        self.usedKeys(n);
        if (n > 0) {
            self.keys_since = now();
            self.stuck = false;
        }
        if (self.keys_len == 0 or (!self.stuck and passed(self.keys_since) < KEYS_TIME)) return n > 0 or some;
        if (!self.stuck) self.say("\x07");
        self.stuck = true;
        // The key that ends the program can be among them.
        while (self.keys_len > 0) {
            self.usedKeys(1);
            if (self.keys_len == 0) break;
            const m = self.term.write(self.keys[self.keys_at..self.keys_len]) catch self.keys_len - self.keys_at;
            if (m > 0) self.usedKeys(m);
        }
        return true;
    }

    fn usedKeys(self: *Client, n: usize) void {
        self.keys_at += n;
        if (self.keys_at < self.keys_len) return;
        self.keys_at = 0;
        self.keys_len = 0;
        @memset(&self.keys, 0);
    }

    fn takeOutput(self: *Client) bool {
        if (self.state == .question or !self.hasRoom()) return false;
        if (self.text_len == 0) {
            self.text_len = self.term.read(&self.text) catch {
                if (self.state == .log_on) self.noteStranger();
                self.term.release();
                self.say("\r\n");
                self.state = .{ .ending = now() };
                return true;
            };
            // It can be the prompt already, which a question comes before.
            if (self.lookAtSession()) return true;
        }
        if (self.text_len == 0) return false;
        self.say(self.text[0..self.text_len]);
        self.text_len = 0;
        return true;
    }

    /// Does the user want to disconnect? Is somebody logged on now? True when that
    /// has changed the state.
    fn lookAtSession(self: *Client) bool {
        if (self.state != .running and self.state != .log_on) return false;
        const st = terminal.status(self.term.number) catch return false;
        if (st.leave != 0) {
            self.leave(if (self.state == .running) "\r\nThe session goes on. Log on again to come back.\r\n" else "\r\n");
            return true;
        }
        if (self.state != .log_on or st.up == 0) return false;
        if (st.flags & 4 == 0) {
            self.loggedOn(&st);
            return true;
        }
        if (passed(self.state.log_on) < LOGON_TIME) return false;
        self.leave("\r\nToo late. Connect again.\r\n");
        return true;
    }

    /// For the log: somebody may be guessing passwords.
    fn noteStranger(self: *const Client) void {
        const a = self.peer.addr;
        io.writeFmt("No log-on from {d}.{d}.{d}.{d}\r\n", .{ a[0], a[1], a[2], a[3] });
    }

    fn loggedOn(self: *Client, st: *const terminal.Status) void {
        const a = self.peer.addr;
        io.writeFmt("{s} from {d}.{d}.{d}.{d}, session {d}\r\n", .{ st.name, a[0], a[1], a[2], a[3], st.number });
        self.state = .running;
        self.askAfter(st, terminal.FIRST_NUMBER);
    }

    /// Asks about the next session of this user that nobody has, from `first` on.
    fn askAfter(self: *Client, st: *const terminal.Status, first: u32) void {
        self.state = .running;
        var n = first;
        while (n <= terminal.LAST_NUMBER) : (n += 1) {
            if (n == st.number) continue;
            const old = terminal.status(n) catch continue;
            if (old.up == 0 or old.owner != 0 or old.flags != st.flags or !std.mem.eql(u8, &old.name, &st.name)) continue;
            // Privileged users can have changed the number there.
            if (old.user != st.user and st.flags & 2 == 0) continue;
            self.state = .{ .question = n };
            var buf: [80]u8 = undefined;
            self.say(std.fmt.bufPrint(&buf, "\r\nYour session {d} still runs. Go back to it (y/n)? ", .{n}) catch return);
            return;
        }
    }

    fn answerQuestion(self: *Client, key: u8) void {
        const n = self.state.question;
        switch (key) {
            'y', 'Y' => {
                self.say("Y\r\n");
                const st = terminal.status(self.term.number) catch return self.leave("");
                const old = Terminal.claim(n) catch {
                    self.say("It has ended.\r\n");
                    return self.askAfter(&st, n + 1);
                };
                self.text_len = 0;
                old.setSize(st.cols, st.rows);
                endSession(self.term);
                self.term = old;
                self.state = .running;
            },
            'n', 'N' => {
                self.say("N\r\n");
                const st = terminal.status(self.term.number) catch return self.leave("");
                self.askAfter(&st, n + 1);
            },
            else => {},
        }
    }

    /// Says goodbye. The session goes on, if somebody has worked in it.
    fn leave(self: *Client, words: []const u8) void {
        self.dropSession();
        self.say(words);
        self.state = .{ .ending = now() };
    }

    fn dropSession(self: *Client) void {
        switch (self.state) {
            .running => self.term.release(),
            .log_on => {
                self.noteStranger();
                endSession(self.term);
            },
            .question => endSession(self.term),
            .ending => {},
        }
    }

    /// The connection is gone.
    fn lost(self: *Client) bool {
        self.dropSession();
        self.state = .{ .ending = 0 };
        return false;
    }
};

var clients: [MAX_CLIENTS]?Client = @splat(null);
/// Sessions that have been told to end, and still have output.
var dying: [MAX_CLIENTS]?Terminal = @splat(null);

fn endSession(term: Terminal) void {
    term.end();
    for (&dying) |*d| if (d.* == null) {
        d.* = term;
        return;
    };
    term.release();
}

fn sweep() void {
    var buf: [256]u8 = undefined;
    for (&dying) |*d| if (d.*) |term| {
        while (true) {
            const n = term.read(&buf) catch {
                term.release();
                d.* = null;
                break;
            };
            if (n == 0) break;
        }
    };
}

/// Milliseconds since the start of the system. It begins again after 49 days, so
/// only `passed` uses it.
fn now() u32 {
    return (tdos.net.status() catch return 0).ms;
}

fn passed(since: u32) u32 {
    return now() -% since;
}

export fn main() callconv(.c) usize {
    var tail_buf: [127]u8 = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    const port = if (tdos.args.nextToken(&rest)) |a| std.fmt.parseInt(u16, a, 10) catch 0 else DEFAULT_PORT;
    if (port == 0 or tdos.args.nextToken(&rest) != null) {
        io.writeLine("Usage: TELNETD {port}");
        return 1;
    }
    _ = terminal.status(terminal.FIRST_NUMBER) catch |err| if (err == error.NoTerminals) {
        io.writeFmt("TELNETD: {s}\r\n", .{terminal.describe(err)});
        return 1;
    };
    const is_service = tdos.service.isService();
    while (true) {
        const listener = Socket.listen(port, 8) catch |err| {
            // The service manager starts it again, when TCPIP is back.
            io.writeFmt("TELNETD: {s}\r\n", .{socket.describe(err)});
            return 1;
        };
        io.writeFmt("TELNETD: port {d}\r\n", .{port});
        if (is_service) tdos.service.reportReady() else io.writeLine("Q ends it");
        const stop = serve(listener, is_service);
        for (&clients) |*c| if (c.*) |*x| {
            x.leave("\r\nThe Telnet server ends.\r\n");
            _ = x.sendAll() catch {};
            x.s.close();
            c.* = null;
        };
        listener.close();
        sweep();
        if (stop) return 0;
        // TCPIP has ended. It may be back soon.
        io.writeLine("TELNETD: waits for TCPIP");
        while (true) {
            if (shouldStop(is_service)) return 0;
            sweep();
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
fn serve(listener: Socket, is_service: bool) bool {
    while (true) {
        if (shouldStop(is_service)) return true;
        var items: [2 * MAX_CLIENTS + 1 + MAX_CLIENTS]wait.Item = undefined;
        items[0] = .ofSocket(listener, .{ .readable = true });
        var n: usize = 1;
        for (&clients) |*c| if (c.*) |*x| {
            n += x.items(items[n..]);
        };
        for (dying) |d| if (d) |term| {
            items[n] = .ofTerminal(term, .{ .readable = true });
            n += 1;
        };
        _ = wait.wait(items[0..n], LOOK_TICKS) catch {
            // Is it TCPIP? A session can't be the reason.
            return false;
        };
        for (&clients) |*c| if (c.*) |*x| {
            if (x.step()) continue;
            x.s.close();
            c.* = null;
        };
        sweep();
        if (!items[0].got.any()) continue;
        var peer: socket.Peer = undefined;
        const s = listener.accept(0, &peer) catch |err| if (err == error.Again) continue else return false;
        welcome(s, peer);
    }
}

fn welcome(s: Socket, peer: socket.Peer) void {
    var strangers: usize = 0;
    var free: ?*?Client = null;
    for (&clients) |*c| if (c.*) |*x| {
        if (x.state == .log_on) strangers += 1;
    } else {
        free = c;
    };
    const place = free orelse return refuse(s);
    if (strangers >= MAX_STRANGERS) return refuse(s);
    const term = Terminal.start(.{ .log_on = true }) catch return refuse(s);
    place.* = .{ .s = s, .peer = peer, .term = term, .state = .{ .log_on = now() } };
}

fn refuse(s: Socket) void {
    _ = s.send("\r\nAll sessions are in use. Try again later.\r\n", 0) catch {};
    s.close();
}
