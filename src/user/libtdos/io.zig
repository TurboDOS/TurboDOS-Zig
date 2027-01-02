//! Console I/O and formatting helpers for user-mode TurboDOS programs.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const tdos = @import("tdos.zig");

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

var redirected: ?bool = null;

/// Whether `writeStr` goes to a file or a pipe (`>` or `|` in the command line) and not to the screen.
pub fn isRedirected() bool {
    if (redirected) |known| return known;
    const is = consoleStatus().redirected & tdos.REDIRECTED_OUTPUT != 0;
    if (!builtin.is_test) redirected = is;
    return is;
}

/// Whether the input comes from a file or a pipe and not from the keyboard.
pub fn isInputRedirected() bool {
    return consoleStatus().redirected & tdos.REDIRECTED_INPUT != 0;
}

pub fn consoleStatus() tdos.ConCtlStatus {
    var status: tdos.ConCtlStatus = .{};
    if (tdos.conctlGetStatus(&status) != 0) status = .{};
    return status;
}

/// Waits for the next character of the input. Ctrl-Z is the end of a file or a pipe.
pub fn readInput() u8 {
    return @truncate(sys.ecall(6, 0xFD, 0, 0));
}

/// Waits for a key, also when the input comes from a file. Null: the kernel can't.
pub fn readKey() ?u8 {
    return tdos.conctlReadKey();
}

/// For errors and questions: always to the screen.
pub fn writeScreen(s: []const u8) void {
    if (!isRedirected() or !tdos.conctlWriteScreen(s)) writeStr(s);
}

pub fn screenLine(s: []const u8) void {
    writeScreen(s);
    writeScreen("\r\n");
}

pub fn screenFmt(comptime fmt: []const u8, args: anytype) void {
    var out: Out = .{ .to = .screen };
    out.writer.print(fmt, args) catch unreachable;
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
    var out: Out = .{ .to = if (to_list) .list else .out };
    out.writer.print(fmt, args) catch unreachable;
}

/// Writes text of any length, as it comes.
const Out = struct {
    to: enum { out, list, screen },
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Out = @alignCast(@fieldParentPtr("writer", w));
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |text| {
            self.put(text);
            n += text.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| self.put(last);
        return n + splat * last.len;
    }

    fn put(self: *const Out, text: []const u8) void {
        if (self.to == .screen) writeScreen(text) else outStr(self.to == .list, text);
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
    writeScreen(prompt_str);
    _ = sys.cReadStr(buf);
    return parseReadStrBuf(buf);
}

pub fn askYesNo(comptime fmt: []const u8, args: anytype) bool {
    screenFmt(fmt, args);
    return promptYesNo("");
}

pub fn promptYesNo(prompt: []const u8) bool {
    writeScreen(prompt);
    while (true) {
        const ch: u8 = @truncate(sys.ecall(6, 0xFD, 0, 0));
        switch (ch) {
            'Y', 'y' => {
                writeScreen("Y\r\n");
                return true;
            },
            'N', 'n' => {
                writeScreen("N\r\n");
                return false;
            },
            0x03, 0x1A => { // Ctrl-Z: the end of a file with the answers
                writeScreen("^C\r\n");
                sys.exit();
            },
            '\r', '\n' => {},
            else => writeScreen("\x07"),
        }
    }
}
