//! YMODEM batch: CRC-16, block 0 name and length, optional 1K data.
//! Block 0 follows Chuck Forsberg's public YMODEM note and MJW YM.COM.

const tdos = @import("libtdos");
const disk = @import("disk.zig");
const modem = @import("modem.zig");
const xmodem = @import("xmodem.zig");

const io = tdos.io;
const sys = tdos.sys;

const SOH: u8 = 0x01;
const STX: u8 = 0x02;
const EOT: u8 = 0x04;
const ACK: u8 = 0x06;
const NAK: u8 = 0x15;
const CAN: u8 = 0x18;
const CRCCHR: u8 = 'C';
const SUB: u8 = 0x1A;

pub var quiet: bool = false;
pub var view: bool = false;
pub var use_1k: bool = false;
pub var bakfile: bool = false;

fn waitTicks() u16 {
    const sec: u16 = if (xmodem.rtime_sec == 0) 1 else xmodem.rtime_sec;
    return sec * 50;
}

fn crc16(data: []const u8) u16 {
    var crc: u16 = 0;
    for (data) |b| {
        crc ^= @as(u16, b) << 8;
        var i: u8 = 0;
        while (i < 8) : (i += 1) {
            if (crc & 0x8000 != 0) crc = (crc << 1) ^ 0x1021 else crc <<= 1;
        }
    }
    return crc;
}

fn abortPair() void {
    modem.write(CAN);
    modem.write(CAN);
    modem.write(CAN);
}

fn lower(ch: u8) u8 {
    return if (ch >= 'A' and ch <= 'Z') ch + 32 else ch;
}

fn upper(ch: u8) u8 {
    return if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
}

fn sendBlock(block: u8, rec: []const u8, one_k: bool) bool {
    var tries: u8 = 0;
    while (tries < 10) : (tries += 1) {
        modem.write(if (one_k) STX else SOH);
        modem.write(block);
        modem.write(~block);
        for (rec) |b| modem.write(b);
        const c = crc16(rec);
        modem.write(@truncate(c >> 8));
        modem.write(@truncate(c));
        const reply = modem.waitChar(waitTicks() * 3) orelse continue;
        if (reply == ACK) return true;
        if (reply == CAN) return false;
    }
    io.writeLine("\r\nToo many errors");
    abortPair();
    return false;
}

fn recvPayload(len: usize, rec: []u8) bool {
    var i: usize = 0;
    while (i < len) : (i += 1) {
        rec[i] = modem.waitChar(waitTicks()) orelse return false;
    }
    const hi = modem.waitChar(waitTicks()) orelse return false;
    const lo = modem.waitChar(waitTicks()) orelse return false;
    const got = (@as(u16, hi) << 8) | lo;
    return got == crc16(rec[0..len]);
}

fn waitCrcStart() bool {
    var tries: u8 = 0;
    while (tries < 40) : (tries += 1) {
        const ch = modem.waitChar(waitTicks() * 3) orelse {
            if (modem.consoleCtrlC()) {
                abortPair();
                return false;
            }
            continue;
        };
        if (ch == CRCCHR) return true;
        if (ch == CAN) return false;
    }
    io.writeLine("No start from receiver");
    return false;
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

fn fillBlock0(name: []const u8, size: u32, rec: *[128]u8) void {
    @memset(rec, 0);
    var n: usize = 0;
    for (name) |ch| {
        if (n >= 100) break;
        rec[n] = lower(ch);
        n += 1;
    }
    rec[n] = 0;
    n += 1;
    putDec(rec, &n, size);
}

fn parseBlock0(rec: *const [128]u8, name_out: *[16]u8) struct { name: []const u8, size: ?u32 } {
    var i: usize = 0;
    while (i < 128 and rec[i] != 0) i += 1;
    const raw = rec[0..i];
    var start: usize = 0;
    var k: usize = 0;
    while (k < raw.len) : (k += 1) {
        if (raw[k] == '/' or raw[k] == '\\' or raw[k] == ':') start = k + 1;
    }
    var n: usize = 0;
    k = start;
    while (k < raw.len and n < 12) : (k += 1) {
        name_out[n] = upper(raw[k]);
        n += 1;
    }
    var size: ?u32 = null;
    if (i + 1 < 128) {
        var p = i + 1;
        var v: u32 = 0;
        var digits: u8 = 0;
        while (p < 128 and rec[p] >= '0' and rec[p] <= '9') : (p += 1) {
            v = v *% 10 +% (rec[p] - '0');
            digits += 1;
        }
        if (digits != 0) size = v;
    }
    return .{ .name = name_out[0..n], .size = size };
}

fn sendOne(spec: []const u8) bool {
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
    if (!waitCrcStart()) return false;

    var hdr: [128]u8 = undefined;
    fillBlock0(disk.leaf(spec), size, &hdr);
    if (!sendBlock(0, &hdr, false)) return false;
    if (!waitCrcStart()) return false;

    var block: u8 = 1;
    var sent: u32 = 0;
    while (sent < size) {
        if (modem.consoleCtrlC()) {
            abortPair();
            return false;
        }
        const remain = size - sent;
        const one_k = use_1k and remain > 128;
        const len: usize = if (one_k) 1024 else 128;
        var rec: [1024]u8 = undefined;
        @memset(rec[0..len], SUB);
        var n: usize = 0;
        while (n < len) : (n += 1) {
            rec[n] = disk.readByte(&file) orelse break;
        }
        if (!sendBlock(block, rec[0..len], one_k)) return false;
        sent += @intCast(len);
        block +%= 1;
        if (block == 0) block = 1;
        if (!quiet) io.writeStr(".");
    }

    var t: u8 = 0;
    while (t < 10) : (t += 1) {
        modem.write(EOT);
        const ack = modem.waitChar(waitTicks() * 2) orelse continue;
        if (ack == ACK) {
            if (!quiet) io.writeLine("\r\nSent");
            return true;
        }
        if (ack == CAN) return false;
    }
    io.writeLine("No ACK on EOT");
    return false;
}

pub fn sendBatch(spec: []const u8) bool {
    const Ctx = struct {
        ok: bool = true,
        fn one(self: *@This(), name: []const u8) bool {
            self.ok = sendOne(name) and self.ok;
            return self.ok;
        }
    };
    var ctx = Ctx{};
    disk.forEach(if (spec.len == 0) "*.*" else spec, &ctx, Ctx.one);
    if (!waitCrcStart()) return false;
    var empty: [128]u8 = @splat(0);
    if (!sendBlock(0, &empty, false)) return false;
    return ctx.ok;
}

fn recvBlock0(rec: *[128]u8) bool {
    var tries: u8 = 0;
    while (tries < 20) : (tries += 1) {
        if (modem.consoleCtrlC()) {
            abortPair();
            return false;
        }
        modem.write(CRCCHR);
        const ch = modem.waitChar(waitTicks()) orelse continue;
        if (ch == CAN) return false;
        if (ch != SOH) continue;
        const b = modem.waitChar(waitTicks()) orelse continue;
        const nb = modem.waitChar(waitTicks()) orelse continue;
        if (b != 0 or nb != 0xFF or !recvPayload(128, rec)) {
            modem.write(NAK);
            continue;
        }
        return true;
    }
    io.writeLine("Receive timeout");
    abortPair();
    return false;
}

fn collideName(spec: []const u8, out: *[16]u8) []const u8 {
    if (!disk.exists(spec)) return spec;
    if (bakfile) {
        disk.makeBak(spec);
        return spec;
    }
    var stem: [8]u8 = @splat(' ');
    var ext: [3]u8 = @splat(' ');
    var i: usize = 0;
    var n: usize = 0;
    while (i < spec.len and spec[i] != '.' and n < 8) : (i += 1) {
        stem[n] = spec[i];
        n += 1;
    }
    if (i < spec.len and spec[i] == '.') {
        i += 1;
        n = 0;
        while (i < spec.len and n < 3) : (i += 1) {
            ext[n] = spec[i];
            n += 1;
        }
    }
    const trials = [_][3]u8{ .{ '$', 'J', ' ' }, .{ ext[0], '$', ' ' }, .{ ext[0], ext[1], '$' } };
    for (trials) |t| {
        var cand: [16]u8 = undefined;
        var c: usize = 0;
        var s: usize = 0;
        while (s < 8 and stem[s] != ' ') : (s += 1) {
            cand[c] = stem[s];
            c += 1;
        }
        cand[c] = '.';
        c += 1;
        cand[c] = t[0];
        c += 1;
        if (t[1] != ' ') {
            cand[c] = t[1];
            c += 1;
        }
        if (t[2] != ' ') {
            cand[c] = t[2];
            c += 1;
        }
        if (!disk.exists(cand[0..c]) and disk.rename(spec, cand[0..c])) return spec;
    }
    var d: usize = 0;
    var s2: usize = 0;
    while (s2 < 8 and stem[s2] != ' ') : (s2 += 1) {
        out[d] = stem[s2];
        d += 1;
    }
    const dol = ".$$$";
    @memcpy(out[d .. d + 4], dol);
    return out[0 .. d + 4];
}

fn recvOne(name: []const u8, size: ?u32) bool {
    var alt: [16]u8 = undefined;
    const dest = collideName(name, &alt);
    if (bakfile) disk.makeBak(dest);
    var file: disk.File = .{};
    if (!disk.create(dest, &file)) {
        io.writeLine("Can't create file");
        abortPair();
        return false;
    }
    if (!quiet) io.writeFmt("Receiving {s}\r\n", .{dest});
    modem.write(ACK);
    modem.write(CRCCHR);

    var block: u8 = 1;
    var written: u32 = 0;
    var tries: u8 = 0;
    var rec1k: [1024]u8 = undefined;
    while (tries < 20) {
        if (modem.consoleCtrlC()) {
            abortPair();
            disk.close(&file);
            _ = disk.delete(dest);
            return false;
        }
        const ch = modem.waitChar(waitTicks() * 3) orelse {
            tries += 1;
            modem.write(NAK);
            continue;
        };
        if (ch == CAN) {
            disk.close(&file);
            _ = disk.delete(dest);
            return false;
        }
        if (ch == EOT) {
            modem.write(NAK);
            const e2 = modem.waitChar(waitTicks() * 2) orelse {
                modem.write(ACK);
                disk.close(&file);
                if (!quiet) io.writeLine("\r\nReceived");
                return true;
            };
            if (e2 == EOT) modem.write(ACK) else modem.write(ACK);
            disk.close(&file);
            if (!quiet) io.writeLine("\r\nReceived");
            return true;
        }
        const one_k = ch == STX;
        if (ch != SOH and !one_k) {
            modem.write(NAK);
            continue;
        }
        tries = 0;
        const b = modem.waitChar(waitTicks()) orelse {
            modem.write(NAK);
            continue;
        };
        const nb = modem.waitChar(waitTicks()) orelse {
            modem.write(NAK);
            continue;
        };
        const len: usize = if (one_k) 1024 else 128;
        if ((b != block) or (nb != ~block) or !recvPayload(len, rec1k[0..len])) {
            modem.write(NAK);
            continue;
        }
        var keep: usize = len;
        if (size) |lim| {
            if (written >= lim) keep = 0 else if (written + len > lim) keep = @intCast(lim - written);
        }
        var off: usize = 0;
        while (off < keep) : (off += 1) {
            if (!disk.writeByte(&file, rec1k[off])) {
                io.writeLine("Disk full");
                abortPair();
                disk.close(&file);
                return false;
            }
        }
        written += @intCast(keep);
        modem.write(ACK);
        block +%= 1;
        if (block == 0) block = 1;
        if (!quiet) io.writeStr(".");
        if (view) {
            var v: usize = 0;
            while (v < keep) : (v += 1) {
                const c = rec1k[v];
                if (c >= 32 and c < 127) sys.cWrite(c);
            }
        }
    }
    io.writeLine("Receive timeout");
    abortPair();
    disk.close(&file);
    _ = disk.delete(dest);
    return false;
}

pub fn recvBatch() bool {
    var rec: [128]u8 = undefined;
    var name_buf: [16]u8 = undefined;
    while (true) {
        if (!recvBlock0(&rec)) return false;
        const parsed = parseBlock0(&rec, &name_buf);
        if (parsed.name.len == 0) {
            modem.write(ACK);
            if (!quiet) io.writeLine("YMODEM session ended");
            return true;
        }
        if (!recvOne(parsed.name, parsed.size)) return false;
    }
}
