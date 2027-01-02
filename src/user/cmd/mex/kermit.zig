//! Classic Kermit send and receive, as MEX KS/KR/KGET/KPUT use.

const tdos = @import("libtdos");
const disk = @import("disk.zig");
const modem = @import("modem.zig");
const xmodem = @import("xmodem.zig");

const io = tdos.io;

const SOH: u8 = 0x01;
const MAXPACK: u8 = 80;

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

fn sendPacket(seq: u8, typ: u8, data: []const u8) void {
    var raw: [96]u8 = undefined;
    var n: usize = 0;
    raw[n] = tochar(@intCast(data.len + 3));
    n += 1;
    raw[n] = tochar(seq);
    n += 1;
    raw[n] = typ;
    n += 1;
    for (data) |b| {
        raw[n] = b;
        n += 1;
    }
    const chk = checksum(raw[0..n]);
    modem.write(SOH);
    for (raw[0..n]) |b| modem.write(b);
    modem.write(tochar(chk));
}

fn recvPacket(pkt: *Packet) bool {
    var tries: u8 = 0;
    while (tries < 12) : (tries += 1) {
        const mark = modem.waitChar(waitTicks() * 4) orelse continue;
        if (mark != SOH) continue;
        const len_c = modem.waitChar(waitTicks()) orelse continue;
        const len = unchar(len_c);
        if (len < 3 or len > 94) continue;
        var raw: [96]u8 = undefined;
        raw[0] = len_c;
        var i: u8 = 1;
        var bad = false;
        while (i <= len) : (i += 1) {
            raw[i] = modem.waitChar(waitTicks()) orelse {
                bad = true;
                break;
            };
        }
        if (bad) continue;
        const chk = unchar(raw[len]);
        if (chk != checksum(raw[0..len])) continue;
        pkt.seq = unchar(raw[1]);
        pkt.typ = raw[2];
        const dlen = len - 3;
        pkt.len = dlen;
        if (dlen > 0) @memcpy(pkt.data[0..dlen], raw[3 .. 3 + dlen]);
        return true;
    }
    return false;
}

fn ack(seq: u8) void {
    sendPacket(seq, 'Y', "");
}

fn encode(src: []const u8, dst: []u8) usize {
    var n: usize = 0;
    for (src) |ch| {
        if (n + 3 >= dst.len) break;
        if (ch < 32 or ch == 127) {
            dst[n] = '#';
            n += 1;
            dst[n] = ctl(ch);
            n += 1;
        } else if (ch == '#' or ch == '&') {
            dst[n] = '#';
            n += 1;
            dst[n] = ch;
            n += 1;
        } else if (ch > 127) {
            dst[n] = '&';
            n += 1;
            const low = ch & 0x7F;
            if (low < 32 or low == 127) {
                dst[n] = '#';
                n += 1;
                dst[n] = ctl(low);
                n += 1;
            } else if (low == '#' or low == '&') {
                dst[n] = '#';
                n += 1;
                dst[n] = low;
                n += 1;
            } else {
                dst[n] = low;
                n += 1;
            }
        } else {
            dst[n] = ch;
            n += 1;
        }
    }
    return n;
}

fn decode(src: []const u8, dst: []u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len and n < dst.len) {
        var ch = src[i];
        i += 1;
        var hibit = false;
        if (ch == '&') {
            hibit = true;
            if (i >= src.len) break;
            ch = src[i];
            i += 1;
        }
        if (ch == '#') {
            if (i >= src.len) break;
            ch = src[i];
            i += 1;
            if (ch != '#' and ch != '&') ch = ctl(ch);
        }
        if (hibit) ch |= 0x80;
        dst[n] = ch;
        n += 1;
    }
    return n;
}

fn sendInit() bool {
    const data = [_]u8{ tochar(MAXPACK), tochar(5), tochar(0), 0, tochar(13), '#', 'N', '1' };
    const seq: u8 = 0;
    var tries: u8 = 0;
    while (tries < 10) : (tries += 1) {
        sendPacket(seq, 'S', &data);
        var pkt: Packet = .{};
        if (!recvPacket(&pkt)) continue;
        if (pkt.typ == 'Y' and pkt.seq == seq) return true;
        if (pkt.typ == 'E') return false;
    }
    return false;
}

fn sendFileOne(spec: []const u8, seq_in: *u8) bool {
    var file: disk.File = .{};
    if (!disk.openRead(spec, &file)) {
        io.writeFmt("File {s} not found\r\n", .{spec});
        return false;
    }
    defer disk.close(&file);
    if (!quiet) io.writeFmt("Kermit send {s}\r\n", .{spec});

    var name_buf: [16]u8 = undefined;
    var nlen: usize = 0;
    for (disk.leaf(spec)) |ch| {
        if (nlen < name_buf.len) {
            name_buf[nlen] = if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
            nlen += 1;
        }
    }
    seq_in.* +%= 1;
    seq_in.* &= 63;
    var tries: u8 = 0;
    while (tries < 10) : (tries += 1) {
        sendPacket(seq_in.*, 'F', name_buf[0..nlen]);
        var pkt: Packet = .{};
        if (recvPacket(&pkt) and pkt.typ == 'Y' and pkt.seq == seq_in.*) break;
    } else return false;

    var raw: [24]u8 = undefined;
    while (true) {
        if (modem.consoleCtrlC()) return false;
        var n: usize = 0;
        while (n < raw.len) : (n += 1) {
            raw[n] = disk.readByte(&file) orelse break;
        }
        if (n == 0) break;
        var enc: [96]u8 = undefined;
        const elen = encode(raw[0..n], &enc);
        seq_in.* +%= 1;
        seq_in.* &= 63;
        tries = 0;
        while (tries < 10) : (tries += 1) {
            sendPacket(seq_in.*, 'D', enc[0..elen]);
            var pkt: Packet = .{};
            if (recvPacket(&pkt) and pkt.typ == 'Y' and pkt.seq == seq_in.*) break;
        } else return false;
        if (!quiet) io.writeStr(".");
        if (n < raw.len) break;
    }

    seq_in.* +%= 1;
    seq_in.* &= 63;
    tries = 0;
    while (tries < 10) : (tries += 1) {
        sendPacket(seq_in.*, 'Z', "");
        var pkt: Packet = .{};
        if (recvPacket(&pkt) and pkt.typ == 'Y' and pkt.seq == seq_in.*) {
            if (!quiet) io.writeLine("\r\nSent");
            return true;
        }
    }
    return false;
}

pub fn sendFiles(spec: []const u8) bool {
    if (!sendInit()) {
        io.writeLine("No Kermit start");
        return false;
    }
    var seq: u8 = 0;
    var ok = true;
    if (disk.parse(spec) != null and stdNoWild(spec)) {
        ok = sendFileOne(spec, &seq);
    } else {
        const Ctx = struct {
            seq: *u8,
            ok: bool = true,
            fn one(self: *@This(), name: []const u8) bool {
                self.ok = sendFileOne(name, self.seq) and self.ok;
                return self.ok;
            }
        };
        var ctx = Ctx{ .seq = &seq };
        disk.forEach(spec, &ctx, Ctx.one);
        ok = ctx.ok;
    }
    seq +%= 1;
    seq &= 63;
    var tries: u8 = 0;
    while (tries < 10) : (tries += 1) {
        sendPacket(seq, 'B', "");
        var pkt: Packet = .{};
        if (recvPacket(&pkt) and pkt.typ == 'Y') break;
    }
    return ok;
}

fn stdNoWild(spec: []const u8) bool {
    for (spec) |ch| if (ch == '*' or ch == '?') return false;
    return true;
}

fn recvInitAck() bool {
    var pkt: Packet = .{};
    var tries: u8 = 0;
    while (tries < 20) : (tries += 1) {
        if (!recvPacket(&pkt)) {
            sendPacket(0, 'N', "");
            continue;
        }
        if (pkt.typ == 'S') {
            const data = [_]u8{ tochar(MAXPACK), tochar(5), tochar(0), 0, tochar(13), '#', 'N', '1' };
            sendPacket(pkt.seq, 'Y', &data);
            return true;
        }
        if (pkt.typ == 'E') return false;
    }
    return false;
}

pub fn recvFiles(opt_name: []const u8) bool {
    if (!recvInitAck()) {
        io.writeLine("No Kermit start");
        return false;
    }
    var file: disk.File = .{};
    var open = false;
    var cur_name: [16]u8 = @splat(0);
    var cur_len: usize = 0;
    while (true) {
        if (modem.consoleCtrlC()) {
            if (open) disk.close(&file);
            return false;
        }
        var pkt: Packet = .{};
        if (!recvPacket(&pkt)) {
            sendPacket(0, 'N', "");
            continue;
        }
        switch (pkt.typ) {
            'F' => {
                if (open) disk.close(&file);
                const src = if (opt_name.len != 0) opt_name else pkt.data[0..pkt.len];
                cur_len = @min(src.len, cur_name.len);
                @memcpy(cur_name[0..cur_len], src[0..cur_len]);
                if (xmodem.bakfile) disk.makeBak(cur_name[0..cur_len]);
                if (!disk.create(cur_name[0..cur_len], &file)) {
                    sendPacket(pkt.seq, 'E', "cannot create");
                    return false;
                }
                open = true;
                if (!quiet) io.writeFmt("Kermit receive {s}\r\n", .{cur_name[0..cur_len]});
                ack(pkt.seq);
            },
            'D' => {
                var raw: [96]u8 = undefined;
                const n = decode(pkt.data[0..pkt.len], &raw);
                if (open) {
                    for (raw[0..n]) |ch| {
                        if (!disk.writeByte(&file, ch)) {
                            sendPacket(pkt.seq, 'E', "disk full");
                            disk.close(&file);
                            return false;
                        }
                    }
                }
                if (!quiet) io.writeStr(".");
                ack(pkt.seq);
            },
            'Z' => {
                if (open) {
                    disk.close(&file);
                    open = false;
                    if (!quiet) io.writeLine("\r\nReceived");
                }
                ack(pkt.seq);
            },
            'B' => {
                ack(pkt.seq);
                return true;
            },
            'E' => return false,
            'S' => {
                const data = [_]u8{ tochar(MAXPACK), tochar(5), tochar(0), 0, tochar(13), '#', 'N', '1' };
                sendPacket(pkt.seq, 'Y', &data);
            },
            else => ack(pkt.seq),
        }
    }
}

pub fn getRemote(spec: []const u8) bool {
    sendPacket(0, 'R', spec);
    return recvFiles("");
}

pub fn serverCmd(generic: u8, data: []const u8) bool {
    var buf: [80]u8 = undefined;
    buf[0] = generic;
    const n = @min(data.len, buf.len - 1);
    if (n > 0) @memcpy(buf[1 .. 1 + n], data[0..n]);
    sendPacket(0, 'G', buf[0 .. 1 + n]);
    var pkt: Packet = .{};
    return recvPacket(&pkt) and (pkt.typ == 'Y' or pkt.typ == 'S');
}
