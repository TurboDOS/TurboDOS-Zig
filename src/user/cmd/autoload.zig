//! `AUTOLOAD command {|command}...`: writes the commands to `AUTOLOAD.AUT`, as in the
//! User's Guide. Renamed to `COLDSTRT.AUT` or `WARMSTRT.AUT`, the kernel runs them
//! (`src/kernel/autlod.zig`). The file is a text, not a program as in the original.

const std = @import("std");
const tdos = @import("libtdos");
const sys = tdos.sys;

fn newFcb() [36]u8 {
    var fcb: [36]u8 = @splat(0);
    fcb[1..12].* = "AUTOLOADAUT".*;
    return fcb;
}

fn write(text: []const u8) bool {
    var fcb = newFcb();
    _ = sys.fDelete(&fcb);
    fcb = newFcb();
    if (sys.fMake(&fcb) > 3) return false;
    var good = true;
    var rest = text;
    while (good and rest.len > 0) {
        var record: [128]u8 = @splat(0x1A);
        const n = @min(record.len, rest.len);
        @memcpy(record[0..n], rest[0..n]);
        rest = rest[n..];
        _ = sys.fDmaOff(&record);
        good = sys.fWriteSeq(&fcb) == 0;
    }
    return sys.fClose(&fcb) <= 3 and good;
}

export fn main() callconv(.c) usize {
    var buf: [130]u8 = undefined;
    const tail = std.mem.trim(u8, tdos.args.readTail(buf[0..127]), " \t");
    if (tail.len == 0) {
        tdos.io.writeLine("Usage: AUTOLOAD command {|command}...");
        return 1;
    }
    // The command interpreter cuts off what is longer.
    if (tail.len >= 125) {
        tdos.io.writeLine("Command line too long");
        return 1;
    }
    var text: [130]u8 = undefined;
    for (text[0..tail.len], tail) |*to, ch| to.* = if (ch == '|') '\\' else ch;
    text[tail.len..][0..2].* = "\r\n".*;
    if (!write(text[0 .. tail.len + 2])) {
        tdos.io.writeLine("Error creating auto load file");
        return 1;
    }
    tdos.io.writeLine("Auto load file created");
    return 0;
}
