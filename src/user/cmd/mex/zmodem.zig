//! ZMODEM send and receive: hex and binary headers, CRC-16/CRC-32,
//! ZDLE encoding. Protocol from Chuck Forsberg's public ZMODEM note.

const tdos = @import("libtdos");
const disk = @import("disk.zig");
const modem = @import("modem.zig");
const xmodem = @import("xmodem.zig");

const io = tdos.io;
const sys = tdos.sys;

const ZPAD: u8 = '*';
const ZDLE: u8 = 0x18;
const ZBIN: u8 = 'A';
const ZHEX: u8 = 'B';
const ZBIN32: u8 = 'C';
const ZDLEE: u8 = 0x58;

const ZCRCE: u8 = 'h';
const ZCRCG: u8 = 'i';
const ZCRCQ: u8 = 'j';
const ZCRCW: u8 = 'k';

const ZRQINIT: u8 = 0;
const ZRINIT: u8 = 1;
const ZSINIT: u8 = 2;
const ZACK: u8 = 3;
const ZFILE: u8 = 4;
const ZSKIP: u8 = 5;
const ZNAK: u8 = 6;
const ZABORT: u8 = 7;
const ZFIN: u8 = 8;
const ZRPOS: u8 = 9;
const ZDATA: u8 = 10;
const ZEOF: u8 = 11;
const ZCHALLENGE: u8 = 14;
const ZCAN: u8 = 16;

const CANFDX: u8 = 1;
const CANOVIO: u8 = 2;
const CANFC32: u8 = 0x20;
const ZCBIN: u8 = 1;

pub var quiet: bool = false;
pub var view: bool = false;
pub var bakfile: bool = false;

var last_crc32: bool = false;

const Hdr = struct {
    typ: u8 = 0,
    /// Wire order after the type byte: F3 F2 F1 F0 or P0 P1 P2 P3.
    b: [4]u8 = @splat(0),
};

fn waitTicks() u16 {
    const sec: u16 = if (xmodem.rtime_sec == 0) 1 else xmodem.rtime_sec;
    return sec * 50;
}

fn crc16Byte(crc: u16, b: u8) u16 {
    var c = crc ^ (@as(u16, b) << 8);
    var i: u8 = 0;
    while (i < 8) : (i += 1) {
        if (c & 0x8000 != 0) c = (c << 1) ^ 0x1021 else c <<= 1;
    }
    return c;
}

fn crc16(data: []const u8) u16 {
    var crc: u16 = 0;
    for (data) |b| crc = crc16Byte(crc, b);
    return crc;
}

fn crc32Byte(crc: u32, b: u8) u32 {
    var c = crc ^ b;
    var i: u8 = 0;
    while (i < 8) : (i += 1) {
        c = (c >> 1) ^ (if (c & 1 != 0) @as(u32, 0xEDB8_8320) else 0);
    }
    return c;
}

fn crc32(data: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (data) |b| crc = crc32Byte(crc, b);
    return ~crc;
}

fn mustEscape(ch: u8) bool {
    return ch == ZDLE or ch == 0x10 or ch == 0x90 or ch == 0x11 or ch == 0x91 or ch == 0x13 or ch == 0x93;
}

fn writeEsc(ch: u8) void {
    if (mustEscape(ch)) {
        modem.write(ZDLE);
        modem.write(ch ^ 0x40);
    } else modem.write(ch);
}

fn cancel() void {
    var i: u8 = 0;
    while (i < 8) : (i += 1) modem.write(ZDLE);
    i = 0;
    while (i < 8) : (i += 1) modem.write(0x08);
}

fn flagsHdr(typ: u8, f0: u8, f1: u8, f2: u8, f3: u8) Hdr {
    return .{ .typ = typ, .b = .{ f3, f2, f1, f0 } };
}

fn posHdr(typ: u8, pos: u32) Hdr {
    return .{
        .typ = typ,
        .b = .{
            @truncate(pos),
            @truncate(pos >> 8),
            @truncate(pos >> 16),
            @truncate(pos >> 24),
        },
    };
}

fn hdrPos(h: Hdr) u32 {
    return @as(u32, h.b[0]) | (@as(u32, h.b[1]) << 8) | (@as(u32, h.b[2]) << 16) | (@as(u32, h.b[3]) << 24);
}

fn hdrInfo(h: Hdr, out: *[5]u8) void {
    out[0] = h.typ;
    out[1] = h.b[0];
    out[2] = h.b[1];
    out[3] = h.b[2];
    out[4] = h.b[3];
}

fn hexDigit(v: u8) u8 {
    return if (v < 10) '0' + v else 'a' + (v - 10);
}

fn fromHex(ch: u8) ?u8 {
    const c = ch & 0x7F;
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    return null;
}

fn sendHex(h: Hdr, xon: bool) void {
    var info: [5]u8 = undefined;
    hdrInfo(h, &info);
    const c = crc16(&info);
    modem.write(ZPAD);
    modem.write(ZPAD);
    modem.write(ZDLE);
    modem.write(ZHEX);
    for (info) |b| {
        modem.write(hexDigit(b >> 4));
        modem.write(hexDigit(b & 15));
    }
    modem.write(hexDigit(@truncate(c >> 12)));
    modem.write(hexDigit(@truncate((c >> 8) & 15)));
    modem.write(hexDigit(@truncate((c >> 4) & 15)));
    modem.write(hexDigit(@truncate(c & 15)));
    modem.write('\r');
    modem.write('\n');
    if (xon) modem.write(0x11);
}

fn sendBin(h: Hdr, crc32_on: bool) void {
    var info: [5]u8 = undefined;
    hdrInfo(h, &info);
    modem.write(ZPAD);
    modem.write(ZDLE);
    modem.write(if (crc32_on) ZBIN32 else ZBIN);
    for (info) |b| writeEsc(b);
    if (crc32_on) {
        const c = crc32(&info);
        writeEsc(@truncate(c));
        writeEsc(@truncate(c >> 8));
        writeEsc(@truncate(c >> 16));
        writeEsc(@truncate(c >> 24));
    } else {
        const c = crc16(&info);
        writeEsc(@truncate(c >> 8));
        writeEsc(@truncate(c));
    }
}

fn readRaw(ticks: u16) ?u8 {
    return modem.waitChar(ticks);
}

fn readEscaped(ticks: u16) ?u8 {
    const ch = readRaw(ticks) orelse return null;
    if (ch != ZDLE) return ch;
    const n = readRaw(ticks) orelse return null;
    if (n == ZDLEE) return ZDLE;
    if ((n & 0x60) == 0x40) return n ^ 0x40;
    return n;
}

fn getHdr(ticks: u16) ?Hdr {
    var waited: u16 = 0;
    // Characters that go by are no waiting.
    while (waited < ticks) {
        if (modem.ended()) {
            cancel();
            return null;
        }
        const ch = modem.read() orelse {
            waited += 1;
            _ = sys.pDelay(1);
            continue;
        };
        if (ch != ZPAD and ch != ZDLE) continue;
        var lead = ch;
        if (lead == ZPAD) {
            lead = readRaw(waitTicks()) orelse continue;
            if (lead == ZPAD) lead = readRaw(waitTicks()) orelse continue;
        }
        if (lead != ZDLE) continue;
        var kind = readRaw(waitTicks()) orelse continue;
        // Five CAN, which is the same character, end a session.
        var cans: u8 = 1;
        while (kind == ZDLE) {
            cans += 1;
            if (cans == 5) return .{ .typ = ZCAN };
            kind = readRaw(waitTicks()) orelse break;
        }
        var h = Hdr{};
        if (kind == ZHEX) {
            var raw: [7]u8 = undefined;
            var i: usize = 0;
            var bad = false;
            while (i < 7) : (i += 1) {
                const hi_c = readRaw(waitTicks()) orelse {
                    bad = true;
                    break;
                };
                const lo_c = readRaw(waitTicks()) orelse {
                    bad = true;
                    break;
                };
                const hi = fromHex(hi_c) orelse {
                    bad = true;
                    break;
                };
                const lo = fromHex(lo_c) orelse {
                    bad = true;
                    break;
                };
                raw[i] = (hi << 4) | lo;
            }
            if (bad) continue;
            const got = (@as(u16, raw[5]) << 8) | raw[6];
            if (got != crc16(raw[0..5])) continue;
            h.typ = raw[0];
            h.b = raw[1..5].*;
            last_crc32 = false;
            _ = readRaw(2);
            _ = readRaw(2);
            return h;
        }
        if (kind == ZBIN or kind == ZBIN32) {
            var raw: [5]u8 = undefined;
            var i: usize = 0;
            var bad = false;
            while (i < 5) : (i += 1) {
                raw[i] = readEscaped(waitTicks()) orelse {
                    bad = true;
                    break;
                };
            }
            if (bad) continue;
            if (kind == ZBIN32) {
                var cb: [4]u8 = undefined;
                i = 0;
                while (i < 4) : (i += 1) {
                    cb[i] = readEscaped(waitTicks()) orelse {
                        bad = true;
                        break;
                    };
                }
                if (bad) continue;
                const got = @as(u32, cb[0]) | (@as(u32, cb[1]) << 8) | (@as(u32, cb[2]) << 16) | (@as(u32, cb[3]) << 24);
                if (got != crc32(&raw)) continue;
                last_crc32 = true;
            } else {
                const hi = readEscaped(waitTicks()) orelse continue;
                const lo = readEscaped(waitTicks()) orelse continue;
                const got = (@as(u16, hi) << 8) | lo;
                if (got != crc16(&raw)) continue;
                last_crc32 = false;
            }
            h.typ = raw[0];
            h.b = raw[1..5].*;
            return h;
        }
    }
    return null;
}

fn sendData(data: []const u8, frameend: u8, crc32_on: bool) void {
    var crc16v: u16 = 0;
    var crc32v: u32 = 0xFFFF_FFFF;
    for (data) |b| {
        writeEsc(b);
        crc16v = crc16Byte(crc16v, b);
        crc32v = crc32Byte(crc32v, b);
    }
    modem.write(ZDLE);
    modem.write(frameend);
    crc16v = crc16Byte(crc16v, frameend);
    crc32v = crc32Byte(crc32v, frameend);
    if (crc32_on) {
        const c = ~crc32v;
        writeEsc(@truncate(c));
        writeEsc(@truncate(c >> 8));
        writeEsc(@truncate(c >> 16));
        writeEsc(@truncate(c >> 24));
    } else {
        writeEsc(@truncate(crc16v >> 8));
        writeEsc(@truncate(crc16v));
    }
}

fn recvData(out: []u8, crc32_on: bool) ?struct { n: usize, end: u8 } {
    var n: usize = 0;
    var crc16v: u16 = 0;
    var crc32v: u32 = 0xFFFF_FFFF;
    while (n <= out.len) {
        const ch = readRaw(waitTicks()) orelse return null;
        if (ch != ZDLE) {
            if (n >= out.len) return null;
            out[n] = ch;
            n += 1;
            crc16v = crc16Byte(crc16v, ch);
            crc32v = crc32Byte(crc32v, ch);
            continue;
        }
        const nch = readRaw(waitTicks()) orelse return null;
        if (nch == ZDLE) return null; // the other end gives up
        if (nch == ZCRCE or nch == ZCRCG or nch == ZCRCQ or nch == ZCRCW) {
            crc16v = crc16Byte(crc16v, nch);
            crc32v = crc32Byte(crc32v, nch);
            if (crc32_on) {
                var cb: [4]u8 = undefined;
                var i: usize = 0;
                while (i < 4) : (i += 1) cb[i] = readEscaped(waitTicks()) orelse return null;
                const got = @as(u32, cb[0]) | (@as(u32, cb[1]) << 8) | (@as(u32, cb[2]) << 16) | (@as(u32, cb[3]) << 24);
                if (got != ~crc32v) return null;
            } else {
                const hi = readEscaped(waitTicks()) orelse return null;
                const lo = readEscaped(waitTicks()) orelse return null;
                if (((@as(u16, hi) << 8) | lo) != crc16v) return null;
            }
            return .{ .n = n, .end = nch };
        }
        const val: u8 = if (nch == ZDLEE) ZDLE else if ((nch & 0x60) == 0x40) nch ^ 0x40 else nch;
        if (n >= out.len) return null;
        out[n] = val;
        n += 1;
        crc16v = crc16Byte(crc16v, val);
        crc32v = crc32Byte(crc32v, val);
    }
    return null;
}

fn putDec(buf: []u8, n: *usize, value: u32) void {
    var tmp: [10]u8 = undefined;
    var v = value;
    var t: usize = 0;
    if (v == 0) {
        if (n.* < buf.len) {
            buf[n.*] = '0';
            n.* += 1;
        }
        return;
    }
    while (v > 0) : (v /= 10) {
        tmp[t] = @truncate((v % 10) + '0');
        t += 1;
    }
    while (t > 0) {
        t -= 1;
        if (n.* < buf.len) {
            buf[n.*] = tmp[t];
            n.* += 1;
        }
    }
}

fn fillInfo(name: []const u8, size: u32, buf: *[128]u8) usize {
    var n: usize = 0;
    for (name) |ch| {
        if (n >= 80) break;
        buf[n] = ch;
        n += 1;
    }
    buf[n] = 0;
    n += 1;
    putDec(buf, &n, size);
    buf[n] = 0;
    n += 1;
    return n;
}

fn parseInfo(data: []const u8, name_out: *[16]u8) struct { name: []const u8, size: ?u32 } {
    var i: usize = 0;
    while (i < data.len and data[i] != 0) i += 1;
    const raw = data[0..i];
    var start: usize = 0;
    var k: usize = 0;
    while (k < raw.len) : (k += 1) {
        if (raw[k] == '/' or raw[k] == '\\' or raw[k] == ':') start = k + 1;
    }
    var n: usize = 0;
    k = start;
    while (k < raw.len and n < 12) : (k += 1) {
        const ch = raw[k];
        name_out[n] = if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
        n += 1;
    }
    var size: ?u32 = null;
    if (i + 1 < data.len) {
        var p = i + 1;
        var v: u32 = 0;
        var digits: u8 = 0;
        while (p < data.len and data[p] >= '0' and data[p] <= '9') : (p += 1) {
            v = v *% 10 +% (data[p] - '0');
            digits += 1;
        }
        if (digits != 0) size = v;
    }
    return .{ .name = name_out[0..n], .size = size };
}

fn seekFile(file: *disk.File, spec: []const u8, pos: u32) bool {
    disk.close(file);
    if (!disk.openRead(spec, file)) return false;
    var left = pos;
    while (left > 0) : (left -= 1) {
        _ = disk.readByte(file) orelse return false;
    }
    return true;
}

fn sendRest(file: *disk.File, size: u32, sent_in: u32, crc32_on: bool) ?u32 {
    var sent = sent_in;
    var pkt: [1024]u8 = undefined;
    while (sent < size) {
        if (modem.ended()) {
            cancel();
            return null;
        }
        if (modem.read()) |ch| {
            modem.unread(ch);
            if (ch == ZPAD or ch == ZDLE) {
                const hdr = getHdr(waitTicks() *| 4) orelse continue;
                if (hdr.typ == ZRPOS) return hdrPos(hdr);
                if (hdr.typ == ZFIN or hdr.typ == ZCAN or hdr.typ == ZABORT) return null;
            } else {
                _ = modem.read();
            }
        }
        var n: usize = 0;
        const want: usize = if (size - sent > 1024) 1024 else @intCast(size - sent);
        while (n < want) : (n += 1) {
            pkt[n] = disk.readByte(file) orelse break;
        }
        if (n == 0) { // shorter than it was
            cancel();
            return null;
        }
        sent += @intCast(n);
        sendData(pkt[0..n], if (sent >= size) ZCRCE else ZCRCG, crc32_on);
        if (!quiet) io.writeStr(".");
    }
    return sent;
}

fn sendFile(spec: []const u8, crc32_on: bool) bool {
    var file: disk.File = .{};
    if (!disk.openRead(spec, &file)) {
        if (!quiet) io.writeFmt("Skip {s}\r\n", .{spec});
        return true;
    }
    const size = disk.byteSize(&file);
    disk.close(&file);
    if (!disk.openRead(spec, &file)) return false;
    defer disk.close(&file);
    if (!quiet) io.writeFmt("Sending {s} ({d})\r\n", .{ spec, size });

    var info: [128]u8 = undefined;
    const info_len = fillInfo(disk.leaf(spec), size, &info);
    var tries: u8 = 0;
    var offset: u32 = 0;
    while (tries < 10 and !modem.ended()) : (tries += 1) {
        sendBin(flagsHdr(ZFILE, ZCBIN, 0, 0, 0), crc32_on);
        sendData(info[0..info_len], ZCRCW, crc32_on);
        const reply = replyPast(ZRINIT) orelse continue;
        if (reply.typ == ZSKIP) return true;
        if (reply.typ == ZRPOS) {
            offset = hdrPos(reply);
            break;
        }
        if (reply.typ == ZNAK or reply.typ == ZRQINIT) continue;
        if (reply.typ == ZFIN or reply.typ == ZCAN or reply.typ == ZABORT) return false;
    } else {
        io.writeLine("No ZRPOS");
        return false;
    }

    while (true) {
        if (offset < size) {
            if (!seekFile(&file, spec, offset)) {
                cancel();
                return false;
            }
            sendBin(posHdr(ZDATA, offset), crc32_on);
            offset = sendRest(&file, size, offset, crc32_on) orelse return false;
            if (offset < size) continue;
        }
        tries = 0;
        while (tries < 10 and !modem.ended()) : (tries += 1) {
            sendHex(posHdr(ZEOF, size), true);
            const reply = getHdr(waitTicks() *| 20) orelse continue;
            if (reply.typ == ZRINIT) {
                if (!quiet) io.writeLine("\r\nSent");
                return true;
            }
            if (reply.typ == ZRPOS) {
                offset = hdrPos(reply);
                break;
            }
            if (reply.typ == ZFIN or reply.typ == ZCAN) return false;
        } else return false;
    }
}

/// The next header after those of the type `stale`. A receiver sends ZRINIT when it
/// starts and again for our ZRQINIT: an answer to each of them would double all that follows.
fn replyPast(stale: u8) ?Hdr {
    var ticks = waitTicks() *| 20;
    while (getHdr(ticks)) |h| {
        if (h.typ != stale) return h;
        ticks = waitTicks() *| 2;
    }
    return null;
}

pub fn sendBatch(spec: []const u8) bool {
    const one = [_][]const u8{spec};
    return sendNamed(&one);
}

pub fn sendNamed(specs: []const []const u8) bool {
    modem.writeStr("rz\r");
    var tries: u8 = 0;
    var crc32_on = false;
    while (tries < 12 and !modem.ended()) : (tries += 1) {
        sendHex(flagsHdr(ZRQINIT, 0, 0, 0, 0), true);
        const h = getHdr(waitTicks() *| 10) orelse continue;
        if (h.typ == ZRINIT) {
            crc32_on = (h.b[3] & CANFC32) != 0;
            break;
        }
        if (h.typ == ZCHALLENGE) {
            sendHex(.{ .typ = ZACK, .b = h.b }, false);
        }
        if (h.typ == ZCAN or h.typ == ZABORT) return false;
    } else {
        io.writeLine("No ZRINIT");
        return false;
    }

    const Ctx = struct {
        ok: bool = true,
        crc32_on: bool = false,
        fn one(self: *@This(), name: []const u8) bool {
            self.ok = sendFile(name, self.crc32_on) and self.ok;
            return self.ok;
        }
    };
    var ctx = Ctx{ .crc32_on = crc32_on };
    for (specs) |spec| {
        disk.forEach(if (spec.len == 0) "*.*" else spec, &ctx, Ctx.one);
        if (!ctx.ok) {
            cancel();
            return false;
        }
    }

    tries = 0;
    while (tries < 10 and !modem.ended()) : (tries += 1) {
        sendHex(flagsHdr(ZFIN, 0, 0, 0, 0), false);
        const h = replyPast(ZRINIT) orelse continue;
        if (h.typ == ZFIN) {
            modem.write('O');
            modem.write('O');
            return true;
        }
        if (h.typ == ZCAN) break;
    }
    return true;
}

fn recvZrinit() void {
    sendHex(flagsHdr(ZRINIT, CANFDX | CANOVIO | CANFC32, 0, 0, 0), true);
}

/// As long as the longest subpacket there is (`sz -8`).
var packet: [8192]u8 = undefined;

pub fn recvBatch() bool {
    recvZrinit();
    var idle: u8 = 0;
    while (true) {
        const h = getHdr(waitTicks() *| 20) orelse {
            idle += 1;
            if (modem.ended()) return false;
            if (idle >= 8) {
                io.writeLine("Receive timeout");
                return false;
            }
            recvZrinit();
            continue;
        };
        idle = 0;
        if (h.typ == ZRQINIT) {
            recvZrinit();
            continue;
        }
        if (h.typ == ZFIN) {
            sendHex(flagsHdr(ZFIN, 0, 0, 0, 0), false);
            _ = modem.waitChar(waitTicks());
            _ = modem.waitChar(waitTicks());
            if (!quiet) io.writeLine("ZMODEM session ended");
            return true;
        }
        if (h.typ == ZSINIT) {
            var attn: [32]u8 = undefined;
            _ = recvData(&attn, last_crc32);
            sendHex(posHdr(ZACK, 0), false);
            continue;
        }
        if (h.typ == ZCAN) return false;
        if (h.typ != ZFILE) continue;
        var info: [1024]u8 = undefined;
        const got = recvData(&info, last_crc32) orelse {
            sendHex(flagsHdr(ZNAK, 0, 0, 0, 0), true);
            continue;
        };
        var name_buf: [16]u8 = undefined;
        const parsed = parseInfo(info[0..got.n], &name_buf);
        if (parsed.name.len == 0) {
            sendHex(flagsHdr(ZSKIP, 0, 0, 0, 0), true);
            continue;
        }
        if (!disk.replace and disk.exists(parsed.name)) {
            disk.left_out += 1;
            sendHex(flagsHdr(ZSKIP, 0, 0, 0, 0), true);
            continue;
        }
        var file: disk.File = .{};
        if (!disk.createTemp(parsed.name, &file)) {
            io.writeFmt("Can't create {s}\r\n", .{parsed.name});
            sendHex(flagsHdr(ZSKIP, 0, 0, 0, 0), true);
            continue;
        }
        if (!quiet) io.writeFmt("Receiving {s}\r\n", .{parsed.name});
        if (!recvOne(&file)) {
            disk.discardTemp(parsed.name, &file);
            cancel();
            return false;
        }
        if (disk.keepTemp(parsed.name, parsed.name, &file, bakfile) and !quiet) io.writeLine("\r\nReceived");
        recvZrinit();
    }
}

/// The data of one file, up to its ZEOF.
fn recvOne(file: *disk.File) bool {
    var written: u32 = 0;
    var errors: u8 = 0;
    sendHex(posHdr(ZRPOS, 0), true);
    while (errors < 15 and !modem.ended()) {
        const h = getHdr(waitTicks() *| 10) orelse {
            errors += 1;
            sendHex(posHdr(ZRPOS, written), true);
            continue;
        };
        switch (h.typ) {
            ZDATA => {
                // Data that is on its way after an error goes on at another place.
                if (hdrPos(h) != written) {
                    errors += 1;
                    sendHex(posHdr(ZRPOS, written), true);
                    continue;
                }
                while (true) {
                    const sub = recvData(&packet, last_crc32) orelse {
                        errors += 1;
                        sendHex(posHdr(ZRPOS, written), true);
                        break;
                    };
                    errors = 0;
                    for (packet[0..sub.n]) |c| {
                        if (!disk.writeByte(file, c)) {
                            io.writeLine("Disk full");
                            return false;
                        }
                        if (view and c >= 32 and c < 127) sys.cWrite(c);
                    }
                    written += @intCast(sub.n);
                    if (!quiet) io.writeStr(".");
                    if (sub.end == ZCRCW or sub.end == ZCRCQ) sendHex(posHdr(ZACK, written), false);
                    if (sub.end == ZCRCW or sub.end == ZCRCE) break; // a header follows
                }
            },
            // At another place, it is one from before an error.
            ZEOF => if (hdrPos(h) == written) return true,
            // The sender has not seen our ZRPOS.
            ZFILE => {
                errors += 1;
                _ = recvData(&packet, last_crc32);
                sendHex(posHdr(ZRPOS, written), true);
            },
            ZFIN, ZCAN, ZABORT => return false,
            else => {},
        }
    }
    if (!modem.ended()) io.writeLine("\r\nReceive timeout");
    return false;
}
