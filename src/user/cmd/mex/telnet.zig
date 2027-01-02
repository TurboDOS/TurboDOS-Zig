//! The Telnet protocol as a client speaks it (RFC 854, 856, 858): IAC, BINARY,
//! ECHO and SUPPRESS-GO-AHEAD. No system calls, so that it can be tested on any
//! machine. The server side is `src/user/cmd/telnetd/protocol.zig`.

const std = @import("std");

pub const IAC = 255;
pub const DONT = 254;
pub const DO = 253;
pub const WONT = 252;
pub const WILL = 251;
pub const SB = 250;
pub const SE = 240;

pub const BINARY = 0;
pub const ECHO = 1;
pub const SUPPRESS_GO_AHEAD = 3;

/// The longest answer to one byte.
const MAX_ANSWER = 3;

pub const Telnet = struct {
    parse: enum { data, command, option, sub, sub_command } = .data,
    verb: u8 = 0,
    /// The last key was CR: LF or NUL after it belongs to it.
    after_cr: bool = false,

    we_binary: bool = false,
    we_suppress: bool = false,
    they_binary: bool = false,
    they_echo: bool = false,
    they_suppress: bool = false,
    asked_binary: bool = false,
    asked_suppress: bool = false,

    answers: [64]u8 = @splat(0),
    answers_len: usize = 0,

    /// Asks for BINARY both ways and for SUPPRESS-GO-AHEAD. Call once, after the
    /// connection is open.
    pub fn start(self: *Telnet) void {
        self.askBinary();
        self.asked_suppress = true;
        self.reply(DO, SUPPRESS_GO_AHEAD);
        self.reply(WILL, SUPPRESS_GO_AHEAD);
        self.we_suppress = true;
    }

    /// Asks again for BINARY both ways, for a file transfer.
    pub fn askBinary(self: *Telnet) void {
        if (!self.asked_binary or !self.we_binary) {
            self.asked_binary = true;
            self.reply(WILL, BINARY);
        }
        if (!self.they_binary) self.reply(DO, BINARY);
    }

    pub fn binaryReady(self: *const Telnet) bool {
        return self.we_binary and self.they_binary;
    }

    /// Takes what has come from the network, puts the data bytes in `keys`, and
    /// returns how many. `rest` is what it has not looked at, because there is no
    /// room for more answers or keys: come again when they are gone.
    pub fn input(self: *Telnet, rest: *[]const u8, keys: []u8) usize {
        var n: usize = 0;
        while (rest.len > 0 and n < keys.len and self.answers_len + MAX_ANSWER <= self.answers.len) {
            const c = rest.*[0];
            rest.* = rest.*[1..];
            if (self.next(c)) |key| {
                keys[n] = key;
                n += 1;
            }
        }
        return n;
    }

    fn next(self: *Telnet, c: u8) ?u8 {
        switch (self.parse) {
            .data => {
                if (c == IAC) {
                    self.parse = .command;
                    return null;
                }
                const belongs = self.after_cr and (c == '\n' or c == 0);
                self.after_cr = c == '\r' and !self.they_binary;
                return if (belongs) null else c;
            },
            .sub => {
                if (c == IAC) self.parse = .sub_command;
                return null;
            },
            .sub_command => {
                if (c == IAC) {
                    self.parse = .sub;
                    return null;
                }
                if (c == SE) {
                    self.parse = .data;
                    return null;
                }
                return self.command(c);
            },
            .command => return self.command(c),
            .option => {
                self.parse = .data;
                self.negotiate(self.verb, c);
                return null;
            },
        }
    }

    fn command(self: *Telnet, c: u8) ?u8 {
        self.parse = .data;
        switch (c) {
            IAC => {
                self.after_cr = false;
                return IAC;
            },
            WILL, WONT, DO, DONT => {
                self.verb = c;
                self.parse = .option;
            },
            SB => self.parse = .sub,
            else => {},
        }
        return null;
    }

    /// An option is answered only when that changes or refuses something, so that
    /// the two sides can't answer each other for ever.
    fn negotiate(self: *Telnet, verb: u8, option: u8) void {
        if (verb == DO or verb == DONT) {
            const on: *bool = switch (option) {
                BINARY => &self.we_binary,
                SUPPRESS_GO_AHEAD => &self.we_suppress,
                else => return if (verb == DO) self.reply(WONT, option),
            };
            if (on.* == (verb == DO)) return;
            on.* = verb == DO;
            self.reply(if (on.*) WILL else WONT, option);
        } else {
            const on: *bool = switch (option) {
                BINARY => &self.they_binary,
                ECHO => &self.they_echo,
                SUPPRESS_GO_AHEAD => &self.they_suppress,
                else => return if (verb == WILL) self.reply(DONT, option),
            };
            const asked = (option == BINARY and self.asked_binary) or
                (option == SUPPRESS_GO_AHEAD and self.asked_suppress);
            if (option == BINARY) self.asked_binary = false;
            if (option == SUPPRESS_GO_AHEAD) self.asked_suppress = false;
            if (on.* == (verb == WILL)) return;
            on.* = verb == WILL;
            if (!asked) self.reply(if (on.*) DO else DONT, option);
        }
    }

    fn reply(self: *Telnet, verb: u8, option: u8) void {
        self.answer(&.{ IAC, verb, option });
    }

    fn answer(self: *Telnet, bytes: []const u8) void {
        if (self.answers_len + bytes.len > self.answers.len) return;
        @memcpy(self.answers[self.answers_len..][0..bytes.len], bytes);
        self.answers_len += bytes.len;
    }

    /// Moves the answers to `out`, which has room for `answers.len` bytes.
    pub fn takeAnswers(self: *Telnet, out: []u8) usize {
        const n = self.answers_len;
        @memcpy(out[0..n], self.answers[0..n]);
        self.answers_len = 0;
        return n;
    }

    /// The longest that `output` makes of `len` bytes.
    pub fn longest(len: usize) usize {
        return 2 * len;
    }

    /// What the user or a protocol sends, as Telnet sends it.
    pub fn output(self: *Telnet, text: []const u8, out: []u8) usize {
        var n: usize = 0;
        for (text) |c| {
            if (c == IAC) {
                out[n] = IAC;
                n += 1;
            }
            out[n] = c;
            n += 1;
            if (c == '\r' and !self.we_binary) {
                out[n] = 0;
                n += 1;
            }
        }
        return n;
    }
};

const t = std.testing;

fn expectKeys(tel: *Telnet, sent: []const u8, wanted: []const u8) !void {
    var keys: [100]u8 = undefined;
    var rest = sent;
    const n = tel.input(&rest, &keys);
    try t.expectEqual(0, rest.len);
    try t.expectEqualSlices(u8, wanted, keys[0..n]);
}

fn expectAnswers(tel: *Telnet, wanted: []const u8) !void {
    var out: [64]u8 = undefined;
    try t.expectEqualSlices(u8, wanted, out[0..tel.takeAnswers(&out)]);
}

test "start asks for binary and suppress go-ahead" {
    var tel: Telnet = .{};
    tel.start();
    try expectAnswers(&tel, &.{
        IAC, WILL, BINARY, IAC, DO,  BINARY,
        IAC, DO,   SUPPRESS_GO_AHEAD, IAC, WILL, SUPPRESS_GO_AHEAD,
    });
}

test "keys, ends of lines, and 255" {
    var tel: Telnet = .{};
    try expectKeys(&tel, "DIR\r\nVER\r\x00\r\r\n\n", "DIR\rVER\r\r\r\n");
    try expectKeys(&tel, "a\r", "a\r");
    try expectKeys(&tel, "\nb\xFF", "b");
    try expectKeys(&tel, "\xFF\xFF\xF1c", "\xFFc");
    var out: [100]u8 = undefined;
    try t.expectEqualStrings("a\r\x00x\xFF\xFF", out[0..tel.output("a\rx\xFF", &out)]);
}

test "the server HELLO is accepted, other options refused" {
    var tel: Telnet = .{};
    tel.start();
    var hello: [64]u8 = undefined;
    _ = tel.takeAnswers(&hello);
    try expectKeys(&tel, &.{ IAC, WILL, ECHO, IAC, WILL, SUPPRESS_GO_AHEAD, IAC, DO, 31 }, "");
    try expectAnswers(&tel, &.{ IAC, DO, ECHO, IAC, WONT, 31 });
    try t.expect(tel.they_echo and tel.they_suppress);
    try expectKeys(&tel, &.{ IAC, DO, BINARY, IAC, WILL, BINARY }, "");
    try expectAnswers(&tel, &.{ IAC, WILL, BINARY });
    try t.expect(tel.binaryReady());
}

test "binary mode leaves every byte alone" {
    var tel: Telnet = .{ .we_binary = true, .they_binary = true };
    try expectKeys(&tel, &.{ '\r', '\n', '\r', 0, IAC, IAC }, "\r\n\r\x00\xFF");
    var out: [100]u8 = undefined;
    try t.expectEqualStrings("\rx\xFF\xFF", out[0..tel.output("\rx\xFF", &out)]);
}

test "anything at all can come, in any pieces" {
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var tel: Telnet = .{};
    tel.start();
    var keys: [16]u8 = undefined;
    var answers: [64]u8 = undefined;
    for (0..20000) |_| {
        var buf: [40]u8 = undefined;
        for (&buf) |*b| b.* = if (random.boolean()) random.intRangeAtMost(u8, 240, 255) else random.uintLessThan(u8, 32);
        var rest: []const u8 = buf[0..random.uintAtMost(usize, buf.len)];
        while (rest.len > 0) {
            const before = rest.len;
            _ = tel.input(&rest, &keys);
            if (rest.len == before or random.boolean()) try t.expect(tel.takeAnswers(&answers) <= answers.len);
        }
    }
}
