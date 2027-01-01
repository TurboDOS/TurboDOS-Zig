//! Writes `STICK.LST`, the list of the files that `UPDATE` puts on a stick
//! (`src/user/cmd/update.zig`): a first line, and for each file its size, its SHA-256 and
//! its path there.
//!
//! Usage: mkupdate <out.lst> {<path on the stick> <file>} ...

const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 4 or args.len % 2 != 0) return error.Usage;
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(gpa, "TurboDOS-Zig stick 1\r\n");
    var i: usize = 2;
    while (i < args.len) : (i += 2) {
        const data = try Io.Dir.cwd().readFileAlloc(init.io, args[i + 1], gpa, .limited(16 << 20));
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &sum, .{});
        try text.print(gpa, "{d} {x} {s}\r\n", .{ data.len, &sum, args[i] });
    }
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = text.items });
}
