//! `VIEW [d:][path/]file`: shows a PNG picture on a terminal that knows kitty's graphics
//! protocol (https://sw.kovidgoyal.net/kitty/graphics-protocol/).
//!
//! The program decodes the file and sends pixels, so the kernel only passes codes on. A
//! picture that is larger than the terminal is made smaller here, which also saves output.

const std = @import("std");
const tdos = @import("libtdos");
const Png = @import("view/png.zig").Png;
const io = tdos.io;
const sys = tdos.sys;

/// Is there an answer to the first question, in front of the answer to the last one
/// (every terminal has that)? In between: the size of a character, and of the text area.
const QUESTION = "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\\x1b[16t\x1b[14t\x1b[c";
/// In ticks (1/50 s): for the first answers, and then for those of a second terminal.
const ANSWER_TICKS = 150;
const MORE_TICKS = 10;

/// Bytes of pixels in one piece: 4096 as base64, the most that the protocol allows.
const PIECE = 3072;

const Size = struct { w: u32, h: u32 };

/// What the terminals say. The first answer of each kind counts: with `tdattach -n 1`
/// there are two terminals.
const Answers = struct {
    pictures: bool = false,
    cell: ?Size = null,
    area: ?Size = null,
    done: bool = false,

    text: [64]u8 = undefined,
    len: usize = 0,
    state: enum { text, esc, csi, string, string_esc } = .text,

    fn add(a: *Answers, ch: u8) void {
        switch (a.state) {
            .text => if (ch == 0x1B) {
                a.state = .esc;
            },
            .esc => {
                a.len = 0;
                a.state = switch (ch) {
                    '[' => .csi,
                    '_' => .string,
                    0x1B => .esc,
                    else => .text,
                };
            },
            .csi => if (ch >= 0x40) {
                a.state = .text;
                a.control(ch);
            } else a.keep(ch),
            .string => if (ch == 0x1B) {
                a.state = .string_esc;
            } else a.keep(ch),
            .string_esc => {
                a.state = .text;
                const s = a.text[0..a.len];
                if (ch == '\\' and std.mem.startsWith(u8, s, "Gi=31") and std.mem.endsWith(u8, s, ";OK")) a.pictures = true;
            },
        }
    }

    fn keep(a: *Answers, ch: u8) void {
        if (a.len == a.text.len) return;
        a.text[a.len] = ch;
        a.len += 1;
    }

    fn control(a: *Answers, last: u8) void {
        const s = a.text[0..a.len];
        if (last == 'c' and s.len > 0 and s[0] == '?') a.done = true;
        if (last != 't') return;
        var parts = std.mem.splitScalar(u8, s, ';');
        const kind = parts.next() orelse return;
        const h = std.fmt.parseInt(u16, parts.next() orelse return, 10) catch return;
        const w = std.fmt.parseInt(u16, parts.next() orelse return, 10) catch return;
        if (w == 0 or h == 0) return;
        const size: Size = .{ .w = w, .h = h };
        if (std.mem.eql(u8, kind, "6") and a.cell == null) a.cell = size;
        if (std.mem.eql(u8, kind, "4") and a.area == null) a.area = size;
    }
};

fn ask() Answers {
    var a: Answers = .{};
    sys.writeStr(QUESTION);
    var left: u32 = ANSWER_TICKS;
    while (left > 0) {
        // A key typed ahead gets lost here, as an answer can begin with it.
        const ch = sys.cRawIo(0xFF);
        if (ch == 0) {
            _ = sys.pDelay(1);
            left -= 1;
            continue;
        }
        a.add(ch);
        if (a.done) left = MORE_TICKS;
    }
    return a;
}

/// The size to show `p` at: its own, or what fits above the line for the prompt.
fn fit(p: Size, a: *const Answers, cols: u32, rows: u32) Size {
    const cell: Size = a.cell orelse if (a.area) |t| .{ .w = t.w / cols, .h = t.h / rows } else .{ .w = 8, .h = 16 };
    const w: u64 = @max(1, @as(u64, cell.w) * cols);
    const h: u64 = @max(1, @as(u64, cell.h) * @max(1, rows - 1));
    if (p.w <= w and p.h <= h) return p;
    if (p.w * h > p.h * w) return .{ .w = @intCast(w), .h = @intCast(@max(1, p.h * w / p.w)) };
    return .{ .w = @intCast(@max(1, p.w * h / p.h)), .h = @intCast(h) };
}

/// Sends pixels as the pieces of one picture.
const Sender = struct {
    size: Size,
    alpha: bool,
    left: u64,
    begun: bool = false,
    buf: [PIECE]u8 = undefined,
    len: usize = 0,

    fn init(size: Size, alpha: bool) Sender {
        return .{ .size = size, .alpha = alpha, .left = @as(u64, size.w) * size.h * @as(u64, if (alpha) 4 else 3) };
    }

    fn row(s: *Sender, rgba: []const u8) void {
        const n: usize = if (s.alpha) 4 else 3;
        var at: usize = 0;
        while (at < rgba.len) : (at += 4) s.add(rgba[at..][0..n]);
    }

    fn add(s: *Sender, bytes: []const u8) void {
        @memcpy(s.buf[s.len..][0..bytes.len], bytes);
        s.len += bytes.len;
        s.left -= bytes.len;
        if (s.len == PIECE or s.left == 0) s.send();
    }

    fn send(s: *Sender) void {
        // Written as a whole: nothing waits between its start and its end.
        // C-9 ends at the `$`, which no piece has.
        var out: [80 + PIECE / 3 * 4]u8 = undefined;
        const more = @intFromBool(s.left > 0);
        const head = if (s.begun)
            std.fmt.bufPrint(&out, "\x1b_Gm={d};", .{more}) catch unreachable
        else
            std.fmt.bufPrint(&out, "\x1b_Ga=T,q=2,f={d},s={d},v={d},m={d};", .{
                @as(u8, if (s.alpha) 32 else 24), s.size.w, s.size.h, more,
            }) catch unreachable;
        const data = std.base64.standard.Encoder.encode(out[head.len..], s.buf[0..s.len]);
        const n = head.len + data.len;
        out[n..][0..3].* = "\x1b\\$".*;
        _ = sys.cWriteStr(&out);
        s.begun = true;
        s.len = 0;
    }

    /// The terminal waits for all of it, also if the file ends before that.
    fn fill(s: *Sender) void {
        if (s.begun) while (s.left > 0) s.add(&.{0});
    }
};

/// Makes a picture smaller: each pixel is the average of those that it stands for.
const Shrinker = struct {
    from: Size,
    to: Size,
    sums: [][5]u64,
    out: []u8,
    y: u32 = 0,
    out_y: u32 = 0,

    fn init(gpa: std.mem.Allocator, from: Size, to: Size) !Shrinker {
        const s: Shrinker = .{ .from = from, .to = to, .sums = try gpa.alloc([5]u64, to.w), .out = try gpa.alloc(u8, to.w * 4) };
        @memset(s.sums, @splat(0));
        return s;
    }

    /// Returns a row of the smaller picture when it is complete.
    fn add(s: *Shrinker, rgba: []const u8) ?[]const u8 {
        var out_x: u32 = 0;
        var end = s.from.w / s.to.w;
        for (0..s.from.w) |x| {
            if (x == end) {
                out_x += 1;
                end = @intCast(@as(u64, out_x + 1) * s.from.w / s.to.w);
            }
            const p = rgba[x * 4 ..][0..4];
            const sum = &s.sums[out_x];
            // What can't be seen has no colour.
            for (sum[0..3], p[0..3]) |*c, v| c.* += @as(u32, v) * p[3];
            sum[3] += p[3];
            sum[4] += 1;
        }
        s.y += 1;
        if (s.y != @as(u64, s.out_y + 1) * s.from.h / s.to.h) return null;
        s.out_y += 1;
        for (s.sums, 0..) |sum, i| {
            const o = s.out[i * 4 ..][0..4];
            for (o[0..3], sum[0..3]) |*c, v| c.* = @intCast(if (sum[3] == 0) 0 else (v + sum[3] / 2) / sum[3]);
            o[3] = @intCast((sum[3] + sum[4] / 2) / sum[4]);
        }
        @memset(s.sums, @splat(0));
        return s.out;
    }
};

/// The file as a stream.
const File = struct {
    fcb: [36]u8,
    left: u32,
    record: [128]u8 = undefined,
    /// Of `record`, not given away yet.
    rest: []const u8 = "",
    reader: std.Io.Reader,

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const f: *File = @alignCast(@fieldParentPtr("reader", r));
        if (f.rest.len == 0) {
            if (f.left == 0) return error.EndOfStream;
            _ = sys.fDmaOff(&f.record);
            if (sys.fReadSeq(&f.fcb) != 0) return error.ReadFailed;
            f.rest = f.record[0..@min(f.left, f.record.len)];
            f.left -= @intCast(f.rest.len);
        }
        const n = try w.write(limit.sliceConst(f.rest));
        f.rest = f.rest[n..];
        return n;
    }
};

fn say(text: []const u8) usize {
    io.screenLine(text);
    return 1;
}

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const usage = "Usage: VIEW [d:][path/]file";
    const parsed = tdos.prompt.parseArgs(tdos.args.readTail(&tail_buf), 1, .{}) catch return say(usage);
    if (parsed.count != 1) return say(usage);
    const sp = tdos.path.splitDirAndLeaf(parsed.positional[0]) catch |err| return say(switch (err) {
        error.InvalidDrive => "Invalid drive",
        else => "Invalid filename",
    });
    const name = tdos.path.parseFcb(sp.leaf) catch return say("Invalid filename");
    if (!name.has_name or name.has_wild) return say("Invalid filename");
    const drive = sp.drive orelse sys.drvGet();
    if (sp.dir_path.len == 0) return view(drive, name.fcb);

    const caps = tdos.fs_cap.probeDrive(drive);
    if (!caps.has_fatdir or (sys.fUserNum(0xFF) != 0 and caps.kind != .fat)) return say("No directories on this drive");
    var cwd: [124]u8 = @splat(0);
    const before = tdos.tdos.SavedCwd.capture(drive, &cwd);
    defer _ = tdos.tdos.fatdirChdir(drive, before);
    if (tdos.tdos.fatdirChdir(drive, sp.dir_path) != 0) return say("Directory not found");
    return view(drive, name.fcb);
}

fn view(drive: u8, name: [36]u8) usize {
    var buf: [512]u8 = undefined;
    var file: File = .{
        .fcb = name,
        .left = 0,
        .reader = .{ .vtable = &.{ .stream = File.stream }, .buffer = &buf, .seek = 0, .end = 0 },
    };
    file.fcb[0] = drive + 1;
    file.fcb[32] = 1; // its length too
    if (sys.tdosOpenLen(&file.fcb) != 0) return say("File not found");
    defer _ = sys.fClose(&file.fcb);
    file.left = std.mem.readInt(u32, file.fcb[32..36], .little);
    file.fcb[12] = 0;
    file.fcb[14] = 0;
    file.fcb[32..36].* = @splat(0);

    var heap: std.heap.FixedBufferAllocator = .init(tdos.tdos.tpaHeapSlice());
    show(&file.reader, heap.allocator()) catch |err| return say(switch (err) {
        error.NotPng => "Not a PNG picture",
        error.Damaged => "The picture is damaged",
        error.TooLarge => "The picture is too large",
        error.OutOfMemory => "Not enough memory",
        error.NoPictures => "This terminal can't show pictures",
    });
    return 0;
}

var png: Png = undefined;

fn show(file: *std.Io.Reader, gpa: std.mem.Allocator) !void {
    try png.init(file, gpa);
    const answers = ask();
    if (!answers.pictures) return error.NoPictures;
    var status: tdos.tdos.ConCtlStatus = .{};
    _ = tdos.tdos.conctlGetStatus(&status);
    const size: Size = .{ .w = png.width, .h = png.height };
    const shown = fit(size, &answers, @max(1, status.cols), @max(1, status.rows));
    var shrinker: ?Shrinker = if (shown.w == size.w and shown.h == size.h) null else try .init(gpa, size, shown);
    var sender: Sender = .init(shown, png.alpha);
    defer {
        sender.fill();
        if (sender.begun) io.writeStr("\r\n");
    }
    while (try png.next()) |row| {
        if (shrinker) |*s| {
            if (s.add(row)) |small| sender.row(small);
        } else sender.row(row);
    }
}

test {
    _ = @import("view/png.zig");
}

test "the answers of terminals" {
    const Case = struct { []const u8, bool, ?Size, bool };
    for ([_]Case{
        .{ "\x1b[?1;2c", false, null, true },
        .{ "\x1b_Gi=31;OK\x1b\\\x1b[6;32;16t\x1b[4;768;1280t\x1b[?62;4c", true, .{ .w = 16, .h = 32 }, true },
        .{ "\x1b_Gi=31;EINVAL:no\x1b\\\x1b[?62c", false, null, true },
        .{ "x\x1b[?1;2c\x1b_Gi=31;OK\x1b\\\x1b[6;20;10t\x1b[6;32;16t", true, .{ .w = 10, .h = 20 }, true },
        .{ "\x1b_Gi=31;OK", false, null, false },
    }) |case| {
        var a: Answers = .{};
        for (case[0]) |ch| a.add(ch);
        try std.testing.expectEqual(case[1], a.pictures);
        try std.testing.expectEqual(case[2], a.cell);
        try std.testing.expectEqual(case[3], a.done);
    }
}

test "a picture is made to fit" {
    const a: Answers = .{ .cell = .{ .w = 10, .h = 20 } };
    try std.testing.expectEqual(Size{ .w = 800, .h = 460 }, fit(.{ .w = 800, .h = 460 }, &a, 80, 24));
    try std.testing.expectEqual(Size{ .w = 800, .h = 400 }, fit(.{ .w = 1600, .h = 800 }, &a, 80, 24));
    try std.testing.expectEqual(Size{ .w = 230, .h = 460 }, fit(.{ .w = 1000, .h = 2000 }, &a, 80, 24));
    try std.testing.expectEqual(Size{ .w = 1, .h = 460 }, fit(.{ .w = 1, .h = 32768 }, &a, 80, 24));
    try std.testing.expectEqual(Size{ .w = 640, .h = 1 }, fit(.{ .w = 32768, .h = 1 }, &.{}, 80, 24));
}

test "a pixel is the average of those that it stands for" {
    const gpa = std.testing.allocator;
    var s: Shrinker = try .init(gpa, .{ .w = 5, .h = 3 }, .{ .w = 2, .h = 1 });
    defer gpa.free(s.sums);
    defer gpa.free(s.out);
    const row = [_]u8{ 10, 0, 0, 255, 20, 0, 0, 255, 90, 90, 90, 0, 0, 0, 30, 255, 0, 0, 0, 0 };
    try std.testing.expectEqual(null, s.add(&row));
    try std.testing.expectEqual(null, s.add(&row));
    try std.testing.expectEqualSlices(u8, &.{ 15, 0, 0, 255, 0, 0, 30, 85 }, s.add(&row).?);
}
