//! Console I/O and formatting helpers for user-mode TurboDOS programs.

const std = @import("std");
const sys = @import("sys.zig");

pub fn writeByte(ch: u8) void {
    sys.cWrite(ch);
}

pub fn writeStr(s: []const u8) void {
    sys.writeStr(s);
}

pub fn writeLine(s: []const u8) void {
    writeStr(s);
    writeStr("\r\n");
}

pub fn writeFmt(comptime fmt: []const u8, args: anytype) void {
    outFmt(false, fmt, args);
}

pub fn outByte(to_list: bool, ch: u8) void {
    if (to_list) {
        _ = sys.cListWrite(ch);
    } else {
        sys.cWrite(ch);
    }
}

pub fn outStr(to_list: bool, s: []const u8) void {
    if (to_list) {
        for (s) |ch| {
            _ = sys.cListWrite(ch);
        }
    } else {
        sys.writeStr(s);
    }
}

pub fn outLine(to_list: bool, s: []const u8) void {
    outStr(to_list, s);
    outStr(to_list, "\r\n");
}

pub fn outFmt(to_list: bool, comptime fmt: []const u8, args: anytype) void {
    var out: Out = .{ .to_list = to_list };
    out.writer.print(fmt, args) catch unreachable;
}

/// Writes text of any length, as it comes.
const Out = struct {
    to_list: bool,
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Out = @alignCast(@fieldParentPtr("writer", w));
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |text| {
            outStr(self.to_list, text);
            n += text.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| outStr(self.to_list, last);
        return n + splat * last.len;
    }
};

/// Extracts a trimmed line from a `C-10` (`cReadStr`) buffer, returning `null` if blank.
pub fn parseReadStrBuf(buf: *const [130]u8) ?[]const u8 {
    const n: usize = @min(@as(usize, buf[1]), 127);
    const trimmed = std.mem.trim(u8, buf[2 .. 2 + n], " \t\r\n");
    if (trimmed.len == 0) return null;
    return trimmed;
}

/// Reads an arbitrary interactive prompt line via `C-10` (`cReadStr`).
pub fn readPromptLine(prompt_str: []const u8, buf: *[130]u8) ?[]const u8 {
    buf.* = @splat(0);
    buf[0] = 127;
    writeStr(prompt_str);
    _ = sys.cReadStr(buf);
    return parseReadStrBuf(buf);
}

pub fn askYesNo(comptime fmt: []const u8, args: anytype) bool {
    writeFmt(fmt, args);
    return promptYesNo("");
}

pub fn promptYesNo(prompt: []const u8) bool {
    writeStr(prompt);
    while (true) {
        const ch: u8 = @truncate(sys.ecall(6, 0xFD, 0, 0));
        switch (ch) {
            'Y', 'y' => {
                writeStr("Y\r\n");
                return true;
            },
            'N', 'n' => {
                writeStr("N\r\n");
                return false;
            },
            0x03 => {
                writeStr("^C\r\n");
                sys.exit();
            },
            '\r', '\n' => {},
            else => writeByte(0x07),
        }
    }
}
