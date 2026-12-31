//! Functions 245 to 247: a program holds the terminal of a session, on a system
//! with the module `PTYMGR`. It reads what the session prints and types for it.
//!
//! When the program ends, its sessions go on without it. Another program, or the
//! same one after a restart, can claim them.

const std = @import("std");
const sys = @import("sys.zig");

pub const Error = error{
    /// The system has no `PTYMGR`.
    NoTerminals,
    /// Another program has it, or it is on the machine's own console.
    Busy,
    /// This program doesn't hold it.
    NotHeld,
    BadParameter,
    /// The session has ended.
    Ended,
    TooMany,
    NotPrivileged,
    NoMemory,
};

pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.NoTerminals => "no module PTYMGR",
        error.Busy => "the session is in use",
        error.NotHeld => "not a terminal of this program",
        error.BadParameter => "bad parameter",
        error.Ended => "the session has ended",
        error.TooMany => "too many sessions",
        error.NotPrivileged => "privileged users only",
        error.NoMemory => "not enough memory",
    };
}

fn check(res: usize) Error!u31 {
    const n: i32 = @truncate(@as(isize, @bitCast(res)));
    return switch (n) {
        -1 => error.NoTerminals,
        -2 => error.Busy,
        -3 => error.NotHeld,
        -6 => error.Ended,
        -12 => error.TooMany,
        -13 => error.NotPrivileged,
        -14 => error.NoMemory,
        else => if (n < 0) error.BadParameter else @intCast(n),
    };
}

/// Sessions that `start` makes have numbers from here on.
pub const FIRST_NUMBER = 11;
pub const LAST_NUMBER = 18;

/// `Control` in `src/kernel/ptymgr.zig`.
pub const Status = extern struct {
    op: u32 = 0,
    number: u32 = 0,
    /// The process that holds the terminal, or 0.
    owner: u16 = 0,
    /// 1: this program holds it.
    ready: u16 = 0,
    /// 1: the session runs. 0: it has ended, or there is none.
    up: u16 = 0,
    /// This program's own session.
    self: u16 = 0,
    user: u8 = 0,
    /// 2: privileged. 4: nobody is logged on.
    flags: u8 = 0,
    cols: u16 = 0,
    rows: u16 = 0,
    /// 1: the user wants to disconnect.
    leave: u8 = 0,
    /// The attention character, or 0 while the session has none.
    attention: u8 = 0,
    /// The name given to `start`, filled up with spaces.
    name: [8]u8 = @splat(' '),
};

const Transfer = extern struct { number: u32, buf: usize, len: u32 };

pub const Options = struct {
    /// The user to begin as. Without it, the user of `AUTUSR`, as on the
    /// machine's own console.
    user: ?struct { number: u5, privileged: bool } = null,
    /// Nobody is logged on yet: `LOGON` asks who it is. When it ends without a
    /// user, or when the user logs off, the session ends.
    log_on: bool = false,
    /// Whose session it is, up to 8 characters. The kernel only keeps it.
    name: []const u8 = "",
    cols: u16 = 80,
    rows: u16 = 24,
};

fn control(s: *Status) Error!u31 {
    return check(sys.ecall(245, @intFromPtr(s), 0, 0));
}

/// Session `number`, held by this program or not.
pub fn status(number: u32) Error!Status {
    var s: Status = .{ .number = number };
    _ = try control(&s);
    return s;
}

pub const Terminal = struct {
    number: u32,

    /// Starts a session. For privileged users.
    pub fn start(options: Options) Error!Terminal {
        var s: Status = .{ .op = 3, .cols = options.cols, .rows = options.rows };
        if (options.log_on) {
            s.flags = 4;
        } else if (options.user) |u| {
            s.user = u.number;
            s.flags = if (u.privileged) 3 else 1;
        }
        const n = @min(options.name.len, s.name.len);
        @memcpy(s.name[0..n], options.name[0..n]);
        _ = try control(&s);
        return .{ .number = s.number };
    }

    /// Takes the terminal of a session that runs and that nobody has. The first
    /// output is the line that it was left at, such as the prompt. For
    /// privileged users.
    pub fn claim(number: u32) Error!Terminal {
        var s: Status = .{ .op = 1, .number = number };
        _ = try control(&s);
        return .{ .number = number };
    }

    /// As `claim`, also for a session on the machine's own console. It stays there,
    /// or can come there: both see all output, and both type.
    pub fn share(number: u32) Error!Terminal {
        var s: Status = .{ .op = 6, .number = number };
        _ = try control(&s);
        return .{ .number = number };
    }

    fn command(self: Terminal, op: u32) void {
        var s: Status = .{ .op = op, .number = self.number };
        _ = control(&s) catch {};
    }

    /// Gives it back. The session goes on, if it has not ended.
    pub fn release(self: Terminal) void {
        self.command(2);
    }

    /// Tells the session to end, whatever its program does. Then read the rest of
    /// the output, until `Ended`, and call `release`.
    pub fn end(self: Terminal) void {
        self.command(4);
    }

    /// For programs that ask how big the screen is.
    pub fn setSize(self: Terminal, cols: u16, rows: u16) void {
        var s: Status = .{ .op = 5, .number = self.number, .cols = cols, .rows = rows };
        _ = control(&s) catch {};
    }

    /// What the session has printed: how many bytes, 0 for nothing. Fails with
    /// `Ended` after the last output.
    pub fn read(self: Terminal, buf: []u8) Error!usize {
        const t: Transfer = .{ .number = self.number, .buf = @intFromPtr(buf.ptr), .len = std.math.lossyCast(u32, buf.len) };
        return try check(sys.ecall(246, @intFromPtr(&t), 0, 0));
    }

    /// Types for the session. Returns how many bytes it took, 0 when there is no
    /// room now.
    pub fn write(self: Terminal, keys: []const u8) Error!usize {
        const t: Transfer = .{ .number = self.number, .buf = @intFromPtr(keys.ptr), .len = std.math.lossyCast(u32, keys.len) };
        return try check(sys.ecall(247, @intFromPtr(&t), 0, 0));
    }
};

comptime {
    if (@sizeOf(Status) != 32) @compileError("Status must be 32 bytes");
}
