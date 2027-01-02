//! Christensen / XMODEM, checksum or CRC, optional MODEM7 batch names.

const tdos = @import("libtdos");
const disk = @import("disk.zig");
const modem = @import("modem.zig");

const io = tdos.io;
const sys = tdos.sys;

const SOH: u8 = 0x01;
const EOT: u8 = 0x04;
const ACK: u8 = 0x06;
const NAK: u8 = 0x15;
const CAN: u8 = 0x18;
const CRCCHR: u8 = 'C';
const SUB: u8 = 0x1A;

pub var prefer_crc: bool = true;
pub var quiet: bool = false;
pub var view: bool = false;
pub var use_1k: bool = false;
pub var rtime_sec: u8 = 1;
pub var bakfile: bool = false;

fn waitTicks() u16 {
    const sec: u16 = if (rtime_sec == 0) 1 else rtime_sec;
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

fn checksum(data: []const u8) u8 {
    var s: u8 = 0;
    for (data) |b| s +%= b;
    return s;
}

fn abortPair() void {
    modem.write(CAN);
    modem.write(CAN);
    modem.write(CAN);
}

pub fn sendFile(spec: []const u8) bool {
    const len: usize = if (use_1k) 1024 else 128;
    var file: disk.File = .{};
    if (!disk.openRead(spec, &file)) {
        io.writeFmt("File {s} not found\r\n", .{spec});
        return false;
    }
    defer disk.close(&file);

    if (!quiet) io.writeFmt("Sending {s}{s}\r\n", .{ spec, if (use_1k) " (1K)" else "" });

    var crc_mode = false;
    var tries: u8 = 0;
    while (tries < 20) : (tries += 1) {
        const ch = modem.waitChar(waitTicks() *| 3) orelse {
            if (modem.ended()) {
                abortPair();
                return false;
            }
            continue;
        };
        if (ch == CRCCHR and prefer_crc) {
            crc_mode = true;
            break;
        }
        if (ch == NAK) break;
        if (ch == CAN) return false;
    } else {
        io.writeLine("No start from receiver");
        return false;
    }
    modem.flushInput(); // more of them may have come before

    var block: u8 = 1;
    var rec: [1024]u8 = undefined;
    while (true) {
        if (modem.ended()) {
            abortPair();
            return false;
        }
        @memset(&rec, SUB);
        var n: usize = 0;
        while (n < len) : (n += 1) {
            rec[n] = disk.readByte(&file) orelse {
                if (n == 0) {
                    var t: u8 = 0;
                    while (t < 10 and !modem.ended()) : (t += 1) {
                        modem.write(EOT);
                        const ack = modem.waitChar(waitTicks() *| 2) orelse continue;
                        if (ack == ACK) {
                            if (!quiet) io.writeLine("\r\nSent");
                            return true;
                        }
                        if (ack == CAN) return false;
                    }
                    io.writeLine("No ACK on EOT");
                    return false;
                }
                break;
            };
        }
        if (!sendBlock(block, rec[0..len], crc_mode, block == 1)) return false;
        block +%= 1;
        if (!quiet) io.writeStr(".");
    }
}

/// `first`: the other end may still ask with `C` for the first block.
pub fn sendBlock(block: u8, rec: []const u8, crc_mode: bool, first: bool) bool {
    return switch (tryBlock(block, rec, crc_mode, first, 10)) {
        .ack => true,
        .cancelled => false,
        .none => {
            if (!modem.ended()) io.writeLine("\r\nToo many errors");
            abortPair();
            return false;
        },
    };
}

const Answer = enum { ack, cancelled, none };

pub fn tryBlock(block: u8, rec: []const u8, crc_mode: bool, first: bool, limit: u8) Answer {
    var tries: u8 = 0;
    while (tries < limit and !modem.ended()) : (tries += 1) {
        modem.write(if (rec.len == 1024) STX else SOH);
        modem.write(block);
        modem.write(~block);
        for (rec) |b| modem.write(b);
        if (crc_mode) {
            const c = crc16(rec);
            modem.write(@truncate(c >> 8));
            modem.write(@truncate(c));
        } else {
            modem.write(checksum(rec));
        }
        while (modem.waitChar(waitTicks() *| 3)) |reply| {
            if (reply == ACK) return .ack;
            if (reply == CAN) return .cancelled;
            if (reply == NAK or (first and reply == CRCCHR)) break;
        }
    }
    return .none;
}

const STX: u8 = 0x02;

const Got = enum { new, again, bad };

/// A block after its SOH or STX. `again` is the one before: its answer got lost.
pub fn recvBlock(block: u8, rec: []u8, crc_mode: bool) Got {
    const b = modem.waitChar(waitTicks()) orelse return .bad;
    const nb = modem.waitChar(waitTicks()) orelse return .bad;
    if (nb != ~b or !recvData(rec.len, rec, crc_mode)) return .bad;
    return if (b == block) .new else if (b == block -% 1) .again else .bad;
}

fn recvData(len: usize, rec: []u8, crc_mode: bool) bool {
    var i: usize = 0;
    while (i < len) : (i += 1) {
        rec[i] = modem.waitChar(waitTicks()) orelse return false;
    }
    if (crc_mode) {
        const hi = modem.waitChar(waitTicks()) orelse return false;
        const lo = modem.waitChar(waitTicks()) orelse return false;
        const got = (@as(u16, hi) << 8) | lo;
        return got == crc16(rec[0..len]);
    }
    const cs = modem.waitChar(waitTicks()) orelse return false;
    return cs == checksum(rec[0..len]);
}

pub fn recvFile(spec: []const u8) bool {
    var file: disk.File = .{};
    if (!disk.createTemp(spec, &file)) {
        io.writeLine("Can't create file");
        return false;
    }

    if (!quiet) io.writeFmt("Receiving {s}\r\n", .{spec});

    var crc_mode = prefer_crc;
    var tries: u8 = 0;
    var block: u8 = 1;
    var started = false;
    var eot = false;
    var rec: [1024]u8 = undefined;

    while (tries < 20 and !modem.ended()) {
        if (!started) modem.write(if (crc_mode) CRCCHR else NAK);
        const ch = modem.waitChar(if (started) waitTicks() *| 3 else waitTicks()) orelse {
            tries += 1;
            if (started) modem.write(NAK);
            if (!started and tries == 8) crc_mode = false;
            continue;
        };
        if (ch == CAN) {
            disk.discardTemp(spec, &file);
            return false;
        }
        if (ch == EOT and eot) {
            modem.write(ACK);
            const ok = disk.keepTemp(spec, spec, &file, bakfile);
            if (!quiet and ok) io.writeLine("\r\nReceived");
            return ok;
        }
        const got: Got = if (ch == SOH) recvBlock(block, rec[0..128], crc_mode) //
            else if (ch == STX) recvBlock(block, &rec, crc_mode) else .bad;
        if (got == .bad or (got == .again and !started)) {
            tries += 1;
            modem.settle();
            if (!started and ch != SOH and ch != STX and ch != EOT) continue;
            // A damaged SOH can look like EOT, so a real one has to come twice.
            eot = ch == EOT;
            modem.write(NAK);
            continue;
        }
        tries = 0;
        eot = false;
        if (got == .again) {
            modem.write(ACK);
            continue;
        }
        started = true;
        const data = rec[0..if (ch == STX) 1024 else 128];
        for (0..data.len / 128) |i| {
            if (!disk.writeRecord(&file, data[i * 128 ..][0..128])) {
                io.writeLine("Disk full");
                abortPair();
                disk.discardTemp(spec, &file);
                return false;
            }
        }
        modem.write(ACK);
        block +%= 1;
        if (!quiet) io.writeStr(".");
        if (view) for (data) |c| if (c >= 32 and c < 127) sys.cWrite(c);
    }
    if (!modem.ended()) io.writeLine("Receive timeout");
    abortPair();
    disk.discardTemp(spec, &file);
    return false;
}

fn sendName(name: []const u8) bool {
    for (name) |ch| {
        modem.write(ch);
        const ack = modem.waitChar(waitTicks() *| 3) orelse return false;
        if (ack != ACK) return false;
    }
    modem.write(0x1A);
    const ack = modem.waitChar(waitTicks() *| 3) orelse return false;
    return ack == ACK;
}

fn recvName(out: *[16]u8) ?[]const u8 {
    var n: usize = 0;
    var tries: u8 = 0;
    while (tries < 20) : (tries += 1) {
        modem.write(NAK);
        const ch = modem.waitChar(waitTicks() *| 2) orelse continue;
        if (ch == EOT or ch == 0) return out[0..0];
        if (ch == CAN) return null;
        out[0] = ch;
        n = 1;
        modem.write(ACK);
        while (n < 15) {
            const c = modem.waitChar(waitTicks() *| 2) orelse break;
            if (c == 0x1A or c == 0 or c == '\r') {
                modem.write(ACK);
                return out[0..n];
            }
            out[n] = c;
            n += 1;
            modem.write(ACK);
        }
        return out[0..n];
    }
    return null;
}

pub fn sendBatch(spec: []const u8) bool {
    const Ctx = struct {
        ok: bool = true,
        fn one(self: *@This(), name: []const u8) bool {
            if (!sendName(name)) {
                self.ok = false;
                return false;
            }
            self.ok = sendFile(name) and self.ok;
            return self.ok;
        }
    };
    var ctx = Ctx{};
    disk.forEach(spec, &ctx, Ctx.one);
    _ = sendName("");
    modem.write(EOT);
    return ctx.ok;
}

pub fn recvBatch() bool {
    var name_buf: [16]u8 = undefined;
    while (true) {
        const name = recvName(&name_buf) orelse return false;
        if (name.len == 0) {
            modem.write(ACK);
            return true;
        }
        if (!recvFile(name)) return false;
    }
}
