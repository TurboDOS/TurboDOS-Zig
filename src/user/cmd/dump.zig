const std = @import("std");
const tdos = @import("libtdos");

fn dumpRow(to_list: bool, addr: u64, bytes: []const u8) void {
    tdos.io.outFmt(to_list, "{X:0>4}: ", .{addr});
    for (0..16) |i| {
        if (i == 8) tdos.io.outByte(to_list, ' ');
        if (i < bytes.len) {
            tdos.io.outFmt(to_list, "{X:0>2} ", .{bytes[i]});
        } else {
            tdos.io.outStr(to_list, "   ");
        }
    }
    tdos.io.outStr(to_list, " |");
    for (bytes) |b| {
        tdos.io.outByte(to_list, if (b >= 0x20 and b < 0x7F) b else '.');
    }
    tdos.io.outLine(to_list, "|");
}

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed_args = tdos.prompt.parseArgs(tail, 1, .{ .l = true }) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.screenLine("Usage: DUMP [d:][path/]filename {;L}"),
            error.InvalidOption, error.ConflictingOptions => tdos.io.screenLine("Invalid option"),
        }
        return 1;
    };
    if (parsed_args.count != 1) {
        tdos.io.screenLine("Usage: DUMP [d:][path/]filename {;L}");
        return 1;
    }

    var folder: tdos.Folder = undefined;
    defer tdos.Folder.goHome();
    folder.open(parsed_args.positional[0], .files) catch |err| {
        tdos.io.screenLine(tdos.Folder.message(err));
        return 1;
    };
    if (folder.isPattern()) {
        tdos.io.screenLine("Invalid filename");
        return 1;
    }
    var file = folder.openFile(folder.leaf) catch |err| {
        tdos.io.screenLine(if (err == error.NotUnique) tdos.Folder.message(error.NotUnique) else "File not found");
        return 1;
    };
    defer file.close() catch {};

    const to_list = parsed_args.flags.opt_l;
    // One sector, so that all before a bad one is shown.
    var buf: [512]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const got = file.read(&buf) catch {
            tdos.io.screenLine("Unable to read file");
            return 1;
        };
        var rows = std.mem.window(u8, buf[0..got], 16, 16);
        while (rows.next()) |row| {
            if (row.len != 0) dumpRow(to_list, offset, row);
            offset += row.len;
        }
        if (got < buf.len) return 0;
    }
}
