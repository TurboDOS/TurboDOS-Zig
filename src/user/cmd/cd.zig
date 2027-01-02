const std = @import("std");
const tdos = @import("libtdos");

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    var name_buf: tdos.args.TailBuffer = undefined;

    const arg = tdos.args.nextToken(&rest);
    if (arg != null and tdos.args.nextToken(&rest) != null) {
        tdos.io.screenLine("Invalid directory.");
        return 1;
    }

    var drv = tdos.sys.drvGet();
    var user: ?u8 = null;
    var rel: []const u8 = "";
    if (arg) |a| {
        const split = tdos.path.splitUser(tdos.args.unquote(a, &name_buf) catch a) catch {
            tdos.io.screenLine("Invalid user number.");
            return 1;
        };
        user = split.user;
        const sp = tdos.path.splitDrive(split.path) catch {
            tdos.io.screenLine("Invalid drive.");
            return 1;
        };
        if (sp.drive) |d| drv = d;
        rel = sp.rest;
    }

    const caps = tdos.fs_cap.probeDrive(drv);
    if (!caps.has_fatdir) {
        tdos.io.screenLine("Not a FAT drive.");
        return 1;
    }

    // A FAT drive has no user areas: `0B:` is allowed there, as in the other commands.
    if (user orelse 0 != 0 or caps.kind != .fat and (user != null or tdos.sys.fUserNum(0xFF) != 0)) {
        tdos.io.screenLine("Directories belong to user 0.");
        return 1;
    }

    if (caps.has_lfn) return longNames(drv, rel);

    if (rel.len == 0) {
        var path_buf: [124]u8 = @splat(0);
        const cwd = tdos.tdos.fatdirGetcwd(drv, &path_buf);
        if (cwd.al != 0) {
            tdos.io.screenLine("Unable to get current directory.");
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
        tdos.io.screenLine("Invalid directory.");
        return 1;
    }

    const al = tdos.tdos.fatdirChdir(drv, rel);
    if (al != 0) {
        tdos.io.screenLine("Invalid directory.");
        return 1;
    }
    return 0;
}

fn longNames(drv: u8, rel: []const u8) usize {
    var buf: [1026]u8 = undefined;
    if (rel.len == 0) {
        const now = tdos.files.currentDirectory(drv, &buf) catch {
            tdos.io.screenLine("Unable to get current directory.");
            return 1;
        };
        tdos.io.writeFmt("{c}:{s}\r\n", .{ 'A' + drv, now });
        return 0;
    }
    const path = std.fmt.bufPrint(&buf, "{c}:{s}", .{ 'A' + drv, rel }) catch rel;
    tdos.files.changeDirectory(path) catch |err| {
        tdos.io.screenLine(if (err == error.NameTooLong) "The path is too long." else "Invalid directory.");
        return 1;
    };
    return 0;
}
