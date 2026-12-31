//! For `tests/run_random.py`: random numbers (function 267).

const tdos = @import("libtdos");

export fn main() callconv(.c) usize {
    run() catch |err| tdos.io.writeFmt("NONE: {s}\r\n", .{@errorName(err)});
    return 0;
}

fn run() !void {
    if (tdos.sys.ecall(267, 0x10, 32, 0) == 0) tdos.io.writeFmt("BAD ADDRESS TAKEN\r\n", .{});
    var buf: [1000]u8 = @splat(0);
    if (tdos.sys.ecall(267, @intFromPtr(&buf), 257, 0) != 0xFFFF) tdos.io.writeFmt("BAD LENGTH TAKEN\r\n", .{});
    if (tdos.sys.ecall(267, @intFromPtr(&buf), 0, 0) != 0xFFFF) tdos.io.writeFmt("NO LENGTH TAKEN\r\n", .{});
    for (0..2) |_| {
        try tdos.random.fill(buf[0..32]);
        tdos.io.writeFmt("RANDOM {x}\r\n", .{buf[0..32]});
    }
    // Many, so that the device is asked again and again.
    var ones: usize = 0;
    for (0..1000) |_| {
        try tdos.random.fill(&buf);
        for (buf) |b| ones += @popCount(b);
    }
    tdos.io.writeFmt("ONES {d}\r\n", .{ones});
}
