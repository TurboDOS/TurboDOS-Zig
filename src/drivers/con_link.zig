//! What goes between the two cores of a Pano Logic G1 besides the characters of a console:
//! the sessions of the second core each have a screen on the first one (`CONCPU`,
//! `cpucon.zig`). Everything is a byte after `MARK`; `MARK` itself is sent twice.

pub const MARK: u8 = 0x10;
/// Sessions of the second core that have a screen.
pub const SCREENS = 4;

const SELECT: u8 = 0x20;
const CLEAR: u8 = 0x30;
const FRONT: u8 = 0x40;
const SESSIONS: u8 = 0x80;

/// From the second core.
pub const Output = union(enum) {
    /// To the screen that was selected last.
    byte: u8,
    /// What follows is for this screen. At the start that is screen 0.
    select: u8,
    /// Empty, and as after power-on.
    clear: u8,
    /// This one has the keyboard.
    front: u8,
    /// Bit n: there is a session with screen n.
    sessions: u8,

    pub fn code(self: Output) u8 {
        return switch (self) {
            .byte => MARK,
            .select => |n| SELECT + n,
            .clear => |n| CLEAR + n,
            .front => |n| FRONT + n,
            .sessions => |mask| SESSIONS | mask,
        };
    }
};

/// To the second core.
pub const Input = union(enum) {
    /// A key for the screen in front.
    byte: u8,
    /// What a terminal behind it answers its program.
    answer: struct { screen: u8, byte: u8 },
    /// The key of a session.
    session: u8,
};

pub fn answerCode(screen: u8) u8 {
    return SELECT + screen;
}

pub fn sessionCode(screen: u8) u8 {
    return FRONT + screen;
}

pub const OutputReader = struct {
    marked: bool = false,

    pub fn next(self: *OutputReader, b: u8) ?Output {
        if (!self.marked) {
            if (b != MARK) return .{ .byte = b };
            self.marked = true;
            return null;
        }
        self.marked = false;
        if (b & SESSIONS != 0) return .{ .sessions = b & (1 << SCREENS) - 1 };
        const n = b & 0x0F;
        if (b == MARK) return .{ .byte = b };
        if (n >= SCREENS) return null;
        return switch (b & 0xF0) {
            SELECT => .{ .select = n },
            CLEAR => .{ .clear = n },
            FRONT => .{ .front = n },
            else => null,
        };
    }
};

pub const InputReader = struct {
    marked: bool = false,
    answers: ?u8 = null,

    pub fn next(self: *InputReader, b: u8) ?Input {
        if (self.answers) |screen| {
            self.answers = null;
            return .{ .answer = .{ .screen = screen, .byte = b } };
        }
        if (!self.marked) {
            if (b != MARK) return .{ .byte = b };
            self.marked = true;
            return null;
        }
        self.marked = false;
        if (b == MARK) return .{ .byte = b };
        const n = b & 0x0F;
        if (n >= SCREENS) return null;
        switch (b & 0xF0) {
            SELECT => self.answers = n,
            FRONT => return .{ .session = n },
            else => {},
        }
        return null;
    }
};

const testing = @import("std").testing;

test "what the second core sends comes back out" {
    var r: OutputReader = .{};
    for ([_]Output{ .{ .select = 3 }, .{ .clear = 0 }, .{ .front = 1 }, .{ .sessions = 0 }, .{ .sessions = 0x0F }, .{ .byte = MARK } }) |sent| {
        try testing.expectEqual(null, r.next(MARK));
        try testing.expectEqual(sent, r.next(sent.code()).?);
    }
    try testing.expectEqual(Output{ .byte = 0x90 }, r.next(0x90).?);
    for ("\x10x") |b| try testing.expectEqual(null, r.next(b));
}

test "keys, answers and the key of a session" {
    var r: InputReader = .{};
    try testing.expectEqual(Input{ .byte = 0x13 }, r.next(0x13).?);
    for ([_]u8{ MARK, answerCode(2) }) |b| try testing.expectEqual(null, r.next(b));
    try testing.expectEqual(Input{ .answer = .{ .screen = 2, .byte = MARK } }, r.next(MARK).?);
    try testing.expectEqual(null, r.next(MARK));
    try testing.expectEqual(Input{ .session = 1 }, r.next(sessionCode(1)).?);
    try testing.expectEqual(null, r.next(MARK));
    try testing.expectEqual(Input{ .byte = MARK }, r.next(MARK).?);
}
