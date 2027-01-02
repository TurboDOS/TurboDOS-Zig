const std = @import("std");
const tdos = @import("libtdos");

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    var name_buf: tdos.args.TailBuffer = undefined;

    const arg = tdos.args.nextToken(&rest) orelse {
        tdos.io.screenLine("Usage: MKDIR [d:]path");
        return 1;
    };
    if (tdos.args.nextToken(&rest) != null) {
        tdos.io.screenLine("Usage: MKDIR [d:]path");
        return 1;
    }

    const spec = tdos.args.unquote(arg, &name_buf) catch arg;
    const split = tdos.path.splitUser(spec) catch {
        tdos.io.screenLine("Invalid user number.");
        return 1;
    };
    const sp = tdos.path.splitDrive(split.path) catch {
        tdos.io.screenLine("Invalid drive.");
        return 1;
    };
    if (sp.rest.len == 0 or std.mem.indexOfScalar(u8, sp.rest, '\\') != null) {
        tdos.io.screenLine("Path not found.");
        return 1;
    }

    const drv = sp.drive orelse tdos.sys.drvGet();
    if (tdos.fs_cap.hasLongNames(drv)) {
        tdos.files.makeDirectory(split.path, split.user) catch |err| {
            tdos.io.screenLine(switch (err) {
                error.NotFound, error.NotDirectory => "Path not found.",
                error.NoDrive => "Invalid drive.",
                error.Invalid => "Invalid directory name.",
                error.NameTooLong => "The name is too long.",
                error.DiskFull => "The disk is full.",
                error.ReadOnlyDisk => "The disk is read-only.",
                else => "Unable to create directory (exists or access denied).",
            });
            return 1;
        };
        return 0;
    }
    if (split.user != null) {
        tdos.io.screenLine("Invalid drive.");
        return 1;
    }
    const al = tdos.tdos.fatdirMkdir(drv, sp.rest);
    switch (al) {
        0 => return 0,
        3 => tdos.io.screenLine("Path not found."),
        5 => tdos.io.screenLine("Unable to create directory (exists or access denied)."),
        else => tdos.io.screenLine("Directory operations not supported on this drive."),
    }
    return 1;
}
