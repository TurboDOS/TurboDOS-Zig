//! Function 268: a program serves calls that other machines make with T-function 41.
//! Module `USRSUP`.
//!
//! In TurboDOS 86 the modules behind T-function 41 are in the operating system.
//! `USRSUP` gives each a name and a range of function numbers, and `NETSVC` calls it
//! for other machines. Here a program can be such a module, for other machines only:
//! the kernel's own modules (`SESCTL`, `SVCCTL` and so on) can't be reached from
//! outside, because nobody has logged on there. Of `NETSVC` there is nothing more
//! than this and T-function 0.

const std = @import("std");
const builtin = @import("builtin");
const build_options = if (builtin.is_test) struct {
    pub const has_usrsup = true;
} else @import("build_options");
const hal = if (builtin.is_test) TestHal else @import("hal");
const dspchr = if (builtin.is_test) TestDspchr else @import("dspchr.zig");
const msgfmt = @import("msgfmt.zig");
const netmgr = if (builtin.is_test) TestNetmgr else @import("netmgr.zig");

pub const enabled = build_options.has_usrsup;

const MAX_MODULES = 4;
/// Most functions of one module. Module `i` has the numbers from `1 + 32 * i` on.
const MAX_FUNCTIONS = 32;
/// Calls that wait for a program or for its answer, of all modules together.
const MAX_CALLS = 16;

pub const Result = enum(i32) {
    ok = 0,
    /// Another program has this name, or the caller has another module.
    busy = -2,
    /// The caller has no module, or not this call.
    not_owner = -3,
    bad_parameter = -4,
    too_many = -12,
    not_privileged = -13,

    fn value(self: Result) isize {
        return @backingInt(self);
    }
};

const Operation = enum(usize) {
    provide = 1,
    next = 2,
    answer = 3,
    /// Milliseconds since the start of the system, 32 bits. They begin again after 49 days.
    clock = 4,
    _,
};

/// Block of `provide`.
pub const Definition = extern struct {
    name: [8]u8,
    functions: u8,
};

/// Block of `next` and `answer`.
pub const Call = extern struct {
    id: u32 = 0,
    /// Who calls: the machine, and the process there.
    node: u16 = 0,
    process: u8 = 0,
    /// The function, from 0 on.
    function: u8 = 0,
    /// Register BH.
    argument: u8 = 0,
    /// Register AL of the answer.
    result: u8 = 0,
    reserved: [6]u8 = @splat(0),
    /// It goes back with the answer.
    record: [msgfmt.MSG_REC_LEN]u8 = @splat(0),
};

comptime {
    if (@sizeOf(Definition) != 9) @compileError("Definition must be 9 bytes");
    if (@sizeOf(Call) != 144) @compileError("Call must be 144 bytes");
}

const Module = struct {
    owner: *dspchr.Process,
    def: Definition,
    /// The owner waits for a call.
    waits: bool = false,
    /// The owner ends. Its place is free only when all open calls have an answer.
    ending: bool = false,
};

const Slot = struct {
    state: enum { free, waiting, taken } = .free,
    module: u8 = 0,
    id: u32 = 0,
    len: u8 = 0,
    message: [MESSAGE_LEN]u8 = undefined,
};

const MESSAGE_LEN = msgfmt.MSG_BASE_LEN + msgfmt.MSG_REC_LEN;

var modules: [MAX_MODULES]?Module = @splat(null);
var slots: [MAX_CALLS]Slot = @splat(.{});
var next_id: u32 = 1;

fn mine() ?usize {
    const me = dspchr.currentProcess() orelse return null;
    for (modules, 0..) |module, i| if (module) |m| if (m.owner == me) return i;
    return null;
}

/// A request from another machine, in the process of `netmgr`. True: it is served
/// here. The answer, if it is known already, is sent at once.
pub fn onRequest(msg: []const u8) bool {
    if (msg.len < msgfmt.MSG_BASE_LEN or msg.len > MESSAGE_LEN) return false;
    const head: *const msgfmt.MsgHeader = @ptrCast(msg.ptr);
    const regs: *const msgfmt.MsgRegs = @ptrCast(msg[msgfmt.MSG_HDR_LEN..]);
    if (regs.user_flags & msgfmt.USR_TFN == 0 or head.fcd & msgfmt.FCD_CONT != 0) return false;
    // The caller's program ends. It has nothing open here.
    if (regs.cl == 0) {
        sendAnswer(msg, 0, null);
        return true;
    }
    if (regs.cl != 41 or msg.len != MESSAGE_LEN or head.fcd & msgfmt.FCD_REQ_REC == 0) return false;
    if (regs.bl == 0) {
        sendAnswer(msg, lookUp(msg[msgfmt.MSG_BASE_LEN..][0..8]), msg[msgfmt.MSG_BASE_LEN..]);
        return true;
    }
    const i = (regs.bl - 1) / MAX_FUNCTIONS;
    const module = if (i < modules.len) &modules[i] else return false;
    if (module.* == null or module.*.?.ending or (regs.bl - 1) % MAX_FUNCTIONS >= module.*.?.def.functions) return false;
    const slot = for (&slots) |*s| {
        if (s.state == .free) break s;
    } else return false;
    slot.* = .{ .state = .waiting, .module = @intCast(i), .id = next_id, .len = @intCast(msg.len) };
    @memcpy(slot.message[0..msg.len], msg);
    next_id +%= 1;
    if (module.*.?.waits) dspchr.wakeDelayed(module.*.?.owner);
    return true;
}

/// The first function number of a module, or 0. The end of the name is zeros or spaces.
fn lookUp(name: *const [8]u8) u8 {
    var wanted = name.*;
    std.mem.replaceScalar(u8, &wanted, 0, ' ');
    for (modules, 0..) |module, i| if (module) |m| {
        if (!m.ending and std.mem.eql(u8, &m.def.name, &wanted)) return @intCast(1 + i * MAX_FUNCTIONS);
    };
    return 0;
}

/// `NETMGR`: destination and source change places. Waits until it is sent.
fn sendAnswer(request: []const u8, result: u8, record: ?[]const u8) void {
    var buf: [msgfmt.MSG_MAX_LEN]u8 = undefined;
    var len = netmgr.buildNosvcReply(request, &buf) catch return;
    buf[msgfmt.MSG_HDR_LEN] = result;
    if (record) |r| {
        @memcpy(buf[msgfmt.MSG_BASE_LEN..][0..r.len], r);
    } else len = msgfmt.MSG_BASE_LEN;
    buf[0] = @intCast(len);
    netmgr.sendNoWait(buf[0..len]) catch {}; // the caller has gone
}

pub noinline fn call(op: usize, block: usize, privileged: bool, mem: anytype) isize {
    const bad = Result.bad_parameter.value();
    switch (@as(Operation, @fromBackingInt(op))) {
        .provide => {
            var def: Definition = undefined;
            if (!mem.copyFromUser(std.mem.asBytes(&def), block)) return bad;
            return if (privileged) provide(def) else Result.not_privileged.value();
        },
        .next => {
            const slot = firstWaiting(mine() orelse return Result.not_owner.value()) orelse return 0;
            const c = describe(slot);
            if (!mem.copyToUser(block, std.mem.asBytes(&c))) return bad;
            slot.state = .taken;
            return 1;
        },
        .answer => {
            var c: Call = undefined;
            if (!mem.copyFromUser(std.mem.asBytes(&c), block)) return bad;
            const i = mine() orelse return Result.not_owner.value();
            for (&slots) |*s| if (s.state == .taken and s.module == i and s.id == c.id) {
                // `sendAnswer` waits, so the place is free only after it.
                sendAnswer(s.message[0..s.len], c.result, &c.record);
                s.state = .free;
                return 0;
            };
            return Result.not_owner.value();
        },
        .clock => {
            const ms: u32 = @truncate(hal.ticks50Hz() * 20);
            return if (mem.copyToUser(block, std.mem.asBytes(&ms))) 0 else bad;
        },
        _ => return bad,
    }
}

fn provide(def: Definition) isize {
    const me = dspchr.currentProcess() orelse return Result.bad_parameter.value();
    if (def.functions == 0 or def.functions > MAX_FUNCTIONS) return Result.bad_parameter.value();
    if (mine() != null or lookUp(&def.name) != 0) return Result.busy.value();
    for (&modules) |*m| if (m.* == null) {
        m.* = .{ .owner = me, .def = def };
        std.mem.replaceScalar(u8, &m.*.?.def.name, 0, ' ');
        return 0;
    };
    return Result.too_many.value();
}

fn firstWaiting(module: usize) ?*Slot {
    var first: ?*Slot = null;
    for (&slots) |*s| if (s.state == .waiting and s.module == module) {
        if (first == null or s.id -% first.?.id > std.math.maxInt(u32) / 2) first = s;
    };
    return first;
}

fn describe(slot: *const Slot) Call {
    const head: *const msgfmt.MsgHeader = @ptrCast(&slot.message);
    const regs: *const msgfmt.MsgRegs = @ptrCast(slot.message[msgfmt.MSG_HDR_LEN..]);
    return .{
        .id = slot.id,
        .node = head.oid,
        .process = head.opr,
        .function = (regs.bl - 1) % MAX_FUNCTIONS,
        .argument = regs.bh,
        .record = slot.message[msgfmt.MSG_BASE_LEN..].*,
    };
}

/// At the end of every program: whoever waits for an answer of it gets an error.
pub fn endProgram() void {
    const i = mine() orelse return;
    modules[i].?.ending = true;
    defer modules[i] = null;
    for (&slots) |*s| if (s.state != .free and s.module == i) {
        sendAnswer(s.message[0..s.len], 0xFF, s.message[msgfmt.MSG_BASE_LEN..s.len]);
        s.state = .free;
    };
}

// --- For `waitmgr` ---

/// Is there a call for the caller's module? Null: it has none.
pub fn ready() ?bool {
    return firstWaiting(mine() orelse return null) != null;
}

pub fn setWaited(on: bool) void {
    if (mine()) |i| modules[i].?.waits = on;
}

// --- Host unit tests ---

const TestHal = struct {
    pub fn ticks50Hz() u64 {
        return 1 << 40;
    }
};

const TestDspchr = struct {
    pub const Process = struct { id: u8 };
    var procs = [_]Process{ .{ .id = 5 }, .{ .id = 6 } };
    var current: usize = 0;
    var woken: usize = 0;

    pub fn currentProcess() ?*Process {
        return &procs[current];
    }
    pub fn wakeDelayed(_: *Process) void {
        woken += 1;
    }
};

const TestNetmgr = struct {
    var last: [msgfmt.MSG_MAX_LEN]u8 = undefined;
    var last_len: usize = 0;
    var sent: usize = 0;
    /// Another process that runs while the message goes out.
    var meanwhile: ?*const fn () void = null;

    /// As in `netmgr`, which has a test of its own for it.
    pub fn buildNosvcReply(req: []const u8, out: *[msgfmt.MSG_MAX_LEN]u8) error{InvalidLength}!usize {
        @memcpy(out[0..req.len], req);
        out[1..3].* = req[4..6].*;
        out[4..6].* = req[1..3].*;
        out[10] = req[10] | msgfmt.FCD_REPLY;
        return req.len;
    }
    pub fn sendNoWait(msg: []const u8) error{PeerCrashed}!void {
        @memcpy(last[0..msg.len], msg);
        last_len = msg.len;
        sent += 1;
        if (meanwhile) |f| f();
    }
};

const TestMem = struct {
    pub fn copyFromUser(_: TestMem, to: []u8, from: usize) bool {
        if (from == 0) return false;
        @memcpy(to, @as([*]const u8, @ptrFromInt(from)));
        return true;
    }
    pub fn copyToUser(_: TestMem, to: usize, from: []const u8) bool {
        if (to == 0) return false;
        @memcpy(@as([*]u8, @ptrFromInt(to)), from);
        return true;
    }
};

fn testMessage(bl: u8, bh: u8, text: []const u8) [MESSAGE_LEN]u8 {
    var m: [MESSAGE_LEN]u8 = @splat(0);
    m[0..19].* = .{ MESSAGE_LEN, 0x20, 1, 1, 0x30, 1, 0x30, 1, 9, 0, 0x50, 0, 41, 0, 0x20, 1, bl, bh, msgfmt.USR_TFN };
    @memcpy(m[19..][0..text.len], text);
    return m;
}

test "a program gets the calls of its module, in order, and its answers go back" {
    const expect = std.testing.expect;
    const mem: TestMem = .{};
    var def: Definition = .{ .name = "ATTACH\x00\x00".*, .functions = 6 };
    try expect(!onRequest(&testMessage(1, 0, "")));
    try expect(onRequest(&testMessage(0, 0, "ATTACH")) and TestNetmgr.last[11] == 0);

    try expect(call(1, @intFromPtr(&def), false, mem) == -13);
    try expect(call(1, 0, true, mem) == -4 and call(5, @intFromPtr(&def), true, mem) == -4);
    try expect(call(1, @intFromPtr(&def), true, mem) == 0);
    TestDspchr.current = 1;
    try expect(call(1, @intFromPtr(&def), true, mem) == -2);
    def.name = "OTHER   ".*;
    try expect(call(1, @intFromPtr(&def), true, mem) == 0);
    TestDspchr.current = 0;

    // By name, with zeros or spaces at its end.
    try expect(onRequest(&testMessage(0, 0, "ATTACH")) and TestNetmgr.last[11] == 1);
    try expect(onRequest(&testMessage(0, 0, "OTHER   ")) and TestNetmgr.last[11] == 33);
    try expect(onRequest(&testMessage(0, 0, "SESCTL  ")) and TestNetmgr.last[11] == 0);

    var c: Call = .{};
    try expect(call(2, @intFromPtr(&c), true, mem) == 0);
    setWaited(true);
    try expect(ready().? == false);
    for (0..3) |i| try expect(onRequest(&testMessage(2, @intCast(i), "FROM")));
    try expect(TestDspchr.woken == 3 and ready().?);
    try expect(!onRequest(&testMessage(7, 0, "")) and !onRequest(&testMessage(200, 0, "")));
    const before = TestNetmgr.sent;
    for (0..3) |i| {
        try expect(call(2, 0, true, mem) == -4); // a bad address loses nothing
        try expect(call(2, @intFromPtr(&c), true, mem) == 1);
        try expect(c.node == 0x0130 and c.process == 9 and c.function == 1 and c.argument == i);
        try expect(std.mem.eql(u8, c.record[0..5], "FROM\x00"));
        c.result = 0xFB;
        c.record[0..2].* = "ok".*;
        TestDspchr.current = 1;
        try expect(call(3, @intFromPtr(&c), true, mem) == -3); // another program
        TestDspchr.current = 0;
        try expect(call(3, @intFromPtr(&c), true, mem) == 0);
        try expect(call(3, @intFromPtr(&c), true, mem) == -3); // only once
        const r = TestNetmgr.last[0..TestNetmgr.last_len];
        try expect(r.len == MESSAGE_LEN and r[1] == 0x30 and r[4] == 0x20 and r[11] == 0xFB and r[17] == i);
        try expect(r[10] == 0xD0 and std.mem.eql(u8, r[19..23], "okOM"));
    }
    try expect(TestNetmgr.sent == before + 3 and !ready().?);

    // No more than there is room for, and an error for all when the program ends.
    for (0..MAX_CALLS) |_| try expect(onRequest(&testMessage(1, 0, "")));
    try expect(!onRequest(&testMessage(1, 0, "")) and call(2, @intFromPtr(&c), true, mem) == 1);
    endProgram();
    try expect(TestNetmgr.sent == before + 3 + MAX_CALLS and TestNetmgr.last[11] == 0xFF);
    try expect(ready() == null and call(2, @intFromPtr(&c), true, mem) == -3);
    TestDspchr.current = 1;
    endProgram();
}

test "a new program doesn't get the calls of one that ends" {
    const expect = std.testing.expect;
    const mem: TestMem = .{};
    const Other = struct {
        var result: isize = -99;
        fn run() void {
            if (result != -99) return;
            result = -98;
            defer TestDspchr.current = 0;
            const refused = !onRequest(&testMessage(1, 0, ""));
            TestDspchr.current = 1;
            var def: Definition = .{ .name = "ATTACH  ".*, .functions = 6 };
            var c: Call = undefined;
            const m: TestMem = .{};
            if (refused and call(1, @intFromPtr(&def), true, m) == 0) result = call(2, @intFromPtr(&c), true, m);
        }
    };
    var def: Definition = .{ .name = "ATTACH  ".*, .functions = 6 };
    TestDspchr.current = 0;
    try expect(call(1, @intFromPtr(&def), true, mem) == 0);
    for (0..3) |_| try expect(onRequest(&testMessage(1, 0, "")));
    TestNetmgr.meanwhile = Other.run;
    endProgram();
    TestNetmgr.meanwhile = null;
    try expect(Other.result == 0 and ready() == null);
    TestDspchr.current = 1;
    endProgram();
    TestDspchr.current = 0;
}

test "only T-functions 0 and 41 with whole messages" {
    const expect = std.testing.expect;
    var m = testMessage(0, 0, "ATTACH");
    m[18] = 0; // a C-function
    try expect(!onRequest(&m));
    m[18] = msgfmt.USR_TFN;
    m[12] = 33;
    try expect(!onRequest(&m));
    m[12] = 41;
    try expect(!onRequest(m[0..100]) and !onRequest(m[0..19]) and !onRequest(m[0..11]));
    m[10] = 0x54; // more would follow
    try expect(!onRequest(&m));
    m[10] = 0x10;
    m[12] = 0;
    m[0] = 19;
    try expect(onRequest(m[0..19]) and TestNetmgr.last_len == 19 and TestNetmgr.last[11] == 0);
}
