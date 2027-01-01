//! `ATTACHD`: the module `ATTACH` for other machines of the network, so that `tdattach`
//! on Linux reaches this one through tdfsd. Each `tdattach` gets a session of its own,
//! which begins with `LOGON`. `src/user/remote/server.zig` has what it shares with
//! `TELNETD` and `SSHD`.
//!
//! The calls are those of `ATTACH` version 3 (docs/attach.md in tdfsd). A caller is its
//! machine and process, which come from the message and not from what the record claims.

const std = @import("std");
const tdos = @import("libtdos");
const remote = @import("remote");

const calls = tdos.calls;
const terminal = tdos.terminal;
const Call = calls.Call;

const VERSION = 3;
/// Who doesn't call for so many milliseconds has gone. `tdattach` calls 10 times a second.
const CALL_TIME = 10_000;
const CALLS_AT_ONCE = 16;
const NOBODY: u8 = 0xFF;
/// The sessions of the machine's own console are 1 to 4. Privileged users can join them.
const CONSOLES = 4;
const LAST: u8 = terminal.LAST_NUMBER;
const COUNT: u8 = 1 + LAST - terminal.FIRST_NUMBER;
/// Places in the record.
const TEXT_LEN = 16;

const Function = enum(u8) { attach = 0, exchange = 1, local_display = 2, lock = 3, attention = 4, state = 5, _ };
const FUNCTIONS = 6;

/// Answers of `attach`. FF is also what every function says to somebody who is not
/// attached.
const ATTACHED = 0xFB;
const NO_SESSION = 0xFD;
const BUSY = 0xFE;
const GONE = 0xFF;

const Caller = struct {
    node: u16,
    process: u8,

    fn of(call: *const Call) Caller {
        return .{ .node = call.node, .process = call.process };
    }

    fn is(self: Caller, other: Caller) bool {
        return self.node == other.node and self.process == other.process;
    }
};

/// A connection, from the first call to `attach` on.
const Line = struct {
    used: bool = false,
    caller: Caller = undefined,
    /// The call to `attach`, while it has no answer.
    attaching: ?Call = null,
    /// The caller has detached.
    detached: bool = false,
    /// The session has ended, or the user has left it with the attention key.
    over: bool = false,
    /// The session asked for. 0: a new one. Null: `LOGON` and the question decide.
    wanted: ?u32 = null,
    /// The session that the caller knows of, and the one it has now.
    told: u32 = 0,
    number: u32 = 0,
    last_call: u32 = 0,
    attention: ?u8 = null,
    in: [256]u8 = undefined,
    in_len: usize = 0,
    out: [2048]u8 = undefined,
    out_len: usize = 0,
};

/// One more than the server has, for a caller that attaches again.
var lines: [COUNT + 1]Line = @splat(.{});

/// The last connections that have ended, for the calls that still come.
const Past = struct { caller: Caller, told: u32, number: u32, over: bool, since: u32 };
var past: [16]?Past = @splat(null);
var past_at: usize = 0;

fn lineOf(caller: Caller) ?*Line {
    for (&lines) |*l| if (l.used and !l.detached and l.caller.is(caller)) return l;
    return null;
}

fn pastOf(caller: Caller) ?Past {
    for (0..past.len) |i| {
        const p = past[(past_at + past.len - 1 - i) % past.len] orelse return null;
        if (p.caller.is(caller)) return p;
    }
    return null;
}

const NetworkDoor = struct {
    pub const NEEDS = "the network";
    pub const now = calls.now;
    pub const describe = calls.describe;

    pub const Handle = struct {
        line: *Line,

        pub fn close(self: Handle) void {
            const l = self.line;
            past[past_at] = .{ .caller = l.caller, .told = l.told, .number = l.number, .over = l.over, .since = calls.now() };
            past_at = (past_at + 1) % past.len;
            @memset(&l.in, 0); // it can be a password
            l.* = .{};
        }
    };

    pub const Conn = struct {
        s: Handle,

        pub fn writeName(self: *const Conn) void {
            tdos.io.writeFmt("machine {X:0>4}", .{self.s.line.caller.node});
        }
    };

    pub fn open(_: u16) calls.Error!NetworkDoor {
        try calls.provide("ATTACH  ", FUNCTIONS);
        return .{};
    }

    /// The system does it when the program ends.
    pub fn close(_: NetworkDoor) void {}

    pub fn item(_: NetworkDoor) tdos.wait.Item {
        return .call;
    }

    /// Whatever a caller sends comes through `accept`.
    pub fn itemOf(_: Handle, _: tdos.wait.Events) ?tdos.wait.Item {
        return null;
    }

    pub fn isBack() bool {
        return true;
    }

    /// Serves the calls that have come, up to one that the server has to act on.
    pub fn accept(_: NetworkDoor) calls.Error!?Conn {
        var call: Call = undefined;
        // Not for ever: the sessions want to be served too, and the service can be told to stop.
        for (0..CALLS_AT_ONCE) |_| {
            if (!calls.next(&call)) break;
            const line = lineOf(.of(&call));
            if (line) |l| l.last_call = calls.now();
            switch (@as(Function, @fromBackingInt(call.function))) {
                .attach => {
                    if (call.argument == 0xFF) {
                        if (attach(&call, line)) |new| return .{ .s = .{ .line = new } };
                        continue;
                    }
                    if (line) |l| l.detached = true;
                    call.answer(GONE);
                    // The session is free before the next call asks for it.
                    if (line != null) return null;
                },
                .exchange => exchange(&call, line),
                // There is no local display here to turn off or to lock.
                .local_display, .lock => call.answer(if (line != null) 0 else GONE),
                .attention => call.answer(if (line) |l| attention(l) else GONE),
                .state => state(&call, line),
                _ => call.answer(GONE),
            }
        }
        return null;
    }
};

fn isNumber(n: u8) bool {
    return (n >= 1 and n <= CONSOLES) or (n >= terminal.FIRST_NUMBER and n <= LAST);
}

/// A new connection. Null: the call has its answer.
fn attach(call: *Call, old: ?*Line) ?*Line {
    const r = &call.record;
    const from = std.mem.eql(u8, r[0..4], "FROM");
    const number: u8 = if (from) r[6] else 0;
    const how: packed struct(u8) { new: bool, force: bool, reserved: u6 } = @bitCast(if (from) r[7] else 0);
    if (number != 0 and !isNumber(number)) {
        describe(call, 0);
        call.answer(NO_SESSION);
        return null;
    }
    const line = for (&lines) |*l| {
        if (!l.used) break l;
    } else {
        refuseCall(call);
        return null;
    };
    if (old) |l| l.detached = true;
    line.* = .{
        .used = true,
        .caller = .of(call),
        .attaching = call.*,
        .wanted = if (how.new) 0 else if (number != 0) number else null,
        .last_call = calls.now(),
    };
    return line;
}

fn refuseCall(call: *Call) void {
    describe(call, 0);
    call.answer(BUSY);
}

/// Puts into the record what this module is, and the session.
fn describe(call: *Call, number: u32) void {
    const r = &call.record;
    const caller = call.node;
    @memset(r, 0);
    r[0..6].* = "ATTACH".*;
    r[6] = VERSION;
    r[7] = FUNCTIONS;
    if (number != 0) std.mem.writeInt(u16, r[8..10], caller, .little);
    std.mem.writeInt(u16, r[10..12], ownNode(), .little);
    std.mem.writeInt(u16, r[12..14], CALL_TIME / 20, .little);
    r[14] = @intCast(number);
    r[16] = LAST;
    r[17] = 1;
}

fn ownNode() u16 {
    var info: tdos.sys.TdosNodeInfo = .{};
    _ = tdos.sys.tdosNodeInfo(&info);
    return info.unit;
}

/// Types what the caller has sent, and brings it what the session has printed.
fn exchange(call: *Call, line: ?*Line) void {
    const r = &call.record;
    const l = line orelse {
        const over = if (pastOf(.of(call))) |p| p.over else false;
        @memset(r, 0);
        if (over) r[0..3].* = "END".*;
        return call.answer(GONE);
    };
    var one = [1]u8{call.argument};
    var typed: []const u8 = if (call.argument == NOBODY) "" else &one;
    if (typed.len == 0 and std.mem.eql(u8, r[0..4], "FROM")) {
        typed = r[TEXT_LEN + 1 ..][0..@min(r[TEXT_LEN], r.len - TEXT_LEN - 1)];
    }
    // All or nothing, else the caller doesn't know what to send again.
    const taken = typed.len <= l.in.len - l.in_len;
    if (taken) {
        @memcpy(l.in[l.in_len..][0..typed.len], typed);
        l.in_len += typed.len;
    }
    @memset(r, 0);
    const n = @min(l.out_len, r.len - 1);
    r[0] = @intCast(n);
    @memcpy(r[1..][0..n], l.out[0..n]);
    l.out_len -= n;
    std.mem.copyForwards(u8, l.out[0..l.out_len], l.out[n..][0..l.out_len]);
    call.answer(if (taken) 0 else 1);
}

/// Types the session's attention character, and drops all that still waits.
fn attention(l: *Line) u8 {
    const st = terminal.status(l.number) catch return 1;
    if (st.attention == 0) return 1;
    l.attention = st.attention;
    @memset(&l.in, 0); // it can be a password
    l.in_len = 0;
    return 0;
}

/// 0: session BH is free. 1: it is in use. 2: the caller has left it, and it goes on.
/// Nobody has logged on for this call, so it tells no names, and 2 only to a caller that
/// has just detached: the next one can have the same number in the network.
fn state(call: *Call, line: ?*Line) void {
    const asked = call.argument;
    if (!isNumber(asked)) return call.answer(GONE);
    var number: u32 = asked;
    var mine = false;
    if (line == null) if (pastOf(.of(call))) |p| if (p.told == asked and calls.now() -% p.since < 1000) {
        // The user may have gone back to an older one.
        number = p.number;
        mine = true;
    };
    const st = terminal.status(number) catch return call.answer(GONE);
    if (number <= CONSOLES and st.up == 0) return call.answer(GONE);
    describe(call, number);
    call.record[8..10].* = .{ 0, 0 };
    call.answer(if (st.up == 0) 0 else if (mine and st.owner == 0) 2 else 1);
}

const Link = struct {
    pub const NAME = "ATTACHD";
    pub const TITLE = "ATTACH";
    pub const Door = NetworkDoor;
    pub const CONSOLES = true;

    line: *Line,

    pub fn start(self: *Link, s: Door.Handle) !void {
        self.* = .{ .line = s.line };
    }

    pub fn stop(self: *Link) void {
        self.refuseAttach();
    }

    pub fn refuse(s: Door.Handle) void {
        const link: Link = .{ .line = s.line };
        link.refuseAttach();
    }

    fn refuseAttach(self: *const Link) void {
        if (self.line.attaching) |*call| refuseCall(call);
        self.line.attaching = null;
    }

    pub fn newSession(_: *Link) ?remote.NewSession {
        return .{ .options = .{ .log_on = true } };
    }

    pub fn opened(self: *Link, number: u32) void {
        const l = self.line;
        l.number = number;
        if (l.attaching) |*call| {
            l.told = number;
            describe(call, number);
            call.answer(ATTACHED);
        }
        l.attaching = null;
    }

    pub fn wanted(self: *const Link) ?u32 {
        return self.line.wanted;
    }

    pub fn wants(_: *const Link, _: bool) tdos.wait.Events {
        return .{};
    }

    pub fn canSay(self: *const Link) bool {
        return self.line.out.len - self.line.out_len >= remote.TEXT;
    }

    pub fn say(self: *Link, text: []const u8) void {
        const l = self.line;
        const n = @min(text.len, l.out.len - l.out_len);
        @memcpy(l.out[l.out_len..][0..n], text[0..n]);
        l.out_len += n;
    }

    pub fn finish(self: *Link) void {
        self.line.over = true;
    }

    pub fn finished(self: *const Link) bool {
        return self.line.out_len == 0;
    }

    pub fn pump(self: *Link) tdos.socket.Error!bool {
        if (self.line.detached or calls.now() -% self.line.last_call > CALL_TIME) return error.Reset;
        return false;
    }

    pub fn keys(self: *Link, buf: []u8, some: *bool) tdos.socket.Error!usize {
        const l = self.line;
        const n = @min(buf.len, l.in_len);
        if (n == 0) return 0;
        some.* = true;
        @memcpy(buf[0..n], l.in[0..n]);
        l.in_len -= n;
        std.mem.copyForwards(u8, l.in[0..l.in_len], l.in[n..][0..l.in_len]);
        @memset(l.in[l.in_len..][0..n], 0); // it can be a password
        return n;
    }

    pub fn takeAttention(self: *Link) ?u8 {
        defer self.line.attention = null;
        return self.line.attention;
    }

    pub fn takeSize(_: *Link) ?remote.Size {
        return null;
    }
};

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    if (tdos.args.nextToken(&rest) != null) {
        tdos.io.writeLine("Usage: ATTACHD");
        return 1;
    }
    return remote.Server(Link).run(0);
}
