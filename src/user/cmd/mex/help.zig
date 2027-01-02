//! MEX.HLP random-access help, as in MEX+ 1.65.

const tdos = @import("libtdos");
const disk = @import("disk.zig");

const io = tdos.io;
const sys = tdos.sys;

const Topic = struct {
    name: [11]u8,
    start: u16,
    nrec: u16,
};

fn topicName(entry: *const [32]u8) []const u8 {
    var end: usize = 11;
    while (end > 0 and entry[end] == ' ') end -= 1;
    return entry[1 .. 1 + end];
}

fn eqlName(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        const ua = if (ca >= 'a' and ca <= 'z') ca - 32 else ca;
        const ub = if (cb >= 'a' and cb <= 'z') cb - 32 else cb;
        if (ua != ub) return false;
    }
    return true;
}

fn readRecord(file: *disk.File, rec: u16, buf: *[128]u8) bool {
    // Sequential only: rewind and skip. Help files are small enough.
    file.fcb[12] = 0;
    file.fcb[14] = 0;
    file.fcb[32] = 0;
    file.rec = 0;
    file.rec_len = 0;
    file.eof = false;
    var i: u16 = 0;
    while (i <= rec) : (i += 1) {
        if (!disk.readRecord(file, buf)) return false;
    }
    return true;
}

fn loadIndex(file: *disk.File, topics: []Topic) usize {
    var rec: u16 = 0;
    var n: usize = 0;
    var buf: [128]u8 = undefined;
    while (n < topics.len) {
        if (!readRecord(file, rec, &buf)) break;
        var slot: usize = 0;
        while (slot < 128) : (slot += 32) {
            const e = buf[slot..][0..32];
            if (e[0] == 0xFF) return n;
            const name = topicName(e);
            if (name.len == 0) continue;
            var t: Topic = .{ .name = @splat(' '), .start = 0, .nrec = 0 };
            @memcpy(t.name[0..@min(name.len, 11)], name[0..@min(name.len, 11)]);
            t.start = @as(u16, e[12]) | (@as(u16, e[13]) << 8);
            t.nrec = @as(u16, e[14]) | (@as(u16, e[15]) << 8);
            topics[n] = t;
            n += 1;
            if (n >= topics.len) return n;
        }
        rec += 1;
        if (rec > 40) break;
    }
    return n;
}

fn openHelp(file: *disk.File) bool {
    if (disk.openRead("MEX.HLP", file)) return true;
    if (disk.openRead("HELP.MEX", file)) return true;
    io.writeLine("Help file not found (MEX.HLP)");
    return false;
}

pub fn listTopics() void {
    var file: disk.File = .{};
    if (!openHelp(&file)) return;
    defer disk.close(&file);
    var topics: [128]Topic = undefined;
    const n = loadIndex(&file, &topics);
    io.writeLine("Use HELP ? for a list of help topics.");
    var i: usize = 0;
    var col: usize = 0;
    while (i < n) : (i += 1) {
        const name = blk: {
            var end: usize = 11;
            while (end > 0 and topics[i].name[end - 1] == ' ') end -= 1;
            break :blk topics[i].name[0..end];
        };
        io.writeFmt("{s: <12}", .{name});
        col += 1;
        if (col == 6) {
            io.writeStr("\r\n");
            col = 0;
        }
    }
    if (col != 0) io.writeStr("\r\n");
}

pub fn show(topic: []const u8) void {
    if (topic.len == 0 or (topic.len == 1 and topic[0] == '?')) {
        listTopics();
        return;
    }
    var file: disk.File = .{};
    if (!openHelp(&file)) return;
    defer disk.close(&file);
    var topics: [128]Topic = undefined;
    const n = loadIndex(&file, &topics);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var end: usize = 11;
        while (end > 0 and topics[i].name[end - 1] == ' ') end -= 1;
        if (!eqlName(topics[i].name[0..end], topic)) continue;
        var rec: u16 = 0;
        var buf: [128]u8 = undefined;
        while (rec < topics[i].nrec) : (rec += 1) {
            if (!readRecord(&file, topics[i].start + rec, &buf)) break;
            for (buf) |ch| {
                if (ch == 0x1A) return;
                if (ch == '%') {
                    io.writeStr("\r\n[ANY KEY]\r\n");
                    _ = sys.cRawIo(0xFD);
                    continue;
                }
                if (ch == '\n') io.writeStr("\r\n") else if (ch != '\r') sys.cWrite(ch);
            }
        }
        return;
    }
    io.writeLine("Help topic not found");
}
