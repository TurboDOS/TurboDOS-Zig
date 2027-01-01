//! Test program for services (`tests/run_services.py`): `SVCTST mode {arg}`.

const std = @import("std");
const tdos = @import("libtdos");
const sys = tdos.sys;
const io = tdos.io;
const service = tdos.service;

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    const mode = tdos.args.nextToken(&rest) orelse return 99;
    const arg: usize = if (tdos.args.nextToken(&rest)) |t| std.fmt.parseInt(usize, t, 10) catch 98 else 0;
    io.writeFmt("SVCTST {s} {d}\r\n", .{ mode, arg });

    if (std.mem.eql(u8, mode, "EXIT")) return arg;
    if (std.mem.eql(u8, mode, "FAULT")) {
        const bad: *volatile u32 = @ptrFromInt(0x7000_0000);
        bad.* = 1;
    }
    if (std.mem.eql(u8, mode, "AUTO")) sys.tdosAutoload(arg != 0);
    if (std.mem.eql(u8, mode, "KEY")) io.writeFmt("GOT {d}\r\n", .{sys.cRead()});
    if (std.mem.eql(u8, mode, "RAWKEY")) io.writeFmt("GOT {d}\r\n", .{sys.cRawIo(0xFD)});
    // Runs until it is stopped, without ever asking if it should.
    if (std.mem.eql(u8, mode, "SPIN")) while (true) asm volatile ("" ::: .{ .memory = true });
    if (std.mem.eql(u8, mode, "SLEEP")) while (true) {
        _ = sys.pDelay(60000);
    };
    // `arg` ticks until it is ready, then runs until it is asked to stop.
    if (std.mem.eql(u8, mode, "READY")) {
        _ = sys.pDelay(@intCast(arg));
        service.reportReady();
        while (!service.shouldStop()) _ = sys.pDelay(5);
        io.writeLine("ASKED TO STOP");
        return 0;
    }
    // Asks, but does not end.
    if (std.mem.eql(u8, mode, "STUBBORN")) while (true) {
        _ = service.shouldStop();
        _ = sys.pDelay(5);
    };
    // Writes `arg` numbered lines.
    if (std.mem.eql(u8, mode, "LINES")) for (0..arg) |i| io.writeFmt("LINE {d}\r\n", .{i});
    // Uses `arg` MB of memory above the program.
    if (std.mem.eql(u8, mode, "MEM")) {
        const base: usize = 0x0050_0000;
        for (0..arg * 256) |page| @as(*volatile u8, @ptrFromInt(base + page * 4096)).* = 1;
        io.writeFmt("USED {d} MB\r\n", .{arg});
    }
    return 0;
}
