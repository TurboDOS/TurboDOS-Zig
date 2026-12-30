const std = @import("std");
const sys = @import("sys");

fn expectRefused(label: []const u8, rc: usize) bool {
    if (rc == 0xFFFF or rc == 0xFF) return true;
    sys.writeStr("BADPTR_FAIL ");
    sys.writeStr(label);
    sys.writeStr(" rc=");
    sys.writeHex(rc);
    sys.writeStr("\r\n");
    return false;
}

export fn main() callconv(.c) usize {
    const bad_ptrs = [_]usize{
        0x0,
        0x8020_0000,
        0x8040_0000,
        std.math.maxInt(usize) - 4,
    };

    var ok = true;
    for (bad_ptrs) |ptr| {
        if (!expectRefused("C-9", sys.cWriteStrAddr(ptr))) ok = false;
        if (!expectRefused("C-15", sys.fOpenAddr(ptr))) ok = false;
        if (!expectRefused("C-26", sys.fDmaOffAddr(ptr))) ok = false;
    }

    // Verify a valid C-26 and valid C-9 still succeed afterwards.
    if (sys.fDmaOffAddr(0x1080) != 0) {
        sys.writeStr("BADPTR_FAIL valid C-26\r\n");
        ok = false;
    }

    const valid_msg = "BADPTR_VALID_C9\r\n$";
    if (sys.cWriteStrAddr(@intFromPtr(valid_msg.ptr)) != 0) {
        sys.writeStr("BADPTR_FAIL valid C-9\r\n");
        ok = false;
    }

    if (ok) {
        sys.writeStr("BADPTR_PASS\r\n");
        return 0;
    }
    return 1;
}
