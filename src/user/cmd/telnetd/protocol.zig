//! The Telnet protocol as a server speaks it (RFC 854 to 858, 1073, 1143): what is
//! a key and what is not. No system calls, so that it can be tested on any machine.

const std = @import("std");

const IAC = 255;
const DONT = 254;
const DO = 253;
const WONT = 252;
const WILL = 251;
const SB = 250;
const AYT = 246;
const SE = 240;

const BINARY = 0;
const ECHO = 1;
const SUPPRESS_GO_AHEAD = 3;
const WINDOW_SIZE = 31;

/// The longest answer to one byte.
const MAX_ANSWER = YES.len;
const YES = "\r\n[Yes]\r\n";
const HELLO = [_]u8{ IAC, WILL, ECHO, IAC, WILL, SUPPRESS_GO_AHEAD, IAC, DO, WINDOW_SIZE };

pub const Size = struct { cols: u16, rows: u16 };

pub const Telnet = struct {
    parse: enum { data, command, option, sub, sub_command } = .data,
    verb: u8 = 0,
    /// The last key was CR: LF or NUL after it belongs to it.
    after_cr: bool = false,
    /// The last output was CR. If no LF follows, NUL does.
    cr_sent: bool = false,

    /// Options of ours that are on. ECHO and SUPPRESS_GO_AHEAD are offered at once.
    we_binary: bool = false,
    we_echo: bool = true,
    we_suppress: bool = true,
    /// Options of the other side.
    they_binary: bool = false,
    they_suppress: bool = false,
    they_size: bool = false,
    /// `HELLO` has asked for it, and no answer has come.
    size_asked: bool = true,

    sub: [5]u8 = undefined,
    sub_len: usize = 0,
    /// Told by the other side, for the caller to take.
    size: ?Size = null,

    answers: [64]u8 = HELLO ++ @as([64 - HELLO.len]u8, @splat(0)),
    answers_len: usize = HELLO.len,

    /// Takes what has come from the network, puts the keys in it into `keys`, and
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
                if (c == IAC) self.parse = .sub_command else self.subByte(c);
                return null;
            },
            .sub_command => {
                if (c == IAC) {
                    self.parse = .sub;
                    self.subByte(c);
                    return null;
                }
                if (c == SE) {
                    self.parse = .data;
                    self.endOfSub();
                    return null;
                }
                // IAC SE is missing, and this is the next command.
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
            SB => {
                self.sub_len = 0;
                self.parse = .sub;
            },
            AYT => self.answer(YES),
            else => {},
        }
        return null;
    }

    fn subByte(self: *Telnet, c: u8) void {
        if (self.sub_len < self.sub.len) self.sub[self.sub_len] = c;
        self.sub_len +|= 1;
    }

    fn endOfSub(self: *Telnet) void {
        if (self.sub_len != 5 or self.sub[0] != WINDOW_SIZE or !self.they_size) return;
        self.size = .{
            .cols = std.mem.readInt(u16, self.sub[1..3], .big),
            .rows = std.mem.readInt(u16, self.sub[3..5], .big),
        };
    }

    /// An option is answered only when that changes or refuses something, so that
    /// the two sides can't answer each other for ever.
    fn negotiate(self: *Telnet, verb: u8, option: u8) void {
        if (verb == DO or verb == DONT) {
            const on: *bool = switch (option) {
                BINARY => &self.we_binary,
                ECHO => &self.we_echo,
                SUPPRESS_GO_AHEAD => &self.we_suppress,
                else => return if (verb == DO) self.reply(WONT, option),
            };
            if (on.* == (verb == DO)) return;
            on.* = verb == DO;
            self.reply(if (on.*) WILL else WONT, option);
        } else {
            const on: *bool = switch (option) {
                BINARY => &self.they_binary,
                SUPPRESS_GO_AHEAD => &self.they_suppress,
                WINDOW_SIZE => &self.they_size,
                else => return if (verb == WILL) self.reply(DONT, option),
            };
            const asked = option == WINDOW_SIZE and self.size_asked;
            if (option == WINDOW_SIZE) self.size_asked = false;
            if (on.* == (verb == WILL)) return;
            on.* = verb == WILL;
            if (!asked) self.reply(if (on.*) DO else DONT, option);
        }
    }

    fn reply(self: *Telnet, verb: u8, option: u8) void {
        self.answer(&.{ IAC, verb, option });
    }

    fn answer(self: *Telnet, bytes: []const u8) void {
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
        return 2 * len + 1;
    }

    /// What a session has printed, as Telnet sends it.
    pub fn output(self: *Telnet, text: []const u8, out: []u8) usize {
        var n: usize = 0;
        for (text) |c| {
            if (self.cr_sent and c != '\n') {
                out[n] = 0;
                n += 1;
            }
            self.cr_sent = c == '\r' and !self.we_binary;
            if (c == IAC) {
                out[n] = IAC;
                n += 1;
            }
            out[n] = c;
            n += 1;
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

test "keys, ends of lines, and 255" {
    var tel: Telnet = .{};
    try expectKeys(&tel, "DIR\r\nVER\r\x00\r\r\n\n", "DIR\rVER\r\r\r\n");
    try expectKeys(&tel, "a\r", "a\r");
    try expectKeys(&tel, "\nb\xFF", "b"); // in pieces
    try expectKeys(&tel, "\xFF\xFF\xF1c", "\xFFc"); // IAC NOP
    var out: [100]u8 = undefined;
    try t.expectEqualStrings("a\r\nb\r\x00c\xFF\xFF\r", out[0..tel.output("a\r\nb\rc\xFF\r", &out)]);
    try t.expectEqualStrings("\n", out[0..tel.output("\n", &out)]);
}

test "options are answered once" {
    var tel: Telnet = .{};
    try expectAnswers(&tel, &HELLO);
    // These accept what we have offered and asked for.
    try expectKeys(&tel, &.{ IAC, DO, ECHO, IAC, DO, SUPPRESS_GO_AHEAD, IAC, WILL, WINDOW_SIZE }, "");
    try expectAnswers(&tel, "");
    try expectKeys(&tel, &.{ IAC, DO, 5, IAC, WILL, 24, IAC, DONT, 5, IAC, WONT, 24 }, "");
    try expectAnswers(&tel, &.{ IAC, WONT, 5, IAC, DONT, 24 });
    try expectKeys(&tel, &.{ IAC, DONT, ECHO, IAC, DONT, ECHO, IAC, DO, ECHO }, "");
    try expectAnswers(&tel, &.{ IAC, WONT, ECHO, IAC, WILL, ECHO });
    try expectKeys(&tel, &.{ 'x', IAC, AYT, 'y' }, "xy");
    try expectAnswers(&tel, YES);
    // No window size: refused, then offered after all.
    var other: Telnet = .{ .answers_len = 0 };
    try expectKeys(&other, &.{ IAC, WONT, WINDOW_SIZE }, "");
    try expectAnswers(&other, "");
    try expectKeys(&other, &.{ IAC, WILL, WINDOW_SIZE }, "");
    try expectAnswers(&other, &.{ IAC, DO, WINDOW_SIZE });
}

test "binary mode leaves every byte alone" {
    var tel: Telnet = .{ .answers_len = 0 };
    try expectKeys(&tel, &.{ IAC, DO, BINARY, IAC, WILL, BINARY, '\r', '\n', '\r', 0, IAC, IAC }, "\r\n\r\x00\xFF");
    try expectAnswers(&tel, &.{ IAC, WILL, BINARY, IAC, DO, BINARY });
    var out: [100]u8 = undefined;
    try t.expectEqualStrings("\rx\r\xFF\xFF", out[0..tel.output("\rx\r\xFF", &out)]);
}

test "the size of the window, right and wrong" {
    var tel: Telnet = .{};
    try expectKeys(&tel, &.{ IAC, SB, WINDOW_SIZE, 0, 80, 0, 24, IAC, SE }, "");
    try t.expect(tel.size == null); // it hasn't said WILL
    try expectKeys(&tel, &.{ IAC, WILL, WINDOW_SIZE, IAC, SB, WINDOW_SIZE, 0, IAC, IAC, 0, 50, IAC, SE, 'a' }, "a");
    try t.expectEqual(Size{ .cols = 255, .rows = 50 }, tel.size.?);
    tel.size = null;
    try expectKeys(&tel, &.{ IAC, SB, WINDOW_SIZE, 0, 80, 0, IAC, SE, IAC, SB, 24, 1, 2, 3, 4, IAC, SE }, "");
    try expectKeys(&tel, [_]u8{ IAC, SB, WINDOW_SIZE } ++ "0123456789" ++ [_]u8{ IAC, SE }, "");
    try t.expect(tel.size == null);
    try expectKeys(&tel, &.{ IAC, SB, 1, 2, IAC, AYT, 'b' }, "b"); // SE is missing
}

test "anything at all can come, in any pieces" {
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var tel: Telnet = .{};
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
