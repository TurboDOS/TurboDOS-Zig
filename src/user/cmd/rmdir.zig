const std = @import("std");
const tdos = @import("libtdos");

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    var name_buf: tdos.args.TailBuffer = undefined;

    const arg = tdos.args.nextToken(&rest) orelse {
        tdos.io.writeLine("Usage: RMDIR [d:]path");
        return 1;
    };
    if (tdos.args.nextToken(&rest) != null) {
        tdos.io.writeLine("Usage: RMDIR [d:]path");
        return 1;
    }

    const sp = tdos.path.splitDrive(tdos.args.unquote(arg, &name_buf) catch arg) catch {
        tdos.io.writeLine("Invalid drive.");
        return 1;
    };
    if (sp.rest.len == 0 or std.mem.indexOfScalar(u8, sp.rest, '\\') != null) {
        tdos.io.writeLine("Directory not found.");
        return 1;
    }

    const drv = sp.drive orelse tdos.sys.drvGet();
    const al = tdos.tdos.fatdirRmdir(drv, sp.rest);
    switch (al) {
        0 => return 0,
        3 => tdos.io.writeLine("Directory not found."),
        5 => tdos.io.writeLine("Unable to remove directory (not empty, in use, or access denied)."),
        else => tdos.io.writeLine("Directory operations not supported on this drive."),
    }
    return 1;
}
