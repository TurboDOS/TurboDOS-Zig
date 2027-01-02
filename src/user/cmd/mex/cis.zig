//! CompuServe B protocol, started by the host while MEX is in terminal mode.

const tdos = @import("libtdos");
const disk = @import("disk.zig");
const modem = @import("modem.zig");
const xmodem = @import("xmodem.zig");

const io = tdos.io;
const sys = tdos.sys;

const DLE: u8 = 0x10;
const ETX: u8 = 0x03;
const ENQ: u8 = 0x05;
const NAK: u8 = 0x15;

pub var enabled: bool = true;
pub var view: bool = false;

var last_blk: u8 = 0;
var cur_blk: u8 = 1;

fn rotAdd(sum: u8, ch: u8) u8 {
    const rotated = (sum << 1) | (sum >> 7);
    const wide = @as(u16, rotated) + ch;
    return @truncate(wide +% (wide >> 8));
}

fn sendAck(blk: u8) void {
    modem.write(DLE);
    modem.write(blk + '0');
}

fn sendNak() void {
    modem.write(NAK);
}

fn quoteNeeded(ch: u8) bool {
    return ch == DLE or ch == ETX or ch == ENQ or ch == NAK or ch < 32;
}

fn sendQuoted(ch: u8) void {
    if (quoteNeeded(ch)) {
        modem.write(DLE);
        modem.write(ch + 64);
    } else modem.write(ch);
}

fn sendBlock(blk: u8, cmd: []const u8, data: []const u8) void {
    var sum: u8 = 0;
    modem.write(DLE);
    modem.write('B');
    const bn = blk + '0';
    modem.write(bn);
    sum = rotAdd(sum, bn);
    for (cmd) |ch| {
        modem.write(ch);
        sum = rotAdd(sum, ch);
    }
    for (data) |ch| {
        sendQuoted(ch);
        sum = rotAdd(sum, ch);
    }
    modem.write(ETX);
    sum = rotAdd(sum, ETX);
    sendQuoted(sum);
}

const Block = struct {
    num: u8 = 0,
    cmd: [8]u8 = @splat(0),
    cmd_len: u8 = 0,
    data: [512]u8 = @splat(0),
    data_len: u16 = 0,
};

fn recvQuoted() ?u8 {
    const ch = modem.waitChar(50) orelse return null;
    if (ch != DLE) return ch;
    const q = modem.waitChar(50) orelse return null;
    return q -% 64;
}

fn recvBlock(blk: *Block) bool {
    const b = modem.waitChar(50) orelse return false;
    if (b != 'B') return false;
    const num_c = modem.waitChar(50) orelse return false;
    blk.num = num_c -% '0';
    var sum: u8 = 0;
    sum = rotAdd(sum, num_c);
    blk.cmd_len = 0;
    blk.data_len = 0;
    // command is ASCII letters until data; MEX uses first one or two letters
    var in_cmd = true;
    while (true) {
        const raw = modem.waitChar(50) orelse return false;
        if (raw == ETX) {
            sum = rotAdd(sum, ETX);
            const chk = recvQuoted() orelse return false;
            return chk == sum;
        }
        var ch = raw;
        if (raw == DLE) {
            const q = modem.waitChar(50) orelse return false;
            ch = q -% 64;
            in_cmd = false;
        }
        sum = rotAdd(sum, ch);
        if (in_cmd and ((ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z')) and blk.cmd_len < 8 and blk.data_len == 0) {
            blk.cmd[blk.cmd_len] = if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
            blk.cmd_len += 1;
        } else {
            in_cmd = false;
            if (blk.data_len < blk.data.len) {
                blk.data[blk.data_len] = ch;
                blk.data_len += 1;
            }
        }
        if (blk.data_len + blk.cmd_len > 510) return false;
    }
}

fn fail(kind: u8, msg: []const u8) void {
    var cmd: [2]u8 = .{ 'F', kind };
    sendBlock(cur_blk, &cmd, msg);
}

fn download(name: []const u8) void {
    if (disk.exists(name)) {
        fail('E', "file exists");
        return;
    }
    var file: disk.File = .{};
    if (!disk.create(name, &file)) {
        fail('C', "no space");
        return;
    }
    sendAck(cur_blk);
    last_blk = cur_blk;
    cur_blk = (cur_blk + 1) % 10;
    io.writeFmt("\r\nCIS download {s}\r\n", .{name});
    while (true) {
        if (modem.consoleCtrlC()) {
            disk.close(&file);
            _ = disk.delete(name);
            fail('A', "abort");
            return;
        }
        const lead = modem.waitChar(100) orelse {
            sendNak();
            continue;
        };
        if (lead == ENQ) {
            sendAck(last_blk);
            continue;
        }
        if (lead != DLE) continue;
        var blk: Block = .{};
        if (!recvBlock(&blk)) {
            sendNak();
            continue;
        }
        if (blk.num == last_blk) {
            sendAck(last_blk);
            continue;
        }
        if (blk.cmd_len >= 1 and blk.cmd[0] == 'N') {
            for (blk.data[0..blk.data_len]) |ch| {
                _ = disk.writeByte(&file, ch);
                if (view and ch >= 32 and ch < 127) sys.cWrite(ch);
            }
            sendAck(blk.num);
            last_blk = blk.num;
            cur_blk = (blk.num + 1) % 10;
            io.writeStr("+");
            continue;
        }
        if (blk.cmd_len >= 2 and blk.cmd[0] == 'T' and blk.cmd[1] == 'C') {
            disk.close(&file);
            sendAck(blk.num);
            last_blk = blk.num;
            cur_blk = (blk.num + 1) % 10;
            io.writeLine("\r\nCIS received");
            return;
        }
        if (blk.cmd_len >= 2 and blk.cmd[0] == 'F') {
            disk.close(&file);
            _ = disk.delete(name);
            sendAck(blk.num);
            return;
        }
        sendAck(blk.num);
    }
}

fn upload(name: []const u8) void {
    var file: disk.File = .{};
    if (!disk.openRead(name, &file)) {
        fail('E', "not found");
        return;
    }
    sendAck(cur_blk);
    last_blk = cur_blk;
    cur_blk = (cur_blk + 1) % 10;
    io.writeFmt("\r\nCIS upload {s}\r\n", .{name});
    var rec: [128]u8 = undefined;
    while (true) {
        if (modem.consoleCtrlC()) {
            disk.close(&file);
            fail('A', "abort");
            return;
        }
        var n: usize = 0;
        while (n < rec.len) : (n += 1) {
            rec[n] = disk.readByte(&file) orelse break;
        }
        if (n == 0) break;
        sendBlock(cur_blk, "N", rec[0..n]);
        if (!waitAck(cur_blk)) {
            disk.close(&file);
            return;
        }
        last_blk = cur_blk;
        cur_blk = (cur_blk + 1) % 10;
        io.writeStr("+");
        if (n < rec.len) break;
    }
    disk.close(&file);
    sendBlock(cur_blk, "TC", "");
    _ = waitAck(cur_blk);
    io.writeLine("\r\nCIS sent");
}

fn waitAck(blk: u8) bool {
    var tries: u8 = 0;
    while (tries < 10) : (tries += 1) {
        const ch = modem.waitChar(100) orelse {
            modem.write(ENQ);
            continue;
        };
        if (ch == NAK) return false;
        if (ch == DLE) {
            const n = modem.waitChar(50) orelse continue;
            if (n == blk + '0') return true;
        }
        if (ch == ENQ) sendAck(last_blk);
    }
    return false;
}

/// Called from terminal mode when a DLE arrives. Returns true if a transfer ran.
pub fn onDle() bool {
    if (!enabled) return false;
    var blk: Block = .{};
    if (!recvBlock(&blk)) {
        sendNak();
        return true;
    }
    if (blk.cmd_len >= 2 and blk.cmd[0] == 'T' and (blk.cmd[1] == 'D' or blk.cmd[1] == 'U')) {
        // data is type letter plus filename
        var i: usize = 0;
        if (blk.data_len > 0 and (blk.data[0] == 'A' or blk.data[0] == 'B' or blk.data[0] == 'I')) i = 1;
        while (i < blk.data_len and (blk.data[i] == ' ' or blk.data[i] == '.')) i += 1;
        const name = blk.data[i..blk.data_len];
        if (name.len == 0) {
            fail('E', "no name");
            return true;
        }
        if (blk.cmd[1] == 'D') download(name) else upload(name);
        return true;
    }
    sendAck(blk.num);
    last_blk = blk.num;
    cur_blk = (blk.num + 1) % 10;
    _ = xmodem.quiet;
    return true;
}

pub fn onEnq() void {
    sendAck(last_blk);
}
