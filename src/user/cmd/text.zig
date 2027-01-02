//! The text that `MORE`, `CAT`, `GREP` and `SORT` read: the files in the command line, or else the input.

const std = @import("std");
const tdos = @import("libtdos");
const unix = @import("unix.zig");
const Folder = tdos.Folder;
const io = tdos.io;

const CTRL_D = 0x04;
const CTRL_Z = 0x1A;

/// Every line ends with `\n`, also the last one, whatever it has in the file.
pub const Text = struct {
    from: union(enum) { input, keyboard, file: *Folder.File },
    buf: [512]u8 = undefined,
    have: []const u8 = "",
    /// Nothing comes behind what is in `have`.
    ended: bool = false,
    last: u8 = '\n',

    pub fn next(self: *Text) error{Unreadable}!?u8 {
        var ch = try self.take() orelse {
            if (self.last == '\n') return null;
            self.last = '\n';
            return '\n';
        };
        // CR LF, or LF alone. A CR in the line stays one.
        if (ch == '\r') {
            if (self.have.len == 0) try self.fill();
            if (self.have.len != 0 and self.have[0] == '\n') {
                self.have = self.have[1..];
                ch = '\n';
            }
        }
        self.last = ch;
        return ch;
    }

    fn take(self: *Text) error{Unreadable}!?u8 {
        if (self.have.len == 0) try self.fill();
        if (self.have.len == 0) return null;
        defer self.have = self.have[1..];
        return self.have[0];
    }

    fn fill(self: *Text) error{Unreadable}!void {
        if (self.ended) return;
        switch (self.from) {
            // Its lines end with CR.
            .input => switch (io.readInput()) {
                CTRL_Z => self.ended = true,
                '\r' => self.have = "\r\n",
                else => |ch| {
                    self.buf[0] = ch;
                    self.have = self.buf[0..1];
                },
            },
            .keyboard => {
                self.buf[0] = 125;
                self.buf[1] = 0;
                _ = tdos.sys.cReadStr(&self.buf);
                const line = self.buf[2..][0..self.buf[1]];
                if (std.mem.indexOfAny(u8, line, &.{ CTRL_D, CTRL_Z })) |end| {
                    self.ended = true;
                    self.have = line[0..end];
                } else {
                    self.buf[2 + line.len ..][0..2].* = "\r\n".*;
                    self.have = self.buf[2..][0 .. line.len + 2];
                }
            },
            .file => |file| {
                const got = file.read(&self.buf) catch return error.Unreadable;
                self.have = if (file.isRecords()) std.mem.sliceTo(self.buf[0..got], CTRL_Z) else self.buf[0..got];
                self.ended = self.have.len < self.buf.len;
            },
        }
    }
};

/// Calls `to.text(&text, place, name, several)` for each file, or once for the input if there are no names.
/// `place` is the drive and the directory as they were typed. False: the user has been told of an error.
pub fn each(memory: *unix.Memory, command: []const u8, names: []const []const u8, to: anytype) !bool {
    if (names.len == 0) {
        var text: Text = .{ .from = if (io.isInputRedirected()) .input else .keyboard };
        if (text.from == .keyboard) io.screenLine("Ctrl-Z and RETURN end the text");
        to.text(&text, "", "", false) catch |err| switch (err) {
            error.Unreadable => unreachable,
            else => |e| return e,
        };
        return true;
    }
    var right = true;
    for (names) |typed| right = try named(memory, command, typed, names.len > 1, to) and right;
    return right;
}

fn named(memory: *unix.Memory, command: []const u8, typed: []const u8, many: bool, to: anytype) !bool {
    const start = memory.end_index;
    defer memory.end_index = start;
    defer Folder.goHome();
    var folder: Folder = undefined;
    unix.open(&folder, typed, .target) catch |err| return unix.complainOf(command, typed, Folder.message(err));
    if (folder.leaf.len == 0) return unix.complainOf(command, typed, "is a directory");
    const items = unix.list(memory.allocator(), &folder, false) catch |err| return unix.complainOf(command, typed, Folder.message(err));
    if (items.len == 0) return unix.complainOf(command, typed, "File not found");
    const place = if (std.mem.endsWith(u8, typed, folder.leaf)) typed[0 .. typed.len - folder.leaf.len] else "";
    var right = true;
    for (items) |*item| {
        if (item.directory) {
            right = unix.complain(command, &folder, item.name, "is a directory");
            continue;
        }
        var file = folder.openFile(item.name) catch {
            right = unix.complain(command, &folder, item.name, "can't be opened");
            continue;
        };
        defer file.close() catch {};
        var text: Text = .{ .from = .{ .file = &file } };
        to.text(&text, place, item.name, many or items.len > 1) catch |err| switch (err) {
            error.Unreadable => right = unix.complain(command, &folder, item.name, "can't be read"),
            else => |e| return e,
        };
    }
    return right;
}
