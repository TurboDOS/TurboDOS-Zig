const std = @import("std");
const tdos = @import("libtdos");

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed_args = tdos.prompt.parseArgs(tail, 1, .{ .l = true }) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.screenLine("Usage: TYPE [d:][path/]filename {;L}"),
            error.InvalidOption, error.ConflictingOptions => tdos.io.screenLine("Invalid option"),
        }
        return 1;
    };
    if (parsed_args.count != 1) {
        tdos.io.screenLine("Usage: TYPE [d:][path/]filename {;L}");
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
    // One sector, so that all of the text before a bad one is shown.
    var buf: [512]u8 = undefined;
    var last: u8 = '\n';
    while (true) {
        const got = file.read(&buf) catch {
            tdos.io.screenLine("Unable to read file");
            return 1;
        };
        // Where only the number of records is known, ^Z is the end of the text.
        const text = if (file.isRecords()) std.mem.sliceTo(buf[0..got], 0x1A) else buf[0..got];
        tdos.io.outStr(to_list, text);
        if (text.len != 0) last = text[text.len - 1];
        if (text.len < buf.len) break;
    }
    if (last != '\n') tdos.io.outStr(to_list, "\r\n");
    return 0;
}
