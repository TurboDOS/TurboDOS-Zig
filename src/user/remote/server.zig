//! The part that the servers for sessions over the network share (`TELNETD`, `SSHD`,
//! `ATTACHD`, `SERIALD`):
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
//!
//! Without TCP it also has a `Door`, which takes the place of `TcpDoor` here, and then
//! `socket` above is a `Door.Handle`. It can have these as well:
//!
//! - `opened(link, number)`: the session that this connection has now.
//! - `wanted(link) ?u32`: the session that the user has asked for, instead of the
//!   question about old ones. 0: a new one.
//! - `CONSOLES`: privileged users can ask for the sessions of the machine's own console
//!   too. They share them with whoever is there.
//! - `takeAttention(link) ?u8`: a key that goes before all others, which are dropped.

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

/// How connections come over TCP. `Error` in any function of a door means that no more
/// come, until `isBack`.
pub const TcpDoor = struct {
    pub const Handle = Socket;
    pub const Conn = struct {
        s: Socket,
        peer: socket.Peer,

        fn writeName(self: *const Conn) void {
            const a = self.peer.addr;
            io.writeFmt("{d}.{d}.{d}.{d}", .{ a[0], a[1], a[2], a[3] });
        }
    };
    pub const describe = socket.describe;
    /// What it needs, for the log.
    pub const NEEDS = "TCPIP";
    pub const now = tcpNow;

    listener: Socket,

    fn open(port: u16) socket.Error!TcpDoor {
        const self: TcpDoor = .{ .listener = try Socket.listen(port, 8) };
        return self;
    }

    fn close(self: TcpDoor) void {
        self.listener.close();
    }

    fn item(self: TcpDoor) wait.Item {
        return .ofSocket(self.listener, .{ .readable = true });
    }

    fn itemOf(s: Socket, want: wait.Events) ?wait.Item {
        return .ofSocket(s, want);
    }

    /// The next connection, when `item` was ready. Null: there is none (any more).
    fn accept(self: TcpDoor) socket.Error!?Conn {
        var conn: Conn = undefined;
        conn.s = self.listener.accept(0, &conn.peer) catch |err| return if (err == error.Again) null else err;
        return conn;
    }

    fn isBack() bool {
        _ = socket.localAddress() catch return false;
        return true;
    }
};

const tcpNow = now;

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
    const Door = if (@hasDecl(Link, "Door")) Link.Door else TcpDoor;
    return struct {
        fn since(start: u32) u32 {
            return Door.now() -% start;
        }

        var clients: [MAX_CLIENTS]Client = @splat(.{});

        const Client = struct {
            used: bool = false,
            conn: Door.Conn = undefined,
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
                const n: usize = if (Door.itemOf(self.conn.s, self.link.wants(self.keys_len == 0 and self.state != .ending))) |item| blk: {
                    list[0] = item;
                    break :blk 1;
                } else 0;
                switch (self.state) {
                    .opening, .ending, .question => return n,
                    .log_on, .running => {},
                }
                const want: wait.Events = .{ .readable = self.link.canSay() and self.text_len == 0, .writable = self.keys_len > 0 };
                // The end of a session is always reported. Who waits for the network alone
                // can't do anything about it yet.
                if (!want.any()) return n;
                list[n] = .ofTerminal(self.term, want);
                return n + 1;
            }

            /// Does what is possible without waiting. False when the connection is over.
            fn step(self: *Client) bool {
                // Not for ever: others want to be served too.
                for (0..8) |_| {
                    var some = self.link.pump() catch return self.lost();
                    if (self.state == .ending) return !self.link.finished() and since(self.state.ending) < KEYS_TIME;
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
                    if (since(self.state.opening) < LOGON_TIME) return false;
                    self.leave("");
                    return true;
                };
                self.term = Terminal.start(new.options) catch {
                    self.leave(BUSY);
                    return true;
                };
                self.first_keys = new.first_keys;
                self.opened();
                self.state = .{ .log_on = Door.now() };
                return true;
            }

            fn opened(self: *Client) void {
                if (@hasDecl(Link, "opened")) self.link.opened(self.term.number);
            }

            fn takeInput(self: *Client) socket.Error!bool {
                var some = false;
                if (@hasDecl(Link, "takeAttention")) if (self.link.takeAttention()) |key| {
                    self.keys[0] = key;
                    self.keys_at = 0;
                    self.keys_len = 1;
                    self.keys_since = Door.now();
                    some = true;
                };
                if (self.keys_len == 0) {
                    self.keys_len = try self.link.keys(&self.keys, &some);
                    if (self.link.takeSize()) |size| self.term.setSize(size.cols, size.rows);
                    if (self.keys_len > 0) self.keys_since = Door.now();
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
                    self.keys_since = Door.now();
                    self.stuck = false;
                }
                if (self.keys_len == 0 or (!self.stuck and since(self.keys_since) < KEYS_TIME)) return n > 0 or some;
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
                self.state = .{ .ending = Door.now() };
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
                if (since(self.state.log_on) < LOGON_TIME) return false;
                self.leave("\r\nToo late. Connect again.\r\n");
                return true;
            }

            /// For the log: somebody may be guessing passwords.
            fn noteStranger(self: *const Client) void {
                io.writeStr("No log-on from ");
                self.conn.writeName();
                io.writeStr("\r\n");
            }

            fn loggedOn(self: *Client, st: *const terminal.Status) void {
                io.writeFmt("{s} from ", .{st.name});
                self.conn.writeName();
                io.writeFmt(", session {d}\r\n", .{st.number});
                if (@hasDecl(Link, "wanted")) if (self.link.wanted()) |n| {
                    if (n == 0 or n == st.number) {
                        self.state = .running;
                        _ = self.term.write(self.first_keys) catch {};
                        return;
                    }
                    if (mayHave(st, n) and self.goBack(st, n)) return;
                    var buf: [60]u8 = undefined;
                    self.link.say(std.fmt.bufPrint(&buf, "\r\nSession {d} is not there, not yours, or in use.\r\n", .{n}) catch "");
                };
                self.askAfter(st, terminal.FIRST_NUMBER);
            }

            /// Asks about the next session of this user that nobody has, from `first` on.
            fn askAfter(self: *Client, st: *const terminal.Status, first: u32) void {
                self.state = .running;
                var n = first;
                while (n <= terminal.LAST_NUMBER) : (n += 1) {
                    if (n == st.number) continue;
                    if (!mayHave(st, n)) continue;
                    self.state = .{ .question = n };
                    var buf: [80]u8 = undefined;
                    self.link.say(std.fmt.bufPrint(&buf, "\r\nYour session {d} still runs. Go back to it (y/n)? ", .{n}) catch return);
                    return;
                }
                // It is new, so there is room.
                _ = self.term.write(self.first_keys) catch {};
            }

            fn isConsole(n: u32) bool {
                return n < terminal.FIRST_NUMBER;
            }

            /// Is session `n` one of this user, and free?
            fn mayHave(st: *const terminal.Status, n: u32) bool {
                const old = terminal.status(n) catch return false;
                if (isConsole(n)) return @hasDecl(Link, "CONSOLES") and st.flags & 2 != 0 and old.up != 0 and old.owner == 0;
                if (old.up == 0 or old.owner != 0 or old.flags != st.flags or !std.mem.eql(u8, &old.name, &st.name)) return false;
                // Privileged users can have changed the number there.
                return old.user == st.user or st.flags & 2 != 0;
            }

            /// Takes session `n` instead of the one that `LOGON` has run in.
            fn goBack(self: *Client, st: *const terminal.Status, n: u32) bool {
                const old = (if (isConsole(n)) Terminal.share(n) else Terminal.claim(n)) catch return false;
                if (isConsole(n)) io.writeFmt("{s} joins session {d}\r\n", .{ st.name, n });
                self.text_len = 0;
                old.setSize(st.cols, st.rows);
                endSession(self.term);
                self.term = old;
                self.state = .running;
                self.opened();
                return true;
            }

            fn answerQuestion(self: *Client, key: u8) void {
                const n = self.state.question;
                switch (key) {
                    'y', 'Y' => {
                        self.link.say("Y\r\n");
                        const st = terminal.status(self.term.number) catch return self.leave("");
                        if (self.goBack(&st, n)) return;
                        self.link.say("It has ended.\r\n");
                        self.askAfter(&st, n + 1);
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
                self.conn.s.close();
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
                var door = Door.open(port) catch |err| {
                    // The service manager starts it again, when TCPIP is back.
                    io.writeFmt(Link.NAME ++ ": {s}\r\n", .{Door.describe(err)});
                    return 1;
                };
                if (port != 0) io.writeFmt(Link.NAME ++ ": port {d}\r\n", .{port});
                if (is_service) tdos.service.reportReady() else io.writeLine("Q ends it");
                const stop = serve(&door, is_service);
                for (&clients) |*c| if (c.used) {
                    c.leave("\r\nThe " ++ Link.TITLE ++ " server ends.\r\n");
                    for (0..8) |_| if (!(c.link.pump() catch false)) break;
                    c.close();
                };
                door.close();
                sweep();
                if (stop) return 0;
                // `TCPIP` has ended. It may be back soon.
                io.writeLine(Link.NAME ++ ": waits for " ++ Door.NEEDS);
                while (true) {
                    if (shouldStop(is_service)) return 0;
                    sweep();
                    if (Door.isBack()) break;
                    _ = tdos.sys.pDelay(LOOK_TICKS);
                }
            }
        }

        /// True when it should stop, false when `TCPIP` is gone.
        fn serve(door: *Door, is_service: bool) bool {
            while (true) {
                if (shouldStop(is_service)) return true;
                var items: [2 * MAX_CLIENTS + 1 + MAX_CLIENTS]wait.Item = undefined;
                items[0] = door.item();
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
                const conn = door.accept() catch return false;
                if (conn) |new| welcome(new);
                // It can have brought something for the others too.
                if (Door != TcpDoor) for (&clients) |*c| if (c.used and !c.step()) c.close();
            }
        }

        fn welcome(conn: Door.Conn) void {
            var strangers: usize = 0;
            var free: ?*Client = null;
            for (&clients) |*c| {
                if (!c.used) {
                    free = c;
                } else if (c.state == .log_on or c.state == .opening) strangers += 1;
            }
            const place = free orelse return refuse(conn.s);
            if (strangers >= MAX_STRANGERS) return refuse(conn.s);
            // One field at a time: a link can be too big for the stack.
            place.conn = conn;
            place.state = .{ .opening = Door.now() };
            place.first_keys = "";
            place.keys_at = 0;
            place.keys_len = 0;
            place.stuck = false;
            place.text_len = 0;
            place.link.start(conn.s) catch return refuse(conn.s);
            place.used = true;
            // Else it would wait for the other side, which may say nothing.
            if (!place.step()) place.close();
        }

        fn refuse(s: Door.Handle) void {
            Link.refuse(s);
            s.close();
        }
    };
}
