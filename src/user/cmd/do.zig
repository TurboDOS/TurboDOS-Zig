const std = @import("std");
const tdos = @import("libtdos");

pub const MAX_ARGS: usize = 32;

pub const ParseError = error{
    MissingFilename,
    InvalidDrive,
    InvalidFilename,
    TooManyArgs,
};

pub const ParsedDo = struct {
    fcb: [36]u8 = @splat(0),
    args: [MAX_ARGS][]const u8 = undefined,
    arg_count: usize = 0,
};

fn skipSpaces(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) : (i += 1) {}
    return i;
}

/// Parses `DO [d:]filename {arg1 arg2 ...}` per UG5.
/// Defaults extension to `.DO` when none is specified.
/// Supports quoted args (`"hello world"`, `'...'`) including empty `""` / `''`.
pub fn parseDoTail(raw_tail: []const u8) ParseError!ParsedDo {
    const tail = std.mem.trim(u8, raw_tail, " \t\r\n");
    if (tail.len == 0) return error.MissingFilename;

    var out: ParsedDo = .{};

    var i: usize = 0;
    while (i < tail.len and tail[i] != ' ' and tail[i] != '\t') : (i += 1) {}
    const filespec = tail[0..i];

    var parsed_fcb = tdos.path.parseFcb(filespec) catch |err| switch (err) {
        error.InvalidDrive => return error.InvalidDrive,
        error.InvalidFilename, error.InvalidPath => return error.InvalidFilename,
    };
    if (!parsed_fcb.has_name or parsed_fcb.has_wild) {
        return error.InvalidFilename;
    }

    const after_drv = if (parsed_fcb.has_drive) filespec[2..] else filespec;
    if (std.mem.indexOfScalar(u8, after_drv, '.') == null) {
        @memcpy(parsed_fcb.fcb[9..12], "DO ");
    }
    out.fcb = parsed_fcb.fcb;

    i = skipSpaces(tail, i);
    while (i < tail.len) {
        if (out.arg_count >= MAX_ARGS) return error.TooManyArgs;
        const ch = tail[i];
        if (ch == '"' or ch == '\'') {
            const quote = ch;
            i += 1;
            const arg_start = i;
            while (i < tail.len and tail[i] != quote) : (i += 1) {}
            out.args[out.arg_count] = tail[arg_start..i];
            out.arg_count += 1;
            if (i < tail.len and tail[i] == quote) {
                i += 1;
            }
        } else {
            const arg_start = i;
            while (i < tail.len and tail[i] != ' ' and tail[i] != '\t') : (i += 1) {}
            out.args[out.arg_count] = tail[arg_start..i];
            out.arg_count += 1;
        }
        i = skipSpaces(tail, i);
    }

    return out;
}

/// Replaces the last non-space character of a 3-byte FCB extension with `$`
/// (e.g. `"DO "` -> `"DO$"`, `"BAT"` -> `"BA$"`).
pub fn makeTempExt(ext: *const [3]u8) [3]u8 {
    var out = ext.*;
    const len = std.mem.trimEnd(u8, ext, " ").len;
    if (len < 3) {
        out[len] = '$';
    } else {
        out[2] = '$';
    }
    return out;
}

/// Returns the 0-based drive index for the temporary `.DO$` file: the same
/// drive as the source `.DO` file when specified, else `cur_drv`.
pub fn tempDrive(parsed_fcb_drv: u8, cur_drv: u8) u8 {
    return if (parsed_fcb_drv != 0) parsed_fcb_drv - 1 else cur_drv;
}

/// Formats `<user><DRV>:<tmpname>` for the final `DELETE` cleanup line.
pub fn formatDeleteSpec(user: u8, drv: u8, fcb_name11: *const [11]u8, out: *[20]u8) []const u8 {
    var name_buf: [12]u8 = undefined;
    const tmp_short = tdos.path.formatName83Trimmed(fcb_name11, &name_buf);
    return std.fmt.bufPrint(out, "{d}{c}:{s}", .{
        user,
        'A' + @as(u8, @intCast(drv & 0x0F)),
        tmp_short,
    }) catch tmp_short;
}

fn LookaheadReader(comptime Inner: type) type {
    return struct {
        inner: Inner,
        buf: [260]u8 = undefined,
        head: usize = 0,
        tail: usize = 0,

        const Self = @This();

        fn nextByte(self: *Self) !?u8 {
            if (self.head < self.tail) {
                const ch = self.buf[self.head];
                self.head += 1;
                if (self.head == self.tail) {
                    self.head = 0;
                    self.tail = 0;
                }
                return ch;
            }
            return try self.inner.nextByte();
        }

        fn pushBack(self: *Self, data: []const u8) void {
            if (data.len == 0) return;
            const rem = self.tail - self.head;
            if (rem > 0) {
                std.mem.copyBackwards(u8, self.buf[data.len .. data.len + rem], self.buf[self.head..self.tail]);
            }
            @memcpy(self.buf[0..data.len], data);
            self.head = 0;
            self.tail = data.len + rem;
        }
    };
}

fn emitByte(writer: anytype, ch: u8, last_byte: *?u8) !void {
    try writer.writeByte(ch);
    last_byte.* = ch;
}

fn emitSlice(writer: anytype, s: []const u8, last_byte: *?u8) !void {
    for (s) |ch| {
        try emitByte(writer, ch, last_byte);
    }
}

/// Streams `raw_reader` into `writer`, substituting `{n}` and `{n,default}`
/// parameters and appending `DELETE <tmp_delete_spec>\r\n`.
pub fn substituteStream(
    raw_reader: anytype,
    writer: anytype,
    args: []const []const u8,
    tmp_delete_spec: []const u8,
) !void {
    var reader = LookaheadReader(@TypeOf(raw_reader)){ .inner = raw_reader };
    var last_byte: ?u8 = null;

    while (try reader.nextByte()) |ch| {
        if (ch == '{') {
            var spec_buf: [128]u8 = undefined;
            var spec_len: usize = 0;
            var closed = false;
            var valid_prefix = true;
            var param_num: usize = 0;
            var digit_count: usize = 0;
            var comma_idx: ?usize = null;

            while (spec_len < spec_buf.len) {
                const c = (try reader.nextByte()) orelse {
                    valid_prefix = false;
                    break;
                };
                if (c == '\r' or c == '\n' or c == 0x1A) {
                    spec_buf[spec_len] = c;
                    spec_len += 1;
                    valid_prefix = false;
                    break;
                }
                if (c == '}') {
                    closed = true;
                    break;
                }
                spec_buf[spec_len] = c;
                spec_len += 1;
                if (comma_idx == null) {
                    if (c >= '0' and c <= '9') {
                        digit_count += 1;
                        param_num = @min(param_num * 10 + (c - '0'), 1000);
                    } else if (c == ',' and digit_count > 0) {
                        comma_idx = spec_len - 1;
                    } else {
                        valid_prefix = false;
                        break;
                    }
                }
            }

            if (closed and valid_prefix and digit_count > 0 and param_num >= 1) {
                const val: []const u8 = if (param_num <= args.len) args[param_num - 1] else "";
                if (val.len > 0) {
                    try emitSlice(writer, val, &last_byte);
                } else if (comma_idx) |ci| {
                    try emitSlice(writer, spec_buf[ci + 1 .. spec_len], &last_byte);
                }
                continue;
            }

            try emitByte(writer, '{', &last_byte);
            reader.pushBack(spec_buf[0..spec_len]);
            continue;
        }
        try emitByte(writer, ch, &last_byte);
    }

    if (last_byte) |lb| {
        if (lb == '\r') {
            try emitByte(writer, '\n', &last_byte);
        } else if (lb != '\n') {
            try emitSlice(writer, "\r\n", &last_byte);
        }
    }
    try emitSlice(writer, "DELETE ", &last_byte);
    try emitSlice(writer, tmp_delete_spec, &last_byte);
    try emitSlice(writer, "\r\n", &last_byte);
}

const FcbReader = struct {
    fcb: *[36]u8,
    dma: *[128]u8,
    buf: [128]u8 = undefined,
    pos: usize = 0,
    avail: usize = 0,
    exact_rem: ?u32,
    eof: bool = false,

    fn nextByte(self: *FcbReader) !?u8 {
        if (self.eof) return null;
        if (self.pos >= self.avail) {
            if (self.exact_rem) |rem| {
                if (rem == 0) {
                    self.eof = true;
                    return null;
                }
            }
            _ = tdos.sys.fDmaOff(self.dma);
            if (tdos.sys.fReadSeq(self.fcb) != 0) {
                self.eof = true;
                return null;
            }
            self.buf = self.dma.*;
            self.pos = 0;
            if (self.exact_rem) |rem| {
                const n: usize = @intCast(@min(rem, 128));
                self.avail = n;
                self.exact_rem = rem - @as(u32, @intCast(n));
            } else {
                self.avail = 128;
            }
        }
        const ch = self.buf[self.pos];
        self.pos += 1;
        if (self.exact_rem == null and ch == 0x1A) {
            self.eof = true;
            return null;
        }
        return ch;
    }
};

const FcbWriter = struct {
    fcb: *[36]u8,
    dma: *[128]u8,
    buf: [128]u8 = undefined,
    pos: usize = 0,
    total_bytes: u32 = 0,
    exact: bool,

    fn writeByte(self: *FcbWriter, ch: u8) !void {
        self.buf[self.pos] = ch;
        self.pos += 1;
        self.total_bytes += 1;
        if (self.pos == 128) {
            self.dma.* = self.buf;
            _ = tdos.sys.fDmaOff(self.dma);
            if (tdos.sys.fWriteSeq(self.fcb) != 0) {
                return error.WriteFailed;
            }
            self.pos = 0;
        }
    }

    fn finish(self: *FcbWriter) !void {
        if (self.pos > 0) {
            @memset(self.buf[self.pos..128], 0x1A);
            self.dma.* = self.buf;
            _ = tdos.sys.fDmaOff(self.dma);
            if (tdos.sys.fWriteSeq(self.fcb) != 0) {
                return error.WriteFailed;
            }
            self.pos = 0;
        }
        if (self.exact) {
            std.mem.writeInt(u32, self.fcb[32..36], self.total_bytes, .little);
            if (tdos.sys.tdosSetLen(self.fcb) != 0) {
                return error.WriteFailed;
            }
        }
    }
};

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    var parsed = parseDoTail(tail) catch |err| {
        switch (err) {
            error.MissingFilename => tdos.io.screenLine("Usage: DO [d:]filename {arg1 arg2 ...}"),
            error.InvalidDrive => tdos.io.screenLine("Invalid drive"),
            error.InvalidFilename => tdos.io.screenLine("Invalid filename"),
            error.TooManyArgs => tdos.io.screenLine("Too many arguments"),
        }
        return 1;
    };

    if (parsed.arg_count == 0) {
        if (tdos.sys.tdosActivateDo(&parsed.fcb) != 0) {
            tdos.io.screenLine("Unable to activate DO file");
            return 1;
        }
        return 0;
    }

    var dma: [128]u8 = @splat(0);
    _ = tdos.sys.fDmaOff(&dma);

    var src_fcb = parsed.fcb;
    var exact_len: ?u32 = null;
    src_fcb[32] = 1; // T-44 open read-only
    if (tdos.sys.tdosOpenLen(&src_fcb) == 0) {
        exact_len = std.mem.readInt(u32, src_fcb[32..36], .little);
        src_fcb[12] = 0;
        src_fcb[14] = 0;
        src_fcb[32] = 0;
    } else {
        src_fcb[12] = 0;
        src_fcb[14] = 0;
        src_fcb[32] = 0;
        src_fcb[6] |= 0x80;
        if (tdos.sys.fOpen(&src_fcb) != 0) {
            tdos.io.screenLine("Unable to activate DO file");
            return 1;
        }
    }
    var src_open = true;
    defer if (src_open) {
        _ = tdos.sys.fClose(&src_fcb);
    };

    const cur_drv = tdos.sys.drvGet();
    const src_drv = tempDrive(parsed.fcb[0], cur_drv);
    const cur_user: u8 = @truncate(tdos.sys.fUserNum(0xFF));
    var tmp_fcb: [36]u8 = @splat(0);
    tmp_fcb[0] = src_drv + 1;
    @memcpy(tmp_fcb[1..9], parsed.fcb[1..9]);
    const tmp_ext = makeTempExt(parsed.fcb[9..12]);
    @memcpy(tmp_fcb[9..12], &tmp_ext);

    var del_fcb: [36]u8 = @splat(0);
    @memcpy(del_fcb[0..12], tmp_fcb[0..12]);
    _ = tdos.sys.fDelete(&del_fcb);

    var tmp_exact = false;
    if (tdos.sys.tdosMakeLen(&tmp_fcb) == 0) {
        tmp_exact = true;
    } else if (tdos.sys.fMake(&tmp_fcb) != 0) {
        tdos.io.screenLine("Unable to create temporary DO file");
        return 1;
    }
    var tmp_open = true;
    var tmp_cleanup = true;
    defer if (tmp_open) {
        _ = tdos.sys.fClose(&tmp_fcb);
    };
    defer if (tmp_cleanup) {
        var dfcb: [36]u8 = @splat(0);
        @memcpy(dfcb[0..12], tmp_fcb[0..12]);
        _ = tdos.sys.fDelete(&dfcb);
    };

    var del_spec_buf: [20]u8 = undefined;
    const del_spec = formatDeleteSpec(cur_user, src_drv, tmp_fcb[1..12], &del_spec_buf);

    var reader = FcbReader{
        .fcb = &src_fcb,
        .dma = &dma,
        .exact_rem = exact_len,
    };
    var writer = FcbWriter{
        .fcb = &tmp_fcb,
        .dma = &dma,
        .exact = tmp_exact,
    };

    substituteStream(&reader, &writer, parsed.args[0..parsed.arg_count], del_spec) catch {
        tdos.io.screenLine("Unable to write temporary DO file");
        return 1;
    };
    writer.finish() catch {
        tdos.io.screenLine("Unable to write temporary DO file");
        return 1;
    };

    _ = tdos.sys.fClose(&src_fcb);
    src_open = false;
    _ = tdos.sys.fClose(&tmp_fcb);
    tmp_open = false;

    if (tdos.sys.tdosActivateDo(&tmp_fcb) != 0) {
        tdos.io.screenLine("Unable to activate DO file");
        return 1;
    }

    tmp_cleanup = false;
    return 0;
}

// --- Host unit tests ---

const SliceReader = struct {
    data: []const u8,
    pos: usize = 0,

    fn nextByte(self: *SliceReader) !?u8 {
        if (self.pos >= self.data.len) return null;
        const ch = self.data[self.pos];
        self.pos += 1;
        return ch;
    }
};

const BufWriter = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,

    fn writeByte(self: *BufWriter, ch: u8) !void {
        if (self.len >= self.buf.len) return error.BufferFull;
        self.buf[self.len] = ch;
        self.len += 1;
    }

    fn slice(self: *const BufWriter) []const u8 {
        return self.buf[0..self.len];
    }
};

test "parseDoTail handles default .DO, drive prefix, quoted/empty args, and errors" {
    const p1 = try parseDoTail("runbas");
    try std.testing.expectEqual(@as(u8, 0), p1.fcb[0]);
    try std.testing.expectEqualSlices(u8, "RUNBAS  DO ", p1.fcb[1..12]);
    try std.testing.expectEqual(@as(usize, 0), p1.arg_count);

    const p2 = try parseDoTail("b:test.bat  \"hello world\"  \"\"  'single quoted'  plain");
    try std.testing.expectEqual(@as(u8, 2), p2.fcb[0]);
    try std.testing.expectEqualSlices(u8, "TEST    BAT", p2.fcb[1..12]);
    try std.testing.expectEqual(@as(usize, 4), p2.arg_count);
    try std.testing.expectEqualStrings("hello world", p2.args[0]);
    try std.testing.expectEqualStrings("", p2.args[1]);
    try std.testing.expectEqualStrings("single quoted", p2.args[2]);
    try std.testing.expectEqualStrings("plain", p2.args[3]);

    try std.testing.expectError(error.MissingFilename, parseDoTail("   "));
    try std.testing.expectError(error.InvalidDrive, parseDoTail("Q:TEST"));
    try std.testing.expectError(error.InvalidFilename, parseDoTail("*.DO"));
}

test "makeTempExt replaces last char of extension with $" {
    try std.testing.expectEqualSlices(u8, "DO$", &makeTempExt("DO "));
    try std.testing.expectEqualSlices(u8, "BA$", &makeTempExt("BAT"));
    try std.testing.expectEqualSlices(u8, "X$ ", &makeTempExt("X  "));
    try std.testing.expectEqualSlices(u8, "$  ", &makeTempExt("   "));
}

test "substituteStream handles {n}, {n,default}, empty args, literals, and large files" {
    const p = try parseDoTail("PARAM ONE.TXT \"\" \"hello world\"");
    const src = "TYPE {1}\r\nUSER {2}\r\n{3,VER}\r\n{4,DEFVAL}\r\n{{1}}\r\n{bad}\r\n{1";
    var r = SliceReader{ .data = src };
    var w = BufWriter{};
    try substituteStream(&r, &w, p.args[0..p.arg_count], "A:PARAM.DO$");
    try std.testing.expectEqualStrings(
        "TYPE ONE.TXT\r\nUSER \r\nhello world\r\nDEFVAL\r\n{ONE.TXT}\r\n{bad}\r\n{1\r\nDELETE A:PARAM.DO$\r\n",
        w.slice(),
    );

    // Multi-record (> 1024 byte) substitution without trailing CRLF
    var big_src: [1200]u8 = undefined;
    var fill_pos: usize = 0;
    while (fill_pos + 11 <= big_src.len) : (fill_pos += 11) {
        @memcpy(big_src[fill_pos .. fill_pos + 11], "ECHO {1}!\r\n");
    }
    var r2 = SliceReader{ .data = big_src[0..fill_pos] };
    var w2 = BufWriter{};
    const one_arg = [_][]const u8{"OK"};
    try substituteStream(&r2, &w2, &one_arg, "0A:BIG.DO$");
    try std.testing.expect(std.mem.endsWith(u8, w2.slice(), "\r\nDELETE 0A:BIG.DO$\r\n"));
    try std.testing.expect(w2.len > 1000);
}

test "tempDrive and formatDeleteSpec place .DO$ on source drive with <user><DRV>:<name>" {
    const p_b = try parseDoTail("B:BX ONE.TXT");
    const src_drv = tempDrive(p_b.fcb[0], 0); // current drive is A: (0), source is B: (1)
    try std.testing.expectEqual(@as(u8, 1), src_drv);

    var tmp_name11: [11]u8 = undefined;
    @memcpy(tmp_name11[0..8], p_b.fcb[1..9]);
    const tmp_ext = makeTempExt(p_b.fcb[9..12]);
    @memcpy(tmp_name11[8..11], &tmp_ext);

    var spec_buf: [20]u8 = undefined;
    const del_spec = formatDeleteSpec(0, src_drv, &tmp_name11, &spec_buf);
    try std.testing.expectEqualStrings("0B:BX.DO$", del_spec);

    var r = SliceReader{ .data = "TYPE {1}" };
    var w = BufWriter{};
    try substituteStream(&r, &w, p_b.args[0..p_b.arg_count], del_spec);
    try std.testing.expectEqualStrings("TYPE ONE.TXT\r\nDELETE 0B:BX.DO$\r\n", w.slice());

    // Default drive falls back to current drive and formats non-zero user prefix.
    const p_cur = try parseDoTail("PARAM ONE.TXT");
    try std.testing.expectEqual(@as(u8, 2), tempDrive(p_cur.fcb[0], 2));
    var spec_buf2: [20]u8 = undefined;
    try std.testing.expectEqualStrings("3C:PARAM.DO$", formatDeleteSpec(3, 2, "PARAM   DO$", &spec_buf2));
}
