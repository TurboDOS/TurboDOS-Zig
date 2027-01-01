//! Test program for functions 242 to 244 (`tests/run_tcpip.py`): `NETTST mode`.

const std = @import("std");
const tdos = @import("libtdos");
const sys = tdos.sys;
const io = tdos.io;
const net = tdos.net;

const NOT_OWNER: i32 = -3;
const BAD: i32 = -4;

var frame: [net.MAX_FRAME]u8 = undefined;

/// A block as the kernel sees it: address, length, ticks to wait.
fn raw(func: usize, buf: usize, len: u32, wait: u32) i32 {
    const block: extern struct { buf: usize, len: u32, wait: u32 } = .{ .buf = buf, .len = len, .wait = wait };
    return @truncate(@as(isize, @bitCast(sys.ecall(func, @intFromPtr(&block), 0, 0))));
}

fn same(what: []const u8, got: i32, want: i32) bool {
    if (got == want) return true;
    io.writeFmt("{s}: {d}, not {d}\r\n", .{ what, got, want });
    return false;
}

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    const mode = tdos.args.nextToken(&rest) orelse return 99;
    const here = @intFromPtr(&frame);

    if (std.mem.eql(u8, mode, "BEFORE")) {
        if (!same("receive", raw(243, here, net.MAX_FRAME, 0), NOT_OWNER)) return 1;
        if (!same("send", raw(244, here, 60, 0), NOT_OWNER)) return 1;
        const st = net.status() catch return 2;
        io.writeFmt("OWNER {d}\r\n", .{st.owner});
        return 0;
    }

    if (std.mem.eql(u8, mode, "COUNT")) {
        const st = net.status() catch return 2;
        io.writeFmt("RECEIVED {d} DROPPED {d} SENT {d} END\r\n", .{ st.received, st.dropped, st.sent });
        return 0;
    }

    const st = net.claim() catch |err| {
        io.writeFmt("CLAIM: {s}\r\n", .{@errorName(err)});
        return 1;
    };
    io.writeFmt("CLAIMED {x}\r\n", .{&st.mac});
    tdos.service.reportReady();

    // Each of these leaves the claim to the end of the program.
    if (std.mem.eql(u8, mode, "EXIT")) return 0;
    if (std.mem.eql(u8, mode, "FAULT")) @as(*volatile u8, @ptrFromInt(8)).* = 1;
    if (std.mem.eql(u8, mode, "HANG")) while (true) {
        _ = net.receive(&frame, 50) catch return 3;
    };
    if (std.mem.eql(u8, mode, "SPIN")) while (true) std.atomic.spinLoopHint();

    if (std.mem.eql(u8, mode, "ARGS")) {
        frame[12..14].* = .{ 0x08, 0x00 };
        const end: usize = 0xE000_0000; // no program memory: beyond TPAMB
        var ok = same("short buffer", raw(243, here, net.MAX_FRAME - 1, 0), BAD);
        ok = same("short frame", raw(244, here, 13, 0), BAD) and ok;
        ok = same("long frame", raw(244, here, net.MAX_FRAME + 1, 0), BAD) and ok;
        ok = same("huge frame", raw(244, here, 0xFFFF_FFFF, 0), BAD) and ok;
        ok = same("null", raw(244, 0, 60, 0), BAD) and ok;
        ok = same("outside", raw(244, end, 60, 0), BAD) and ok;
        frame[12..14].* = .{ 0x88, 0xB5 };
        ok = same("link frame", raw(244, here, 60, 0), BAD) and ok;
        for ([_]usize{ 242, 243, 244 }) |f| {
            const got: i32 = @truncate(@as(isize, @bitCast(sys.ecall(f, end, 0, 0))));
            ok = same("block outside", got, BAD) and ok;
        }
        var bad: net.Status = .{ .op = 3 };
        const got: i32 = @truncate(@as(isize, @bitCast(sys.ecall(242, @intFromPtr(&bad), 0, 0))));
        ok = same("operation", got, BAD) and ok;
        // Nothing comes: a wait takes its time, and no longer.
        while (net.receive(&frame, 0) catch null) |_| {}
        const before = (net.status() catch return 4).ms;
        _ = raw(243, here, net.MAX_FRAME, 0xFFFF_FFFF);
        const took = (net.status() catch return 4).ms -% before;
        if (took > 1100) return 5;
        net.release();
        ok = same("released", raw(243, here, net.MAX_FRAME, 0), NOT_OWNER) and ok;
        io.writeLine(if (ok) "ARGS OK" else "ARGS BAD");
    }
    return 0;
}
