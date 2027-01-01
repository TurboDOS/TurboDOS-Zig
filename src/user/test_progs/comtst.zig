//! Test program for comm channels: `COMTST mode channel {value}`. LOOP needs an
//! adapter that sends back what it gets.

const std = @import("std");
const tdos = @import("libtdos");
const comm = tdos.comm;
const io = tdos.io;

fn show(ch: u8) void {
    if (comm.rate(ch)) |code| {
        io.writeFmt("RATE {d} OPTIONS {X:0>2} SIGNALS {X:0>2}\r\n", .{ code & 15, code & 0xF0, comm.signals(ch) });
    } else io.writeLine("NO CHANNEL");
}

/// Throws away what has come, sends `count` characters, and compares what comes back.
fn loop(ch: u8, count: usize) void {
    var sent: usize = 0;
    var got: usize = 0;
    var quiet: usize = 0;
    if (comm.rate(ch) == null) return;
    // What came before, such as zeros from a line that was open.
    var old: usize = 0;
    while (quiet < 5 and old < 10000) : (quiet += 1) {
        while (old < 10000 and comm.hasInput(ch)) : (old += 1) {
            _ = comm.read(ch);
            quiet = 0;
        }
        _ = tdos.sys.pDelay(1);
    }
    quiet = 0;
    if (old > 0) io.writeFmt("{d} OLD CHARACTERS\r\n", .{old});
    while (got < count) {
        const before = sent + got;
        if (sent < count and comm.signals(ch) & comm.ROOM != 0) {
            comm.write(ch, pattern(sent));
            sent += 1;
        }
        while (comm.hasInput(ch)) {
            const b = comm.read(ch);
            if (b != pattern(got)) return io.writeFmt("CHARACTER {d} IS {X:0>2}\r\n", .{ got, b });
            got += 1;
        }
        if (sent + got != before) {
            quiet = 0;
            continue;
        }
        quiet += 1;
        if (quiet > 500) return io.writeFmt("ONLY {d} OF {d}\r\n", .{ got, sent });
        _ = tdos.sys.pDelay(1);
    }
    io.writeFmt("ALL {d} CAME BACK\r\n", .{count});
}

fn pattern(i: usize) u8 {
    return @truncate(i *% 7 +% i / 256);
}

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    const mode = tdos.args.nextToken(&rest) orelse return 99;
    const ch = std.fmt.parseInt(u8, tdos.args.nextToken(&rest) orelse "0", 16) catch return 99;
    const value = std.fmt.parseInt(u16, tdos.args.nextToken(&rest) orelse "0", 16) catch return 99;
    if (std.mem.eql(u8, mode, "RATE")) comm.setRate(ch, @truncate(value));
    if (std.mem.eql(u8, mode, "SET")) comm.setControls(ch, @truncate(value));
    if (std.mem.eql(u8, mode, "SEND")) comm.write(ch, @truncate(value));
    if (std.mem.eql(u8, mode, "READ")) io.writeFmt("READ {X:0>2}\r\n", .{comm.read(ch)});
    if (std.mem.eql(u8, mode, "LOOP")) loop(ch, value);
    show(ch);
    return 0;
}
