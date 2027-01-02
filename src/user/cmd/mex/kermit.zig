//! Classic Kermit send and receive, as MEX KS/KR/KGET/KPUT use.

const std = @import("std");
const tdos = @import("libtdos");
const disk = @import("disk.zig");
const modem = @import("modem.zig");
const xmodem = @import("xmodem.zig");

const io = tdos.io;

const SOH: u8 = 0x01;
const MAXPACK: u8 = 80;
const CTRL_QUOTE: u8 = '#';
const HIGH_QUOTE: u8 = '&';

pub var quiet: bool = false;

fn tochar(x: u8) u8 {
    return x + 32;
}
fn unchar(x: u8) u8 {
    return x -% 32;
}
fn ctl(x: u8) u8 {
    return x ^ 64;
}

fn waitTicks() u16 {
    const sec: u16 = if (xmodem.rtime_sec == 0) 1 else xmodem.rtime_sec;
    return sec * 50;
}

/// What the other end said in its parameters, and what the two agreed on.
var max_len: u8 = MAXPACK;
var pad_count: u8 = 0;
var pad_char: u8 = 0;
var end_char: u8 = '\r';
var their_quote: u8 = CTRL_QUOTE;
/// The prefix for characters over 127. 0: they go as they are.
var high_quote: u8 = 0;

const Packet = struct {
    seq: u8 = 0,
    typ: u8 = 0,
    data: [96]u8 = @splat(0),
    len: u8 = 0,
};

fn checksum(bytes: []const u8) u8 {
    var s: u16 = 0;
    for (bytes) |b| s +%= b;
    return @truncate((s + ((s >> 6) & 3)) & 0x3F);
}

fn sendPacket(seq: u8, typ: u8, data_in: []const u8) void {
    const data = data_in[0..@min(data_in.len, 91)];
    var raw: [96]u8 = undefined;
    raw[0] = tochar(@intCast(data.len + 3));
    raw[1] = tochar(seq & 63);
    raw[2] = typ;
    @memcpy(raw[3..][0..data.len], data);
    const n = 3 + data.len;
    for (0..pad_count) |_| modem.write(pad_char);
    modem.write(SOH);
    modem.writeStr(raw[0..n]);
    modem.write(tochar(checksum(raw[0..n])));
    modem.write(end_char);
}

const Got = enum { packet, bad, nothing };

fn recvPacket(pkt: *Packet) Got {
    // What comes before the mark doesn't count.
    for (0..4096) |_| {
        if ((modem.waitChar(waitTicks() *| 4) orelse return .nothing) == SOH) break;
    } else return .nothing;
    var raw: [96]u8 = undefined;
    raw[0] = modem.waitChar(waitTicks()) orelse return .bad;
    const len = unchar(raw[0]);
    if (len < 3 or len > 94) return .bad;
    for (raw[1 .. len + 1]) |*c| c.* = modem.waitChar(waitTicks()) orelse return .bad;
    if (unchar(raw[len]) != checksum(raw[0..len])) return .bad;
    pkt.seq = unchar(raw[1]);
    pkt.typ = raw[2];
    pkt.len = len - 3;
    @memcpy(pkt.data[0..pkt.len], raw[3..len]);
    return .packet;
}

fn ack(seq: u8) void {
    sendPacket(seq, 'Y', "");
}

/// Sends a packet until it is answered. The answer is in `pkt`.
fn exchange(seq: u8, typ: u8, data: []const u8, pkt: *Packet) bool {
    var tries: u8 = 0;
    while (tries < 10 and !modem.ended()) : (tries += 1) {
        sendPacket(seq, typ, data);
        while (recvPacket(pkt) == .packet) {
            switch (pkt.typ) {
                'Y' => if (pkt.seq == seq) return true, // or else an old one
                // NAK for the next packet is ACK for this one.
                'N' => if (pkt.seq == (seq + 1) & 63 and typ != 'S') return true else if (pkt.seq == seq) break,
                'E' => {
                    sayError(pkt);
                    return false;
                },
                else => break,
            }
        }
    }
    return false;
}

fn sayError(pkt: *const Packet) void {
    io.writeFmt("\r\nThe other Kermit says: {s}\r\n", .{pkt.data[0..pkt.len]});
}

fn quoteChar(ch: u8) bool {
    return (ch >= 33 and ch <= 62) or (ch >= 96 and ch <= 126);
}

fn isCtl(low: u8) bool {
    return low < 32 or low == 127;
}

fn encode(src: []const u8, dst: []u8) usize {
    var n: usize = 0;
    for (src) |c| {
        var ch = c;
        if (high_quote != 0 and ch > 127) {
            dst[n] = high_quote;
            n += 1;
            ch &= 0x7F;
        }
        const low = ch & 0x7F;
        const quoted = low == CTRL_QUOTE or (high_quote != 0 and low == high_quote);
        if (quoted or isCtl(low)) {
            dst[n] = CTRL_QUOTE;
            n += 1;
            if (!quoted) ch = ctl(ch);
        }
        dst[n] = ch;
        n += 1;
    }
    return n;
}

fn decode(src: []const u8, dst: []u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        var high: u8 = 0;
        if (high_quote != 0 and src[i] == high_quote) {
            high = 0x80;
            i += 1;
            if (i == src.len) break;
        }
        var ch = src[i];
        if (ch == their_quote) {
            i += 1;
            if (i == src.len) break;
            ch = src[i];
            const low = ch & 0x7F;
            if (low >= 63 and low <= 95) ch = ctl(ch);
        }
        dst[n] = ch | high;
        n += 1;
    }
    return n;
}

fn resetParams() void {
    max_len = MAXPACK;
    pad_count = 0;
    pad_char = 0;
    end_char = '\r';
    their_quote = CTRL_QUOTE;
    high_quote = 0;
}

/// Our parameters. `high` is the field about characters over 127.
fn params(high: u8) [8]u8 {
    return .{ tochar(MAXPACK), tochar(5), tochar(0), ctl(0), tochar('\r'), CTRL_QUOTE, high, '1' };
}

/// Takes the parameters of the other end. Returns its field about characters over 127.
fn takeParams(data: []const u8) u8 {
    resetParams();
    if (data.len > 0 and data[0] > 32) max_len = @max(20, @min(unchar(data[0]), 94));
    if (data.len > 2 and data[2] > 32) pad_count = unchar(data[2]);
    if (data.len > 3) pad_char = ctl(data[3]);
    if (data.len > 4 and data[4] > 32) end_char = unchar(data[4]);
    if (data.len > 5 and quoteChar(data[5])) their_quote = data[5];
    return if (data.len > 6) data[6] else 'N';
}

/// Answers the parameters in an S packet.
fn answerParams(pkt: *const Packet) void {
    const field = takeParams(pkt.data[0..pkt.len]);
    high_quote = if (field == 'Y') HIGH_QUOTE else if (quoteChar(field)) field else 0;
    sendPacket(pkt.seq, 'Y', &params(if (high_quote != 0) high_quote else 'N'));
}

fn sendInit() bool {
    resetParams();
    var pkt: Packet = .{};
    if (!exchange(0, 'S', &params(HIGH_QUOTE), &pkt)) return false;
    const field = takeParams(pkt.data[0..pkt.len]);
    if (field == 'Y' or field == HIGH_QUOTE) high_quote = HIGH_QUOTE;
    return true;
}

fn next(seq: *u8) u8 {
    seq.* = (seq.* + 1) & 63;
    return seq.*;
}

fn sendFileOne(spec: []const u8, seq: *u8) bool {
    var file: disk.File = .{};
    if (!disk.openRead(spec, &file)) {
        io.writeFmt("File {s} not found\r\n", .{spec});
        return false;
    }
    defer disk.close(&file);
    if (!quiet) io.writeFmt("Kermit send {s}\r\n", .{spec});

    var name_buf: [16]u8 = undefined;
    const name = disk.leaf(spec);
    const nlen = @min(name.len, name_buf.len);
    for (name[0..nlen], 0..) |ch, i| name_buf[i] = if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
    var pkt: Packet = .{};
    var enc: [96]u8 = undefined;
    if (!exchange(next(seq), 'F', enc[0..encode(name_buf[0..nlen], &enc)], &pkt)) return false;

    // At worst each character becomes three.
    var raw: [30]u8 = undefined;
    const chunk = @min(raw.len, (max_len - 3) / 3);
    while (true) {
        var n: usize = 0;
        while (n < chunk) : (n += 1) raw[n] = disk.readByte(&file) orelse break;
        if (n == 0) break;
        if (!exchange(next(seq), 'D', enc[0..encode(raw[0..n], &enc)], &pkt)) return false;
        if (!quiet) io.writeStr(".");
    }
    if (!exchange(next(seq), 'Z', "", &pkt)) return false;
    if (!quiet) io.writeLine("\r\nSent");
    return true;
}

pub fn sendFiles(spec: []const u8) bool {
    if (!sendInit()) {
        io.writeLine("No Kermit start");
        return false;
    }
    const Ctx = struct {
        seq: u8 = 0,
        ok: bool = true,
        fn one(self: *@This(), name: []const u8) bool {
            self.ok = sendFileOne(name, &self.seq);
            return self.ok;
        }
    };
    var ctx = Ctx{};
    if (disk.parse(spec) != null) _ = ctx.one(spec) else disk.forEach(spec, &ctx, Ctx.one);
    var pkt: Packet = .{};
    if (!ctx.ok) {
        sendPacket(next(&ctx.seq), 'E', "MEX stopped");
        return false;
    }
    return exchange(next(&ctx.seq), 'B', "", &pkt);
}

pub fn recvFiles(opt_name: []const u8) bool {
    resetParams();
    var file: disk.File = .{};
    var open = false;
    var name_buf: [80]u8 = undefined;
    var name: []const u8 = "";
    var first = true;
    // The number of the packet that comes now. The one before it can come again.
    var want: u8 = 0;
    var started = false;
    var errors: u8 = 0;
    defer if (open) disk.discardTemp(name, &file);
    while (errors < 20 and !modem.ended()) {
        var pkt: Packet = .{};
        if (recvPacket(&pkt) != .packet) {
            errors += 1;
            if (!modem.ended()) sendPacket(want, 'N', "");
            continue;
        }
        if (pkt.typ == 'E') {
            sayError(&pkt);
            return false;
        }
        if (pkt.typ == 'S' and (!started or pkt.seq == (want -% 1) & 63)) {
            answerParams(&pkt);
            want = (pkt.seq + 1) & 63;
            started = true;
            continue;
        }
        if (!started) {
            errors += 1;
            continue;
        }
        if (pkt.seq != want) {
            errors += 1;
            if (pkt.seq == (want -% 1) & 63) ack(pkt.seq) else sendPacket(want, 'N', "");
            continue;
        }
        errors = 0;
        switch (pkt.typ) {
            'F' => {
                if (open) disk.discardTemp(name, &file);
                open = false;
                var theirs: [96]u8 = undefined;
                var src: []const u8 = theirs[0..decode(pkt.data[0..pkt.len], &theirs)];
                if (std.mem.lastIndexOfAny(u8, src, "/\\:")) |i| src = src[i + 1 ..];
                if (first and opt_name.len != 0) src = opt_name;
                first = false;
                const n = @min(src.len, name_buf.len);
                @memcpy(name_buf[0..n], src[0..n]);
                name = name_buf[0..n];
                if (!disk.createTemp(name, &file)) {
                    io.writeFmt("Can't create {s}\r\n", .{name});
                    sendPacket(pkt.seq, 'E', "cannot create");
                    return false;
                }
                open = true;
                if (!quiet) io.writeFmt("Kermit receive {s}\r\n", .{name});
            },
            'D' => {
                var raw: [96]u8 = undefined;
                const n = decode(pkt.data[0..pkt.len], &raw);
                if (open) for (raw[0..n]) |ch| {
                    if (!disk.writeByte(&file, ch)) {
                        io.writeLine("Disk full");
                        sendPacket(pkt.seq, 'E', "disk full");
                        return false;
                    }
                };
                if (!quiet) io.writeStr(".");
            },
            'Z' => if (open) {
                open = false;
                // With D in it, the sender has given up the file.
                if (pkt.len != 0 and pkt.data[0] == 'D') {
                    disk.discardTemp(name, &file);
                } else if (!disk.keepTemp(name, name, &file, xmodem.bakfile)) {
                    sendPacket(pkt.seq, 'E', "cannot replace");
                    return false;
                } else if (!quiet) io.writeLine("\r\nReceived");
            },
            'B' => {
                ack(pkt.seq);
                return true;
            },
            else => {},
        }
        ack(pkt.seq);
        want = (want + 1) & 63;
    }
    if (!started) io.writeLine("No Kermit start");
    sendPacket(want, 'E', "MEX stopped");
    return false;
}

pub fn getRemote(spec: []const u8) bool {
    resetParams();
    sendPacket(0, 'R', spec);
    return recvFiles("");
}

pub fn serverCmd(generic: u8, data: []const u8) bool {
    resetParams();
    var buf: [80]u8 = undefined;
    buf[0] = generic;
    const n = @min(data.len, buf.len - 1);
    @memcpy(buf[1..][0..n], data[0..n]);
    var pkt: Packet = .{};
    return exchange(0, 'G', buf[0 .. 1 + n], &pkt);
}
