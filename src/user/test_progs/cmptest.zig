//! CMPTEST: the same calls, in the same order, as tests/compare86/cmptest.asm.
//! compare86.py runs both and compares what tdfsd receives.

const sys = @import("sys");

var fcb: [36]u8 = undefined;
var fcb2: [36]u8 = undefined;
var buf: [128]u8 = undefined;

fn set(f: *[36]u8, name: *const [11]u8) void {
    f.* = @splat(0);
    f[1..12].* = name.*;
}

fn call(func: usize, f: *[36]u8) usize {
    return sys.ecall(func, @intFromPtr(f), 0, 0);
}

fn mark(f: *[36]u8, digit: u8) void {
    var name = "MARK  ? $$$".*;
    name[6] = digit;
    set(f, &name);
    _ = call(15, f);
}

export fn main() callconv(.c) usize {
    _ = sys.fDmaOffAddr(@intFromPtr(&buf));

    // Part 1: one of each file function.
    mark(&fcb, '1');
    set(&fcb, "???????????");
    var rc = call(17, &fcb);
    while (rc != 0xFF) rc = call(18, &fcb);
    set(&fcb, "CMPDAT  TMP");
    _ = call(22, &fcb);
    var i: u8 = 3;
    while (i > 0) : (i -= 1) {
        buf = @splat(i);
        _ = call(21, &fcb);
    }
    _ = call(16, &fcb);
    set(&fcb, "CMPDAT  TMP");
    _ = call(15, &fcb);
    while (call(20, &fcb) == 0) {}
    fcb[33..36].* = .{ 1, 0, 0 };
    _ = call(33, &fcb);
    buf[0] = 0x55;
    _ = call(34, &fcb);
    _ = call(36, &fcb);
    _ = call(42, &fcb);
    _ = call(43, &fcb);
    _ = call(16, &fcb);
    set(&fcb, "CMPDAT  TMP");
    _ = call(35, &fcb);
    set(&fcb, "CMPDAT  TMP");
    fcb[17..28].* = "CMPDAT2 TMP".*;
    _ = call(23, &fcb);
    set(&fcb, "CMPDAT2 TMP");
    _ = call(30, &fcb);
    set(&fcb, "CMPDAT2 TMP");
    _ = call(19, &fcb);

    // Part 2: read 4096 records.
    set(&fcb, "BIG     DAT");
    _ = call(15, &fcb);
    mark(&fcb2, '2');
    var n: usize = 4096;
    while (n > 0 and call(20, &fcb) == 0) n -= 1;
    mark(&fcb2, '3');

    // Part 3: 200000 calls that send nothing.
    for (0..200_000) |_| _ = sys.ecall(25, 0, 0, 0);
    mark(&fcb, '4');

    sys.writeStr("CMPTEST done\r\n");
    return 0;
}
