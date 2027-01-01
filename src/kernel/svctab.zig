//! Services: the lines of the services file (`SVCFN`, usually `SERVICES.SYS`),
//! the output buffer of a service, and the rules for starting it again.
//!
//! No kernel or HAL imports, so all of this runs in the host unit tests. The
//! service manager itself is `svcmgr.zig`.
//!
//! A line is `name, options, command`:
//!
//!     ; servers of this machine
//!     TCPIP,  RESTART READY MEM=4, TCPIP
//!     TELNET, RESTART AFTER=TCPIP, TELNETD 23
//!     NIGHTLY, OFF, DO NIGHTLY
//!
//! The command is the rest of the line, so it can hold commas and `;` options.
//!
//! Two kinds of line are not services. `DRIVERS = K:/TEST` says where the files of the
//! drivers are, and `DRIVER CKTE1K = OFF` something about one of them.

const std = @import("std");

pub const MAX_SERVICES: usize = 8;
pub const NAME_LEN: usize = 8;
pub const MAX_COMMAND: usize = 96;
pub const MAX_DRIVER_LINES: usize = 8;
pub const MAX_LINE: usize = 160;

pub const TICKS_PER_SECOND: u64 = 50;
/// How often a service with `RESTART` is started again before it has failed.
pub const MAX_RETRIES: u8 = 3;
/// The pause before each of those starts, so that what it needs can recover.
const retry_pause = [MAX_RETRIES]u64{ 1 * TICKS_PER_SECOND, 5 * TICKS_PER_SECOND, 15 * TICKS_PER_SECOND };
/// After running this long, a service has all its retries again.
pub const GOOD_RUN: u64 = 5 * 60 * TICKS_PER_SECOND;

pub const Options = struct {
    /// Start it again when it ends.
    restart: bool = false,
    /// It reports itself when it is ready. Without this it is ready when started.
    ready: bool = false,
    /// Don't start it with the system, only with `SERVICE START`.
    off: bool = false,
    /// The most program memory in MB, 0 for `TPAMB`.
    mem_mb: u16 = 0,
    /// Index of the service that has to be ready first.
    after: ?u8 = null,
};

pub const Definition = struct {
    name_buf: [NAME_LEN]u8 = @splat(' '),
    name_len: u8 = 0,
    options: Options = .{},
    command_buf: [MAX_COMMAND]u8 = @splat(0),
    command_len: u8 = 0,

    pub fn name(self: *const Definition) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn command(self: *const Definition) []const u8 {
        return self.command_buf[0..self.command_len];
    }
};

pub const LineError = error{
    MissingFields,
    BadName,
    NameUsedTwice,
    UnknownOption,
    BadMemory,
    AfterUnknown,
    NoCommand,
    CommandTooLong,
    LineTooLong,
    TooManyServices,
    BadDrivers,
    BadDriver,
    TooManyDrivers,
};

/// What to tell the user about a line that can't be used.
pub fn describe(err: LineError) []const u8 {
    return switch (err) {
        error.MissingFields => "a line is: name, options, command",
        error.BadName => "a name has 1 to 8 letters or digits",
        error.NameUsedTwice => "this name is used twice",
        error.UnknownOption => "unknown option",
        error.BadMemory => "MEM= needs 1 to 65535 (MB)",
        error.AfterUnknown => "AFTER= needs the name of an earlier line",
        error.NoCommand => "the command is missing",
        error.CommandTooLong => "the command is too long",
        error.LineTooLong => "the line is too long",
        error.TooManyServices => "there are more than 8 services",
        error.BadDrivers => "DRIVERS = needs a drive and a directory, as K:/DRIVERS, or OFF",
        error.BadDriver => "DRIVER name = needs OFF, a directory as K:/TEST, or a device as 8086:10D3",
        error.TooManyDrivers => "there are more than 8 lines with DRIVER",
    };
}

/// What a line `DRIVERS = ` says.
pub const Drivers = struct {
    given: bool = false,
    /// 1 is A, 0 the system disk.
    drive: u8 = 0,
    /// The directory, without a `/` in front.
    path_buf: [MAX_PATH]u8 = undefined,
    /// 0: load no drivers.
    path_len: u8 = 0,

    pub const MAX_PATH = 64;

    pub fn path(self: *const Drivers) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    fn parse(raw: []const u8) LineError!Drivers {
        const text = withoutComment(raw);
        if (std.ascii.eqlIgnoreCase(text, "OFF")) return .{ .given = true };
        return parsePath(text);
    }

    fn parsePath(whole: []const u8) LineError!Drivers {
        var res: Drivers = .{ .given = true };
        var text = whole;
        if (text.len >= 2 and text[1] == ':') {
            const letter = std.ascii.toUpper(text[0]);
            if (letter < 'A' or letter > 'P') return error.BadDrivers;
            res.drive = letter - 'A' + 1;
            text = text[2..];
        }
        text = std.mem.trim(u8, text, "/\\");
        if (text.len == 0 or text.len > MAX_PATH) return error.BadDrivers;
        for (text, res.path_buf[0..text.len]) |c, *o| {
            if (c <= ' ' or c > '~' or std.mem.indexOfScalar(u8, ":,*?=\"", c) != null) return error.BadDrivers;
            o.* = if (c == '\\') '/' else std.ascii.toUpper(c);
        }
        res.path_len = @intCast(text.len);
        return res;
    }
};

fn withoutComment(raw: []const u8) []const u8 {
    return std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, ';') orelse raw.len], " \t");
}

/// What a line `DRIVER name = ` says about one driver.
pub const DriverLine = struct {
    /// As in a directory: with spaces at the end.
    name: [NAME_LEN]u8 = @splat(' '),
    /// Only with `SERVICE START`.
    off: bool = false,
    /// Its own directory, if `given`.
    dir: Drivers = .{},
    /// Vendor and device. It is for this device and no other, also when its file doesn't
    /// name that.
    device: ?[2]u16 = null,

    fn parse(name: []const u8, raw: []const u8) LineError!DriverLine {
        var res: DriverLine = .{};
        if (name.len > NAME_LEN) return error.BadName;
        for (name, res.name[0..name.len]) |c, *o| {
            if (c <= ' ' or c > '~' or std.mem.indexOfScalar(u8, ".:,*?=\"/\\;", c) != null) return error.BadName;
            o.* = std.ascii.toUpper(c);
        }
        var words = std.mem.tokenizeAny(u8, withoutComment(raw), " \t");
        if (words.peek() == null) return error.BadDriver;
        while (words.next()) |word| {
            if (std.ascii.eqlIgnoreCase(word, "OFF")) {
                res.off = true;
            } else if (word.len == 9 and word[4] == ':') {
                res.device = .{ try number(word[0..4]), try number(word[5..]) };
            } else {
                res.dir = Drivers.parsePath(word) catch return error.BadDriver;
            }
        }
        return res;
    }

    fn number(text: []const u8) LineError!u16 {
        for (text) |c| if (!std.ascii.isHex(c)) return error.BadDriver;
        return std.fmt.parseInt(u16, text, 16) catch error.BadDriver;
    }
};

/// What the services file says about drivers.
pub const DriverTable = struct {
    drivers: Drivers = .{},
    lines: [MAX_DRIVER_LINES]DriverLine = @splat(.{}),
    count: usize = 0,

    /// The part before and after the `=` of a line about drivers. Null for any other line.
    pub fn split(raw: []const u8) ?[2][]const u8 {
        const line = std.mem.trim(u8, raw, " \t\r\n");
        const at = std.mem.indexOfScalar(u8, line, '=') orelse return null;
        var words = std.mem.tokenizeAny(u8, line[0..at], " \t");
        const first = words.next() orelse return null;
        if (!std.ascii.eqlIgnoreCase(first, "DRIVERS") and !std.ascii.eqlIgnoreCase(first, "DRIVER")) return null;
        return .{ line[0..at], line[at + 1 ..] };
    }

    /// Returns false if the line is about something else.
    pub fn addLine(self: *DriverTable, raw: []const u8) LineError!bool {
        const parts = split(raw) orelse return false;
        var words = std.mem.tokenizeAny(u8, parts[0], " \t");
        const is_one = words.next().?.len == "DRIVER".len;
        const name = words.next();
        if (!is_one) {
            if (name != null) return error.BadDrivers;
            self.drivers = try Drivers.parse(parts[1]);
            return true;
        }
        if (words.next() != null) return error.BadDriver;
        const d = try DriverLine.parse(name orelse return error.BadDriver, parts[1]);
        if (self.find(&d.name) != null) return error.NameUsedTwice;
        if (self.count == MAX_DRIVER_LINES) return error.TooManyDrivers;
        self.lines[self.count] = d;
        self.count += 1;
        return true;
    }

    /// The line about the driver in the file `name`.
    pub fn find(self: *const DriverTable, name: *const [NAME_LEN]u8) ?*const DriverLine {
        for (self.lines[0..self.count]) |*d| {
            if (std.mem.eql(u8, &d.name, name)) return d;
        }
        return null;
    }
};

/// The services so far, in the order of the file.
pub const Table = struct {
    defs: [MAX_SERVICES]Definition = @splat(.{}),
    count: usize = 0,

    pub fn find(self: *const Table, wanted: []const u8) ?usize {
        for (self.defs[0..self.count], 0..) |*d, i| {
            if (std.ascii.eqlIgnoreCase(d.name(), wanted)) return i;
        }
        return null;
    }

    /// Adds the service of one line. Returns false for an empty line or a
    /// comment.
    pub fn addLine(self: *Table, raw: []const u8) LineError!bool {
        const line = std.mem.trim(u8, raw, " \t\r\n");
        if (line.len == 0 or line[0] == ';') return false;

        const comma1 = std.mem.indexOfScalar(u8, line, ',') orelse return error.MissingFields;
        const comma2 = std.mem.indexOfScalarPos(u8, line, comma1 + 1, ',') orelse return error.MissingFields;

        var def: Definition = .{};
        const name = std.mem.trim(u8, line[0..comma1], " \t");
        if (name.len == 0 or name.len > NAME_LEN) return error.BadName;
        for (name) |c| if (!std.ascii.isAlphanumeric(c)) return error.BadName;
        _ = std.ascii.upperString(&def.name_buf, name);
        def.name_len = @intCast(name.len);
        if (self.find(name) != null) return error.NameUsedTwice;

        def.options = try self.parseOptions(line[comma1 + 1 .. comma2]);

        const command = std.mem.trim(u8, line[comma2 + 1 ..], " \t");
        if (command.len == 0) return error.NoCommand;
        if (command.len > MAX_COMMAND) return error.CommandTooLong;
        @memcpy(def.command_buf[0..command.len], command);
        def.command_len = @intCast(command.len);

        if (self.count == MAX_SERVICES) return error.TooManyServices;
        self.defs[self.count] = def;
        self.count += 1;
        return true;
    }

    fn parseOptions(self: *const Table, text: []const u8) LineError!Options {
        var opts: Options = .{};
        var words = std.mem.tokenizeAny(u8, text, " \t");
        while (words.next()) |word| {
            if (std.ascii.eqlIgnoreCase(word, "RESTART")) {
                opts.restart = true;
            } else if (std.ascii.eqlIgnoreCase(word, "READY")) {
                opts.ready = true;
            } else if (std.ascii.eqlIgnoreCase(word, "OFF")) {
                opts.off = true;
            } else if (std.ascii.startsWithIgnoreCase(word, "MEM=")) {
                const mb = std.fmt.parseInt(u16, word[4..], 10) catch return error.BadMemory;
                if (mb == 0) return error.BadMemory;
                opts.mem_mb = mb;
            } else if (std.ascii.startsWithIgnoreCase(word, "AFTER=")) {
                opts.after = @intCast(self.find(word[6..]) orelse return error.AfterUnknown);
            } else {
                return error.UnknownOption;
            }
        }
        return opts;
    }
};

/// Splits a text file that arrives in records into lines. The text ends at the
/// end of the file or at Ctrl-Z (0x1A).
pub const LineReader = struct {
    buf: [MAX_LINE]u8 = undefined,
    len: usize = 0,
    /// The current line is longer than `buf`.
    overflow: bool = false,
    ended: bool = false,

    pub const Line = struct { text: []const u8, too_long: bool };

    /// Takes one character. Returns the line that it completes.
    pub fn feed(self: *LineReader, ch: u8) ?Line {
        if (self.ended) return null;
        if (ch == 0x1A) return self.finish();
        if (ch == '\n') return self.take();
        if (self.len == self.buf.len) {
            self.overflow = true;
        } else {
            self.buf[self.len] = ch;
            self.len += 1;
        }
        return null;
    }

    /// The last line, when no line end follows it.
    pub fn finish(self: *LineReader) ?Line {
        if (self.ended) return null;
        self.ended = true;
        return if (self.len > 0) self.take() else null;
    }

    fn take(self: *LineReader) Line {
        const line: Line = .{ .text = self.buf[0..self.len], .too_long = self.overflow };
        self.len = 0;
        self.overflow = false;
        return line;
    }
};

/// The last output of a service, also after it has ended. `total` counts all
/// bytes ever written, so a reader can follow the output by position.
pub const LogRing = struct {
    pub const SIZE: usize = 4096;

    buf: [SIZE]u8 = @splat(0),
    total: u32 = 0,

    pub fn put(self: *LogRing, ch: u8) void {
        self.buf[self.total % SIZE] = ch;
        self.total +%= 1;
    }

    pub fn write(self: *LogRing, bytes: []const u8) void {
        for (bytes) |ch| self.put(ch);
    }

    /// Copies output from position `from` to `out`. When that is no longer in
    /// the buffer, starts with the oldest byte that is. Returns the number of
    /// bytes and the position after them.
    pub fn read(self: *const LogRing, from: u32, out: []u8) struct { n: usize, next: u32 } {
        var pos = from;
        const waiting = self.total -% pos;
        if (waiting > SIZE) pos = if (self.total > SIZE) self.total - @as(u32, SIZE) else 0;
        var n: usize = 0;
        while (n < out.len and pos != self.total) : (n += 1) {
            out[n] = self.buf[pos % SIZE];
            pos +%= 1;
        }
        return .{ .n = n, .next = pos };
    }
};

/// Why a service ended.
pub const Reason = enum(u8) {
    none = 0,
    /// The command ended by itself, with a return code.
    exited = 1,
    fault = 2,
    not_found = 3,
    no_memory = 4,
    load_error = 5,
    /// It read the keyboard, which a service doesn't have.
    keyboard = 6,
    aborted = 7,
    server_lost = 8,
    /// `SERVICE STOP` or a shutdown.
    stopped = 9,
    other_error = 10,
};

pub const Next = union(enum) {
    /// It did what it had to do.
    ended,
    failed,
    /// Start it again after this many ticks.
    retry: u64,
};

/// What to do after a service ended without being stopped. `retries` counts the
/// starts since the last good run.
pub fn afterEnd(
    restart: bool,
    retries: *u8,
    ran_ticks: u64,
    reason: Reason,
    code: u16,
    server_up: bool,
) Next {
    if (!restart) return if (reason == .exited and code == 0) .ended else .failed;
    if (ran_ticks >= GOOD_RUN) retries.* = 0;
    // Without the file server no command can run: that is not its own fault.
    if (!server_up) return .{ .retry = retry_pause[0] };
    if (retries.* >= MAX_RETRIES) return .failed;
    const pause = retry_pause[retries.*];
    retries.* += 1;
    return .{ .retry = pause };
}

test "services file: a line about one driver" {
    var t: DriverTable = .{};
    for ([_][]const u8{
        "driver ckte1k = off ; for now",
        "DRIVER CKTASX=K:/test/new 0b95:1790",
        "DRIVER CKT-2 = 8086:10D3",
    }) |line| try std.testing.expect(try t.addLine(line));
    for ([_][]const u8{ "DRIVER, RESTART MEM=4, VER", "; DRIVER X = OFF", "" }) |line| try std.testing.expect(!try t.addLine(line));
    try std.testing.expectEqual(3, t.count);
    const a = t.find("CKTE1K  ").?;
    try std.testing.expect(a.off and !a.dir.given and a.device == null);
    const b = t.find("CKTASX  ").?;
    try std.testing.expect(!b.off and b.dir.drive == 11 and b.dir.given);
    try std.testing.expectEqualStrings("TEST/NEW", b.dir.path());
    try std.testing.expectEqual([2]u16{ 0x0B95, 0x1790 }, b.device.?);
    try std.testing.expect(!t.find("CKT-2   ").?.dir.given);
    try std.testing.expectEqual(null, t.find("CKT     "));
    const S = struct { LineError, []const u8 };
    for ([_]S{
        .{ error.BadDriver, "DRIVER CKTX =" },           .{ error.BadDriver, "DRIVER = OFF" },
        .{ error.BadDriver, "DRIVER A B = OFF" },        .{ error.BadDriver, "DRIVER CKTX = 80860:1" },
        .{ error.BadDriver, "DRIVER CKTX = 80+6:10D3" }, .{ error.BadDriver, "DRIVER CKTX = Z:/X" },
        .{ error.BadName, "DRIVER CKTX.DRV = OFF" },     .{ error.BadName, "DRIVER CKTX56789 = OFF" },
        .{ error.NameUsedTwice, "DRIVER CKTASX = OFF" },
    }) |s| try std.testing.expectError(s[0], t.addLine(s[1]));
    for ("ABCDE") |c| _ = try t.addLine(&[_]u8{ 'D', 'R', 'I', 'V', 'E', 'R', ' ', c, '=', 'O', 'F', 'F' });
    try std.testing.expectError(error.TooManyDrivers, t.addLine("DRIVER F=OFF"));
}

test "services file: fields, options, comments and commands with commas" {
    var t: Table = .{};
    try std.testing.expect(!try t.addLine("; TCPIP,,X"));
    try std.testing.expect(!try t.addLine("  \t\r"));
    try std.testing.expect(try t.addLine("tcpip, restart READY mem=4, TCPIP\r"));
    try std.testing.expect(try t.addLine("TELNET,AFTER=TcpIp RESTART,TELNETD 23,24 ;L\\VER"));
    try std.testing.expect(try t.addLine("CLEAN,,DELETE *.TMP ;N"));
    try std.testing.expect(try t.addLine("NIGHTLY,OFF, DO NIGHTLY"));

    try std.testing.expectEqual(@as(usize, 4), t.count);
    const tcp = &t.defs[0];
    try std.testing.expectEqualStrings("TCPIP", tcp.name());
    try std.testing.expectEqualStrings("TCPIP", tcp.command());
    try std.testing.expectEqual(Options{ .restart = true, .ready = true, .mem_mb = 4 }, tcp.options);
    const telnet = &t.defs[t.find("telnet").?];
    try std.testing.expectEqualStrings("TELNETD 23,24 ;L\\VER", telnet.command());
    try std.testing.expectEqual(Options{ .restart = true, .after = 0 }, telnet.options);
    try std.testing.expectEqual(Options{}, t.defs[2].options);
    try std.testing.expect(t.defs[3].options.off);
}

test "services file: where the drivers are" {
    var t: DriverTable = .{};
    try std.testing.expect(!t.drivers.given);
    try std.testing.expect(try t.addLine("drivers = k:/Test/new ; for a try\r"));
    try std.testing.expect(t.drivers.given and t.drivers.drive == 11);
    try std.testing.expectEqualStrings("TEST/NEW", t.drivers.path());
    for ([_][]const u8{ "DRIVERS=", "DRIVERS=K:", "DRIVERS=Q:/X", "DRIVERS=K:/A B", "DRIVERS=/*", "DRIVERS=/" ++ @as([65]u8, @splat('A')) }) |bad| {
        try std.testing.expectError(error.BadDrivers, t.addLine(bad));
    }
    try std.testing.expectEqualStrings("TEST/NEW", t.drivers.path());
    _ = try t.addLine("DRIVERS=\\NEW");
    try std.testing.expect(t.drivers.drive == 0 and t.drivers.path().len == 3);
    _ = try t.addLine("DRIVERS = OFF");
    try std.testing.expect(t.drivers.given and t.drivers.path().len == 0);
    // A service can have that name.
    try std.testing.expect(!try t.addLine("DRIVERS, MEM=4, X"));
}

test "services file: a bad line is refused and changes nothing" {
    var t: Table = .{};
    _ = try t.addLine("ONE,,VER");
    const bad = [_]struct { []const u8, LineError }{
        .{ "TWO", error.MissingFields },
        .{ "TWO,VER", error.MissingFields },
        .{ ",,VER", error.BadName },
        .{ "TOOLONGNAME,,VER", error.BadName },
        .{ "A B,,VER", error.BadName },
        .{ "one,,VER", error.NameUsedTwice },
        .{ "TWO,FAST,VER", error.UnknownOption },
        .{ "TWO,MEM=0,VER", error.BadMemory },
        .{ "TWO,MEM=65536,VER", error.BadMemory },
        .{ "TWO,MEM=4M,VER", error.BadMemory },
        .{ "TWO,AFTER=TWO,VER", error.AfterUnknown },
        .{ "TWO,AFTER=,VER", error.AfterUnknown },
        .{ "TWO,, ", error.NoCommand },
        .{ "TWO,," ++ @as([MAX_COMMAND + 1]u8, @splat(120)), error.CommandTooLong },
    };
    for (bad) |b| try std.testing.expectError(b[1], t.addLine(b[0]));
    try std.testing.expectEqual(@as(usize, 1), t.count);

    var name = "S1,,VER".*;
    while (t.count < MAX_SERVICES) : (name[1] += 1) _ = try t.addLine(&name);
    try std.testing.expectError(error.TooManyServices, t.addLine("NINE,,VER"));
}

test "LineReader: CR LF, a last line without an end, Ctrl-Z and long lines" {
    var r: LineReader = .{};
    var got: [8]u8 = undefined;
    var n: usize = 0;
    for ("ab\r\n\nc" ++ @as([200]u8, @splat(120)) ++ "\nd\x1Aafter\n") |ch| {
        if (r.feed(ch)) |line| {
            got[n] = if (line.too_long) 'L' else if (line.text.len == 0) '-' else line.text[0];
            n += 1;
        }
    }
    try std.testing.expectEqualStrings("a-Ld", got[0..n]);
    try std.testing.expect(r.finish() == null);

    r = .{};
    try std.testing.expect(r.feed('z') == null);
    try std.testing.expectEqualStrings("z", r.finish().?.text);
}

test "LogRing keeps the newest output and gives it by position" {
    var log: LogRing = .{};
    var out: [LogRing.SIZE + 10]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), log.read(0, &out).n);
    log.write("hello");
    const first = log.read(0, out[0..3]);
    try std.testing.expectEqualStrings("hel", out[0..first.n]);
    const rest = log.read(first.next, &out);
    try std.testing.expectEqualStrings("lo", out[0..rest.n]);
    try std.testing.expectEqual(@as(usize, 0), log.read(rest.next, &out).n);

    for (0..LogRing.SIZE) |i| log.put(@truncate(i));
    const all = log.read(0, &out);
    try std.testing.expectEqual(LogRing.SIZE, all.n);
    try std.testing.expectEqual(@as(u8, 0), out[0]);
    try std.testing.expectEqual(log.total, all.next);
    // A position that never was gives what there is, not an endless read.
    try std.testing.expectEqual(LogRing.SIZE, log.read(log.total + 99, &out).n);
}

test "afterEnd: three retries, a good run resets them, a lost server doesn't count" {
    var tries: u8 = 0;
    try std.testing.expectEqual(Next.ended, afterEnd(false, &tries, 5, .exited, 0, true));
    try std.testing.expectEqual(Next.failed, afterEnd(false, &tries, 5, .exited, 1, true));
    try std.testing.expectEqual(Next.failed, afterEnd(false, &tries, 5, .fault, 0, true));

    for (retry_pause) |pause| {
        try std.testing.expectEqual(Next{ .retry = pause }, afterEnd(true, &tries, 5, .fault, 0, true));
    }
    try std.testing.expectEqual(Next{ .retry = retry_pause[0] }, afterEnd(true, &tries, 5, .server_lost, 0, false));
    try std.testing.expectEqual(Next.failed, afterEnd(true, &tries, GOOD_RUN - 1, .exited, 0, true));
    try std.testing.expectEqual(Next{ .retry = retry_pause[0] }, afterEnd(true, &tries, GOOD_RUN, .exited, 0, true));
    try std.testing.expectEqual(@as(u8, 1), tries);
}
