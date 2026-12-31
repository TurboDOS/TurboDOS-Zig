//! The part that the servers for sessions over the network share (`TELNETD`, `SSHD`):
//! each connection gets a session of its own (`PTYMGR`). A session goes on when its
//! connection ends, whatever the reason. Whoever logs on again under the same name can
//! go back to it.
//!
//! The protocol is `Link`, one for each connection:
//!
//! - `NAME`, the name of the program, and `TITLE`, for its last words.
//! - `start(link, socket) !void`, on memory that is not set.
//! - `pump(link) socket.Error!bool` sends and receives what is possible without
//!   waiting, and tells whether that was anything. An error: the connection is over.
//! - `newSession(link) ?NewSession`: the session to start, as soon as that is known.
//! - `keys(link, buf, some) socket.Error!usize`: what the user has typed. Sets `some` when
//!   anything has come, also if there is no key in it.
//! - `takeSize(link) ?Size`: a new size of the window.
//! - `canSay(link)`: is there room for `TEXT` bytes? `say(link, text)` prints for the user.
//! - `finish(link)`: there is nothing more to say. `finished(link)`: all is sent.
//! - `wants(link, keys) wait.Events`: what to wait for. `keys`: there is room for some.
//! - `stop(link)`, before the socket is closed.
//! - `refuse(socket)`: a connection too many.

const std = @import("std");
const tdos = @import("libtdos");

const io = tdos.io;
const socket = tdos.socket;
const terminal = tdos.terminal;
const wait = tdos.wait;
const Socket = socket.Socket;
const Terminal = terminal.Terminal;

/// The most that a session prints at once.
pub const TEXT = 512;

pub const Size = struct { cols: u16, rows: u16 };

pub const NewSession = struct {
    options: terminal.Options,
    /// Typed for the user when the session begins.
    first_keys: []const u8 = "",
};

pub const BUSY = "\r\nAll sessions are in use. Try again later.\r\n";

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
pub fn now() u32 {
    return (tdos.net.status() catch return 0).ms;
}

pub fn passed(since: u32) u32 {
    return now() -% since;
}

fn shouldStop(is_service: bool) bool {
    if (is_service) return tdos.service.shouldStop();
    return tdos.sys.cStat() != 0 and (tdos.sys.cRawRead() | 0x20) == 'q';
}

pub fn Server(comptime Link: type) type {
    return struct {
        var clients: [MAX_CLIENTS]Client = @splat(.{});

        const Client = struct {
            used: bool = false,
            s: Socket = undefined,
            peer: socket.Peer = undefined,
            term: Terminal = undefined,
            link: Link = undefined,
            state: union(enum) {
                /// The protocol isn't ready for a session, since then. There is none yet.
                opening: u32,
                /// `LOGON` asks, since then.
                log_on: u32,
                /// Does the user want session `n` back?
                question: u32,
                running,
                /// The last words are on their way, since then.
                ending: u32,
            } = .running,
            /// To type when the user has a session for good.
            first_keys: []const u8 = "",
            /// Keys that the session has not taken since `keys_since`.
            keys: [512]u8 = undefined,
            keys_at: usize = 0,
            keys_len: usize = 0,
            keys_since: u32 = 0,
            /// It has taken none for `KEYS_TIME`, and more are thrown away at once.
            stuck: bool = false,
            /// From the session. Held back while there is a question.
            text: [TEXT]u8 = undefined,
            text_len: usize = 0,

            fn items(self: *const Client, list: []wait.Item) usize {
                list[0] = .ofSocket(self.s, self.link.wants(self.keys_len == 0 and self.state != .ending));
                switch (self.state) {
                    .opening, .ending, .question => return 1,
                    .log_on, .running => {},
                }
                const want: wait.Events = .{ .readable = self.link.canSay() and self.text_len == 0, .writable = self.keys_len > 0 };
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
                    var some = self.link.pump() catch return self.lost();
                    if (self.state == .ending) return !self.link.finished() and passed(self.state.ending) < KEYS_TIME;
                    if (self.state == .opening) {
                        some = self.open() or some;
                        if (self.state == .opening) {
                            if (!some) break;
                            continue;
                        }
                    }
                    some = (self.takeInput() catch return self.lost()) or some;
                    some = self.lookAtSession() or some;
                    some = self.takeOutput() or some;
                    if (!some) break;
                }
                return true;
            }

            /// Starts the session, when the protocol says which.
            fn open(self: *Client) bool {
                const new = self.link.newSession() orelse {
                    if (passed(self.state.opening) < LOGON_TIME) return false;
                    self.leave("");
                    return true;
                };
                self.term = Terminal.start(new.options) catch {
                    self.leave(BUSY);
                    return true;
                };
                self.first_keys = new.first_keys;
                self.state = .{ .log_on = now() };
                return true;
            }

            fn takeInput(self: *Client) socket.Error!bool {
                var some = false;
                if (self.keys_len == 0) {
                    self.keys_len = try self.link.keys(&self.keys, &some);
                    if (self.link.takeSize()) |size| self.term.setSize(size.cols, size.rows);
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
                if (!self.stuck) self.link.say("\x07");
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
                @memset(&self.keys, 0); // it can be a password
            }

            fn takeOutput(self: *Client) bool {
                if (self.state == .question or self.state == .ending or !self.link.canSay()) return false;
                if (self.text_len == 0) {
                    self.text_len = self.term.read(&self.text) catch {
                        if (self.state == .log_on) self.noteStranger();
                        self.term.release();
                        self.link.say("\r\n");
                        self.end();
                        return true;
                    };
                    // It can be the prompt already, which a question comes before.
                    if (self.lookAtSession()) return true;
                }
                if (self.text_len == 0) return false;
                self.link.say(self.text[0..self.text_len]);
                self.text_len = 0;
                return true;
            }

            fn end(self: *Client) void {
                self.link.finish();
                self.state = .{ .ending = now() };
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
                    self.link.say(std.fmt.bufPrint(&buf, "\r\nYour session {d} still runs. Go back to it (y/n)? ", .{n}) catch return);
                    return;
                }
                // It is new, so there is room.
                _ = self.term.write(self.first_keys) catch {};
            }

            fn answerQuestion(self: *Client, key: u8) void {
                const n = self.state.question;
                switch (key) {
                    'y', 'Y' => {
                        self.link.say("Y\r\n");
                        const st = terminal.status(self.term.number) catch return self.leave("");
                        const old = Terminal.claim(n) catch {
                            self.link.say("It has ended.\r\n");
                            return self.askAfter(&st, n + 1);
                        };
                        self.text_len = 0;
                        old.setSize(st.cols, st.rows);
                        endSession(self.term);
                        self.term = old;
                        self.state = .running;
                    },
                    'n', 'N' => {
                        self.link.say("N\r\n");
                        const st = terminal.status(self.term.number) catch return self.leave("");
                        self.askAfter(&st, n + 1);
                    },
                    else => {},
                }
            }

            /// Says goodbye. The session goes on, if somebody has worked in it.
            fn leave(self: *Client, words: []const u8) void {
                self.dropSession();
                self.link.say(words);
                self.end();
            }

            fn dropSession(self: *Client) void {
                switch (self.state) {
                    .running => self.term.release(),
                    .log_on => {
                        self.noteStranger();
                        endSession(self.term);
                    },
                    .question => endSession(self.term),
                    .opening => self.noteStranger(),
                    .ending => {},
                }
            }

            /// The connection is gone.
            fn lost(self: *Client) bool {
                self.dropSession();
                self.state = .{ .ending = 0 };
                return false;
            }

            fn close(self: *Client) void {
                self.link.stop();
                self.s.close();
                self.used = false;
            }
        };

        /// Takes connections to `port` until the service is to stop, or Q at the prompt.
        pub fn run(port: u16) usize {
            _ = terminal.status(terminal.FIRST_NUMBER) catch |err| if (err == error.NoTerminals) {
                io.writeFmt(Link.NAME ++ ": {s}\r\n", .{terminal.describe(err)});
                return 1;
            };
            const is_service = tdos.service.isService();
            while (true) {
                const listener = Socket.listen(port, 8) catch |err| {
                    // The service manager starts it again, when TCPIP is back.
                    io.writeFmt(Link.NAME ++ ": {s}\r\n", .{socket.describe(err)});
                    return 1;
                };
                io.writeFmt(Link.NAME ++ ": port {d}\r\n", .{port});
                if (is_service) tdos.service.reportReady() else io.writeLine("Q ends it");
                const stop = serve(listener, is_service);
                for (&clients) |*c| if (c.used) {
                    c.leave("\r\nThe " ++ Link.TITLE ++ " server ends.\r\n");
                    for (0..8) |_| if (!(c.link.pump() catch false)) break;
                    c.close();
                };
                listener.close();
                sweep();
                if (stop) return 0;
                // TCPIP has ended. It may be back soon.
                io.writeLine(Link.NAME ++ ": waits for TCPIP");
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

        /// True when it should stop, false when `TCPIP` is gone.
        fn serve(listener: Socket, is_service: bool) bool {
            while (true) {
                if (shouldStop(is_service)) return true;
                var items: [2 * MAX_CLIENTS + 1 + MAX_CLIENTS]wait.Item = undefined;
                items[0] = .ofSocket(listener, .{ .readable = true });
                var n: usize = 1;
                for (&clients) |*c| if (c.used) {
                    n += c.items(items[n..]);
                };
                for (dying) |d| if (d) |term| {
                    items[n] = .ofTerminal(term, .{ .readable = true });
                    n += 1;
                };
                _ = wait.wait(items[0..n], LOOK_TICKS) catch {
                    // Is it TCPIP? A session can't be the reason.
                    return false;
                };
                for (&clients) |*c| if (c.used and !c.step()) c.close();
                sweep();
                if (!items[0].got.any()) continue;
                var peer: socket.Peer = undefined;
                const s = listener.accept(0, &peer) catch |err| if (err == error.Again) continue else return false;
                welcome(s, peer);
            }
        }

        fn welcome(s: Socket, peer: socket.Peer) void {
            var strangers: usize = 0;
            var free: ?*Client = null;
            for (&clients) |*c| {
                if (!c.used) {
                    free = c;
                } else if (c.state == .log_on or c.state == .opening) strangers += 1;
            }
            const place = free orelse return refuse(s);
            if (strangers >= MAX_STRANGERS) return refuse(s);
            // One field at a time: a link can be too big for the stack.
            place.s = s;
            place.peer = peer;
            place.state = .{ .opening = now() };
            place.first_keys = "";
            place.keys_at = 0;
            place.keys_len = 0;
            place.stuck = false;
            place.text_len = 0;
            place.link.start(s) catch return refuse(s);
            place.used = true;
            // Else it would wait for the other side, which may say nothing.
            if (!place.step()) place.close();
        }

        fn refuse(s: Socket) void {
            Link.refuse(s);
            s.close();
        }
    };
}
