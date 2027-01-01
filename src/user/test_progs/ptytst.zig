//! Test program for pseudo terminals, functions 245 to 247 and 265
//! (`tests/run_terminals.py`): `PTYTST mode {arg}`.

const std = @import("std");
const tdos = @import("libtdos");
const io = tdos.io;
const sys = tdos.sys;
const terminal = tdos.terminal;
const wait = tdos.wait;
const Terminal = terminal.Terminal;

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    const mode = tdos.args.nextToken(&rest) orelse return 99;
    if (std.mem.eql(u8, mode, "HOLD")) {
        hold();
        return 0;
    }
    if (std.mem.eql(u8, mode, "ARGS")) args();
    if (std.mem.eql(u8, mode, "PIC")) picture(&rest);
    if (std.mem.eql(u8, mode, "SERVICE")) return serve();
    if (std.mem.eql(u8, mode, "AFTER")) afterLogOff();
    if (std.mem.eql(u8, mode, "MAKEDIR")) makeDirectories();
    if (std.mem.eql(u8, mode, "SIZE")) {
        var st: tdos.tdos.ConCtlStatus = .{};
        _ = tdos.tdos.conctlGetStatus(&st);
        io.writeFmt("SIZE {d} {d}\r\n", .{ st.cols, st.rows });
    }
    if (std.mem.eql(u8, mode, "CLAIM")) {
        const n = number(&rest);
        if (Terminal.claim(n)) |_| io.writeLine("CLAIMED") else |err| io.writeLine(@errorName(err));
    }
    if (std.mem.eql(u8, mode, "START")) {
        if (Terminal.start(.{})) |t| io.writeFmt("STARTED {d}\r\n", .{t.number}) else |err| io.writeLine(@errorName(err));
    }
    // Starts and ends `n` sessions, one after the other.
    if (std.mem.eql(u8, mode, "CYCLE")) {
        const n = number(&rest);
        for (0..n) |i| {
            const t = Terminal.start(.{}) catch |err| {
                io.writeFmt("CYCLE {d}: {s}\r\n", .{ i, @errorName(err) });
                return 1;
            };
            if (i % 2 == 0) _ = sys.pDelay(2);
            t.end();
            var items = [_]wait.Item{.ofTerminal(t, .{ .readable = true })};
            var buf: [100]u8 = undefined;
            while (true) {
                if ((wait.wait(&items, 500) catch 0) == 0) {
                    io.writeLine("CYCLE: SILENCE");
                    return 1;
                }
                _ = t.read(&buf) catch break;
            }
            t.release();
        }
        io.writeLine("CYCLES DONE");
    }
    return 0;
}

fn number(rest: *[]const u8) u32 {
    return std.fmt.parseInt(u32, tdos.args.nextToken(rest) orelse "0", 10) catch 0;
}

/// Commands from the keyboard, one a line. `text` has `~r` for Enter, `~g` for
/// `>` and `~X` for Ctrl-X.
///
///     S {user priv name}  start          C n         claim
///     R n                 release        E n         tell it to end
///     W n text            type           Z n c r     size
///     X n text            read until this text comes
///     O n seconds         read what comes in this time, or until it ends
///     L n first last      read the lines "LINE first" to "LINE last"
///     I n                 status         F           fault
///     G n seconds         read what comes until the prompt or for this time, and
///                         look at each picture code of `PTYTST PIC`
///     Q                   end
fn hold() void {
    var line: [130]u8 = undefined;
    while (true) {
        var rest = io.readPromptLine("PTY>", &line) orelse return;
        const cmd = tdos.args.nextToken(&rest) orelse continue;
        if (cmd[0] == 'Q') return;
        if (cmd[0] == 'F') @as(*volatile u8, @ptrFromInt(8)).* = 1;
        run(cmd[0], &rest) catch |err| io.writeFmt("ERROR {s}\r\n", .{@errorName(err)});
    }
}

/// What a program can still do when it has logged its user off: not much.
fn afterLogOff() void {
    io.writeFmt("LOGOFF {} LOGON {}\r\n", .{ tdos.logon.logOff(), tdos.logon.logOn(.{ .name = @splat('X'), .number = 0, .privileged = true, .drive = null, .command = "" }) });
    for ([_]*const [11]u8{ "USERID  SYS", "SYSLOG  SYS", "PUBLIC  TXT" }) |name| {
        var fcb: [36]u8 = @splat(0);
        fcb[0] = 1;
        fcb[1..12].* = name.*;
        const rc = sys.fOpen(&fcb);
        if (rc <= 3) _ = sys.fClose(&fcb);
        fcb = @splat(0);
        fcb[0] = 1;
        fcb[1..12].* = name.*;
        io.writeFmt("{s} {d} {d} {d}\r\n", .{ name, rc, sys.tdosOpenLen(&fcb), sys.fDelete(&fcb) });
    }
    // A file that is not open: the file server opens it when it is read.
    var secret: [128]u8 = @splat(0);
    _ = sys.fDmaOff(&secret);
    var fcb: [36]u8 = @splat(0);
    fcb[0] = 1;
    fcb[1..12].* = "USERID  SYS".*;
    io.writeFmt("READ {d}", .{sys.fReadSeq(&fcb)});
    fcb[32..36].* = @splat(0);
    io.writeFmt(" {d}", .{sys.fReadRand(&fcb)});
    io.writeFmt(" {s}\r\n", .{if (std.mem.allEqual(u8, &secret, 0)) "NOTHING" else "SECRETS"});
    io.writeFmt("DO {d}\r\n", .{sys.ecall(249, @intFromPtr(&fcb), 0, 0)});
    _ = sys.pCli("A:VER");
}

/// `FATDIR` makes a directory on drive A, however the request finds its way.
fn makeDirectories() void {
    for ([_]u8{ 0x10, 0x20, 0x30, 0x40 }, "PQRS") |route, letter| {
        var name: [128]u8 = @splat(0);
        name[0..5].* = "\\DIR".* ++ .{letter};
        var req: sys.TdosUserFunc = .{ .route_ch = route, .func_bl = 4, .buf_ptr = @intFromPtr(&name) };
        io.writeFmt("{x} {d}\r\n", .{ route, sys.tdosUserFunc(&req) });
    }
}

fn run(cmd: u8, rest: *[]const u8) !void {
    if (cmd == 'S') {
        var o: terminal.Options = .{};
        if (tdos.args.nextToken(rest)) |u| if (u[0] == 'L') {
            o.log_on = true;
        } else {
            const priv = tdos.args.nextToken(rest) orelse "0";
            o.user = .{ .number = try std.fmt.parseInt(u5, u, 10), .privileged = priv[0] == '1' };
            o.name = tdos.args.nextToken(rest) orelse "";
        };
        const t: Terminal = try .start(o);
        io.writeFmt("STARTED {d}\r\n", .{t.number});
        return;
    }
    const t: Terminal = .{ .number = number(rest) };
    switch (cmd) {
        'C' => _ = try Terminal.claim(t.number),
        'R' => t.release(),
        'E' => t.end(),
        'W' => {
            var keys: [130]u8 = undefined;
            const n = decode(&keys, std.mem.trimStart(u8, rest.*, " "));
            var at: usize = 0;
            while (at < n) {
                const took = try t.write(keys[at..n]);
                at += took;
                if (took != 0) continue;
                var items = [_]wait.Item{.ofTerminal(t, .{ .writable = true })};
                if (try wait.wait(&items, 50) == 0) {
                    io.writeFmt("FULL AFTER {d}\r\n", .{at});
                    return;
                }
            }
            io.writeFmt("TYPED {d}\r\n", .{at});
        },
        'Z' => {
            const cols = number(rest);
            t.setSize(@intCast(cols), @intCast(number(rest)));
        },
        'X' => {
            var want: [130]u8 = undefined;
            const n = decode(&want, std.mem.trimStart(u8, rest.*, " "));
            try readUntil(t, want[0..n]);
        },
        'O' => {
            const seconds = number(rest);
            io.writeStr("<<");
            var buf: [256]u8 = undefined;
            for (0..seconds * 5) |_| {
                _ = sys.pDelay(10);
                while (true) {
                    const n = t.read(&buf) catch |err| {
                        io.writeFmt(">> {s}\r\n", .{@errorName(err)});
                        return;
                    };
                    if (n == 0) break;
                    show(buf[0..n]);
                }
            }
            io.writeLine(">>");
        },
        'G' => try lookAtPictures(t, number(rest)),
        'L' => {
            const first = number(rest);
            try readLines(t, first, number(rest));
        },
        'I' => {
            const s = try terminal.status(t.number);
            io.writeFmt("HELD {} READY {d} UP {d} USER {d} FLAGS {d} SIZE {d} {d} LEAVE {d} NAME {s}\r\n", .{
                s.owner != 0, s.ready, s.up, s.user, s.flags, s.cols, s.rows, s.leave, s.name,
            });
        },
        else => return error.UnknownCommand,
    }
}

fn decode(out: []u8, text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        var ch = text[i];
        if (ch == '~' and i + 1 < text.len) {
            i += 1;
            ch = switch (text[i]) {
                'r' => '\r',
                'g' => '>',
                else => |c| c & 0x1F,
            };
        }
        out[n] = ch;
        n += 1;
    }
    return n;
}

/// Readable on the outer console, whatever it is.
fn show(bytes: []const u8) void {
    for (bytes) |ch| switch (ch) {
        '\r' => {},
        '\n' => io.writeByte('|'),
        0x20...'>' - 1, '>' + 1...0x7D => io.writeByte(ch),
        else => io.writeFmt("~{x:0>2}", .{ch}),
    };
}

var seen: [8192]u8 = undefined;
/// The end of what `readLines` has read, after its last line.
var rest_buf: [8192]u8 = undefined;
var rest_len: usize = 0;

fn readUntil(t: Terminal, want: []const u8) !void {
    var n: usize = 0;
    while (std.mem.indexOf(u8, seen[0..n], want) == null) {
        var items = [_]wait.Item{.ofTerminal(t, .{ .readable = true })};
        const count = try wait.wait(&items, 750);
        if (count == 0 or n == seen.len) {
            io.writeStr("NOT FOUND ");
            break;
        }
        if (items[0].got.leave) io.writeStr("LEAVE ");
        if (!items[0].got.readable and items[0].got.leave) break;
        n += t.read(seen[n..]) catch |err| {
            io.writeFmt("{s} ", .{@errorName(err)});
            break;
        };
    }
    io.writeStr("<<");
    show(seen[0..n]);
    io.writeLine(">>");
}

/// Every line has to come, in order.
fn readLines(t: Terminal, first: u32, last: u32) !void {
    var next = first;
    var n: usize = if (first == 0) 0 else rest_len;
    @memcpy(seen[0..n], rest_buf[0..n]);
    defer {
        rest_len = n;
        @memcpy(rest_buf[0..n], seen[0..n]);
    }
    while (next <= last) {
        var items = [_]wait.Item{.ofTerminal(t, .{ .readable = true })};
        if (try wait.wait(&items, 750) == 0) {
            io.writeFmt("SILENCE BEFORE {d}\r\n", .{next});
            return;
        }
        n += try t.read(seen[n..]);
        var from: usize = 0;
        while (std.mem.indexOfScalarPos(u8, seen[0..n], from, '\n')) |end| {
            if (next > last) break;
            const text = std.mem.trim(u8, seen[from..end], "\r\n");
            from = end + 1;
            if (!std.mem.startsWith(u8, text, "LINE ")) continue;
            const got = std.fmt.parseInt(u32, text[5..], 10) catch 0xFFFF_FFFF;
            if (got != next) {
                io.writeFmt("LINE {d} IS \"{s}\"\r\n", .{ next, text });
                return;
            }
            next += 1;
        }
        std.mem.copyForwards(u8, seen[0 .. n - from], seen[from..n]);
        n -= from;
    }
    io.writeFmt("ALL LINES TO {d}\r\n", .{last});
}

/// `PIC pieces size {END|FAULT|SPIN|KEY}`: writes pieces of a picture. At the last word
/// it stops in the middle of the last one: it ends, or goes on after a key.
fn picture(rest: *[]const u8) void {
    const pieces = number(rest);
    const size = number(rest);
    const stop = tdos.args.nextToken(rest) orelse "";
    var buf: [256]u8 = undefined;
    for (0..pieces) |i| {
        io.writeFmt("\x1b_Ga=T,i={d};", .{i});
        var at: usize = 0;
        while (at < size) {
            if (stop.len > 0 and i == pieces - 1 and at >= size / 2) switch (stop[0]) {
                'E' => return,
                'F' => @as(*volatile u8, @ptrFromInt(8)).* = 1,
                'S' => while (true) asm volatile ("" ::: .{ .memory = true }),
                else => if (at < size / 2 + buf.len) {
                    _ = sys.cRawIo(0xFD);
                },
            };
            const n = @min(buf.len, size - at);
            for (buf[0..n], at..) |*b, j| b.* = letterOf(i, j);
            io.writeStr(buf[0..n]);
            at += n;
        }
        io.writeStr("\x1b\\");
    }
    io.writeLine("PICTURE DONE");
}

fn letterOf(piece: usize, at: usize) u8 {
    return 'A' + @as(u8, @intCast((piece + at) % 26));
}

/// Shows text as it is, whole pieces as `[first-last]`, and other codes as `[PART n]`
/// with the number of good letters, or `[BAD n]`.
fn lookAtPictures(t: Terminal, seconds: u32) !void {
    io.writeStr("<<");
    defer io.writeLine(">>");
    var buf: [512]u8 = undefined;
    var inside = false;
    var keys = false;
    var esc = false;
    var bad = false;
    var piece: u32 = 0;
    var size: u32 = 0;
    var first: ?u32 = null;
    var next: u32 = 0;
    var last: [2]u8 = @splat(0);
    defer if (first) |f| io.writeFmt("[{d}-{d}]", .{ f, next - 1 });
    var left: u32 = seconds * 50;
    while (left > 0) {
        var items = [_]wait.Item{.ofTerminal(t, .{ .readable = true })};
        if (try wait.wait(&items, @min(left, 5)) == 0) {
            left -= @min(left, 5);
            if (std.mem.eql(u8, &last, "A}")) return;
            continue;
        }
        for (buf[0..try t.read(&buf)]) |ch| {
            if (inside and !esc and ch != 0x1B) {
                if (ch == ';' and keys) keys = false else if (keys) {
                    if (ch >= '0' and ch <= '9') piece = piece * 10 + (ch - '0');
                } else {
                    if (ch != letterOf(piece, size)) bad = true;
                    size += 1;
                }
                continue;
            }
            if (ch == 0x1B) {
                esc = true;
                continue;
            }
            if (esc and ch == '_') {
                inside = true;
                keys = true;
                bad = false;
                piece = 0;
                size = 0;
            } else if (esc and inside) {
                inside = false;
                const whole = ch == '\\' and !bad and size % 100 == 0;
                if (first) |f| if (!whole or piece != next) {
                    io.writeFmt("[{d}-{d}]", .{ f, next - 1 });
                    first = null;
                };
                if (!whole) io.writeFmt("[{s} {d}]", .{ if (bad or ch != '\\') "BAD" else "PART", size });
                if (whole and first == null) first = piece;
                next = piece + 1;
            } else if (!esc or ch != '\\') {
                if (first) |f| io.writeFmt("[{d}-{d}]", .{ f, next - 1 });
                first = null;
                show(&.{ch});
                last = .{ last[1], ch };
            }
            esc = false;
        }
    }
    if (inside) io.writeStr("[OPEN]");
}

/// A service that holds a session, and waits without a limit.
fn serve() usize {
    const t = Terminal.claim(terminal.FIRST_NUMBER) catch Terminal.start(.{}) catch |err| {
        io.writeLine(@errorName(err));
        return 1;
    };
    tdos.service.reportReady();
    while (true) {
        var items = [_]wait.Item{ .stop, .ofTerminal(t, .{ .readable = true }) };
        const n = wait.wait(&items, wait.FOREVER) catch 0;
        if (n == 0) return 2;
        if (items[0].got.readable) {
            io.writeLine("ASKED TO STOP");
            return 0;
        }
        var buf: [100]u8 = undefined;
        const got = t.read(&buf) catch return 3;
        show(buf[0..got]);
    }
}

fn same(what: []const u8, got: anyerror!usize, want: anyerror!usize) void {
    const g: []const u8 = if (got) |_| "a value" else |e| @errorName(e);
    const w: []const u8 = if (want) |_| "a value" else |e| @errorName(e);
    if (!std.mem.eql(u8, g, w)) io.writeFmt("BAD {s}: {s}, not {s}\r\n", .{ what, g, w });
}

fn numberOf(r: anyerror!Terminal) anyerror!usize {
    return (try r).number;
}

fn args() void {
    const own = terminal.status(1) catch unreachable;
    same("own session", numberOf(Terminal.claim(own.self)), error.BadParameter);
    for ([_]u32{ 0, 5, 10, 19, 101, 0x1_0001, 0xFFFF_FFFF }) |n| same("number", numberOf(Terminal.claim(n)), error.BadParameter);
    same("no session", numberOf(Terminal.claim(4)), error.Ended);
    var buf: [600]u8 = undefined;
    same("read, not held", (Terminal{ .number = 11 }).read(&buf), error.NotHeld);
    same("write, not held", (Terminal{ .number = 1 }).write("x"), error.NotHeld);
    var item = [_]wait.Item{.ofTerminal(.{ .number = 11 }, .{ .readable = true })};
    same("wait, not held", wait.wait(&item, 0), error.NotOwner);
    item[0].kind = 9;
    same("kind", wait.wait(&item, 0), error.BadParameter);
    var many: [wait.MAX_ITEMS + 1]wait.Item = @splat(.stop);
    same("no items", wait.wait(many[0..0], 0), error.BadParameter);
    same("too many items", wait.wait(&many, 0), error.BadParameter);
    same("all items", wait.wait(many[0..wait.MAX_ITEMS], 0), 0);
    const outside: usize = 0xE000_0000;
    for ([_]usize{ 245, 246, 247 }) |f| {
        const res: isize = @bitCast(sys.ecall(f, outside, 0, 0));
        if (res != -4) io.writeFmt("BAD block of {d}: {d}\r\n", .{ f, res });
    }
    var s: terminal.Status = .{ .op = 99, .number = 1 };
    if (@as(isize, @bitCast(sys.ecall(245, @intFromPtr(&s), 0, 0))) != -4) io.writeLine("BAD op");
    s = .{ .op = 3, .user = 32, .flags = 1 };
    if (@as(isize, @bitCast(sys.ecall(245, @intFromPtr(&s), 0, 0))) != -4) io.writeLine("BAD user");

    // All of them, and no more.
    var n: usize = 0;
    while (Terminal.start(.{})) |_| n += 1 else |err| same("one more", err, error.TooMany);
    io.writeFmt("{d} TERMINALS\r\n", .{n});
    const t: Terminal = .{ .number = 11 };
    same("empty read", t.read(buf[0..0]), 0);
    const bad = extern struct { number: u32, buf: usize, len: u32 }{ .number = 11, .buf = outside, .len = 5 };
    for ([_]usize{ 246, 247 }) |f| {
        _ = sys.pDelay(10);
        const res: isize = @bitCast(sys.ecall(f, @intFromPtr(&bad), 0, 0));
        if (res != -4) io.writeFmt("BAD buffer of {d}: {d}\r\n", .{ f, res });
    }
    // Ends all of them at once.
    for (11..19) |i| (Terminal{ .number = @intCast(i) }).end();
    for (11..19) |i| {
        const x: Terminal = .{ .number = @intCast(i) };
        while (x.read(&buf)) |_| _ = sys.pDelay(1) else |err| same("end", err, error.Ended);
        same("write after the end", x.write("x"), error.Ended);
        x.release();
        same("released", x.read(&buf), error.NotHeld);
    }
    io.writeLine("ARGS DONE");
}
