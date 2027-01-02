const std = @import("std");
const tdos = @import("libtdos");

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);

    const tok = tdos.args.nextToken(&rest) orelse {
        const cur = tdos.sys.fUserNum(0xFF);
        tdos.io.writeFmt("Current user: {d}\r\n", .{cur});
        return 0;
    };

    if (tdos.args.nextToken(&rest) != null) {
        tdos.io.screenLine("Invalid user number (0..31)");
        return 1;
    }

    const n = std.fmt.parseInt(u8, tok, 10) catch {
        tdos.io.screenLine("Invalid user number (0..31)");
        return 1;
    };
    if (n > 31) {
        tdos.io.screenLine("Invalid user number (0..31)");
        return 1;
    }

    const drv = tdos.sys.drvGet();
    const caps = tdos.fs_cap.probeDrive(drv);
    if (caps.kind == .fat and n != 0) {
        tdos.io.screenLine("Warning: FAT drive uses user 0 only");
    }

    var cmd_buf: [8]u8 = @splat(0);
    const cmd = std.fmt.bufPrint(&cmd_buf, "{d}:", .{n}) catch return 1;
    cmd_buf[cmd.len] = 0;
    _ = tdos.tdos.pCli(@ptrCast(cmd_buf[0..cmd.len :0].ptr));
    return 0;
}
