const std = @import("std");
const tdos = @import("libtdos");

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    var name_buf: tdos.args.TailBuffer = undefined;

    const arg = tdos.args.nextToken(&rest);
    if (arg != null and tdos.args.nextToken(&rest) != null) {
        tdos.io.writeLine("Invalid directory.");
        return 1;
    }

    var drv = tdos.sys.drvGet();
    var rel: []const u8 = "";
    if (arg) |a| {
        const sp = tdos.path.splitDrive(tdos.args.unquote(a, &name_buf) catch a) catch {
            tdos.io.writeLine("Invalid drive.");
            return 1;
        };
        if (sp.drive) |d| drv = d;
        rel = sp.rest;
    }

    const caps = tdos.fs_cap.probeDrive(drv);
    if (!caps.has_fatdir) {
        tdos.io.writeLine("Not a FAT drive.");
        return 1;
    }

    const user = tdos.sys.fUserNum(0xFF);
    if (user != 0 and caps.kind != .fat) {
        tdos.io.writeLine("Directories belong to user 0.");
        return 1;
    }

    if (rel.len == 0) {
        var path_buf: [124]u8 = @splat(0);
        const cwd = tdos.tdos.fatdirGetcwd(drv, &path_buf);
        if (cwd.al != 0) {
            tdos.io.writeLine("Unable to get current directory.");
            return 1;
        }
        const raw = tdos.path.trimNul(&path_buf);
        var disp: [124]u8 = undefined;
        const shown = tdos.path.translateSlashes(raw, &disp);
        const drv_ch: u8 = 'A' + @as(u8, @intCast(drv & 0x0F));
        tdos.io.writeFmt("{c}:{s}\r\n", .{ drv_ch, shown });
        return 0;
    }

    if (std.mem.indexOfScalar(u8, rel, '\\') != null) {
        tdos.io.writeLine("Invalid directory.");
        return 1;
    }

    const al = tdos.tdos.fatdirChdir(drv, rel);
    if (al != 0) {
        tdos.io.writeLine("Invalid directory.");
        return 1;
    }
    return 0;
}
