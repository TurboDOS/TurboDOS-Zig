//! MEX: Modem Executive for TurboDOS-Zig.
//!
//! Clean-room port of Ron Fowler / NightOwl MEX+ 1.65, using TurboDOS comm
//! channels the way the MXH-TD overlay did. The original 8080 sources were
//! never released; behaviour follows MEX11DOC, MEX.HLP, MXH-TD40 and MXM-SM15.

const std = @import("std");
const tdos = @import("libtdos");
const disk = @import("disk.zig");
const modem = @import("modem.zig");
const net = @import("net.zig");
const stop = @import("stop.zig");
const xmodem = @import("xmodem.zig");
const ymodem = @import("ymodem.zig");
const zmodem = @import("zmodem.zig");
const kermit = @import("kermit.zig");
const cis = @import("cis.zig");
const help = @import("help.zig");

const io = tdos.io;
const sys = tdos.sys;

const Phone = struct {
    name: [12]u8 = @splat(0),
    name_len: u8 = 0,
    number: [40]u8 = @splat(0),
    number_len: u8 = 0,
    baud: u32 = 0,
};

const KeyStr = struct {
    text: [64]u8 = @splat(0),
    len: u8 = 0,
};

var phones: [36]Phone = @splat(.{});
var phone_count: usize = 0;
var keys: [128]KeyStr = @splat(.{});
var prefix: [40]u8 = @splat(0);
var prefix_len: u8 = 0;
var suffix: [16]u8 = .{ '\r', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
var suffix_len: u8 = 1;
var dial_prefix: [8]u8 = "ATDT".* ++ @as([4]u8, @splat(0));
var dial_prefix_len: u8 = 4;
var esc_char: u8 = 0x0A; // CTL-J, as MEX+ STAT shows
var sep_char: u8 = ';';
var trigger: u8 = '>';
var cancel_ch: u8 = 0x15;
var comment_ch: u8 = '/';
var id: [28]u8 = "MEX".* ++ @as([25]u8, @splat(0));
var id_len: u8 = 3;
var silent: bool = false;
var bell_on: bool = true;
var bakfile: bool = false;
var crc_on: bool = true;
var cis_on: bool = true;
var filter_on: bool = true;
var extend_on: bool = false;
var initfile: bool = true;
var errid: bool = true;
var debug_on: bool = false;
var hex_mode: bool = false;
var exclude_sys: bool = true;
var list_on: bool = true;
var lf_on: bool = false;
var tab_on: bool = true;
var rub_on: bool = false;
var precho: bool = false;
var queue_on: bool = true;
var sodelay: bool = false;
var split_on: bool = true;
var tstamp: bool = false;
var wtecho: bool = false;
var xon_on: bool = false;
var xline_on: bool = false;
var echo_mode: enum { none, remote, local } = .none;
var capture: [16384]u8 = undefined;
var capture_len: usize = 0;
var capture_written: u32 = 0;
var capture_name: [80]u8 = @splat(0);
var capture_name_len: u8 = 0;
var capture_on: bool = false;
var capture_open: bool = false;
var capture_file: disk.File = .{};
var running: bool = true;
var read_depth: u8 = 0;
var skip_next: bool = false;
var stop_read: bool = false;
var ret_value: u16 = 0;
var ret_stack: u16 = 0;
const Proto = enum { modem7, kermit, ymodem, zmodem };
var proto: Proto = .modem7;
var global_opts: [12]u8 = @splat(0);
var global_len: u8 = 0;
var search_mode: u8 = 2;
var alt_drv: u8 = 0;
var alt_user: u8 = 0;
var reply_sec: u8 = 8;
var retry_cnt: u8 = 6;
var alert_cnt: u8 = 255;
var clock_val: u8 = 40;
var page_len: u8 = 23;
var wchar: u8 = 5;
var wline: u8 = 5;
var wecho_sec: u8 = 4;
var dial_attempts: u16 = 0;

fn upper(ch: u8) u8 {
    return if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
}

fn eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| if (upper(ca) != upper(cb)) return false;
    return true;
}

fn starts(a: []const u8, b: []const u8) bool {
    if (a.len < b.len) return false;
    return eql(a[0..b.len], b);
}

fn skipBlank(s: *[]const u8) void {
    s.* = std.mem.trimStart(u8, s.*, " \t");
}

fn token(s: *[]const u8) []const u8 {
    skipBlank(s);
    if (s.len == 0) return "";
    if (s.*[0] == '"') {
        var i: usize = 1;
        while (i < s.len and s.*[i] != '"') i += 1;
        const t = s.*[1..i];
        s.* = if (i < s.len) s.*[i + 1 ..] else s.*[i..];
        return t;
    }
    var i: usize = 0;
    while (i < s.len and s.*[i] != ' ' and s.*[i] != '\t') i += 1;
    const t = s.*[0..i];
    s.* = s.*[i..];
    return t;
}

fn restOf(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t");
}

fn curDrive() u8 {
    return sys.drvGet();
}
fn curUser() u8 {
    return @truncate(sys.fUserNum(0xFF));
}

fn prompt() void {
    io.writeFmt("[{s}] {c}{d}>>", .{ id[0..id_len], @as(u8, 'A') + curDrive(), curUser() });
}

fn err(msg: []const u8) void {
    if (errid) io.writeFmt("[{s}] ", .{id[0..id_len]});
    io.writeLine(msg);
}

fn needModem() bool {
    if (modem.present()) return true;
    err("No modem (comm channel or TCP call)");
    return false;
}

fn parseNum(s_in: []const u8) ?u16 {
    var s = s_in;
    if (s.len == 0) return null;
    var radix: u8 = if (hex_mode) 16 else 10;
    if (s[0] == '$' or s[0] == '#') {
        radix = 10;
        s = s[1..];
    }
    return std.fmt.parseInt(u16, s, radix) catch null;
}

fn expandCtrl(src: []const u8, dst: []u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len and n < dst.len) {
        if (src[i] == '^' and i + 1 < src.len) {
            dst[n] = upper(src[i + 1]) & 0x1F;
            n += 1;
            i += 2;
            continue;
        }
        dst[n] = src[i];
        n += 1;
        i += 1;
    }
    return n;
}

fn findPhone(name: []const u8) ?usize {
    var i: usize = 0;
    while (i < phone_count) : (i += 1) {
        if (eql(phones[i].name[0..phones[i].name_len], name)) return i;
    }
    return null;
}

fn setPhone(name: []const u8, number: []const u8, baud: u32) void {
    if (name.len == 0 or name.len > 12) {
        err("Illegal phone name");
        return;
    }
    if (number.len == 0) {
        if (findPhone(name)) |i| {
            phones[i] = phones[phone_count - 1];
            phone_count -= 1;
        }
        return;
    }
    const slot = findPhone(name) orelse blk: {
        if (phone_count >= phones.len) {
            err("++ Phone library full ++");
            return;
        }
        phone_count += 1;
        break :blk phone_count - 1;
    };
    phones[slot] = .{};
    phones[slot].name_len = @intCast(name.len);
    @memcpy(phones[slot].name[0..name.len], name);
    const nlen = @min(number.len, phones[slot].number.len);
    phones[slot].number_len = @intCast(nlen);
    @memcpy(phones[slot].number[0..nlen], number[0..nlen]);
    phones[slot].baud = baud;
}

fn showPhones(only: []const u8) void {
    if (phone_count == 0) {
        io.writeLine("[phone library empty]");
        return;
    }
    io.writeLine("Phone Number Library");
    var i: usize = 0;
    var col: u8 = 0;
    while (i < phone_count) : (i += 1) {
        const p = phones[i];
        if (only.len != 0 and !eql(p.name[0..p.name_len], only)) continue;
        io.writeFmt("{s: <12} {s}", .{ p.name[0..p.name_len], p.number[0..p.number_len] });
        if (split_on and p.baud != 0) io.writeFmt(" {d}", .{p.baud});
        if (!split_on) {
            col += 1;
            if (col == 2) {
                io.writeStr("\r\n");
                col = 0;
            } else io.writeStr("    ");
        } else io.writeStr("\r\n");
    }
    if (!split_on and col != 0) io.writeStr("\r\n");
}

fn loadPhones(spec: []const u8) void {
    var file: disk.File = .{};
    if (!openSearch(spec, &file)) {
        io.writeFmt("File {s} not found\r\n", .{spec});
        return;
    }
    defer disk.close(&file);
    phone_count = 0;
    var line_buf: [80]u8 = undefined;
    while (disk.readLine(&file, &line_buf)) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == ';') continue;
        var name: []const u8 = "";
        var number: []const u8 = "";
        var baud: u32 = 0;
        if (std.mem.indexOfScalar(u8, trimmed, '=')) |eq| {
            name = std.mem.trim(u8, trimmed[0..eq], " \t");
            var rhs = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
            number = token(&rhs);
            const baud_tok = token(&rhs);
            baud = std.fmt.parseInt(u32, baud_tok, 10) catch 0;
        } else {
            var rest = trimmed;
            name = token(&rest);
            number = token(&rest);
            const baud_tok = token(&rest);
            baud = std.fmt.parseInt(u32, baud_tok, 10) catch 0;
        }
        if (name.len == 0 or number.len == 0) continue;
        setPhone(name, number, baud);
    }
}

fn savePhones(spec: []const u8) void {
    var file: disk.File = .{};
    if (!disk.create(spec, &file)) {
        err("Can't create file");
        return;
    }
    var i: usize = 0;
    while (i < phone_count) : (i += 1) {
        const p = phones[i];
        for (p.name[0..p.name_len]) |ch| _ = disk.writeByte(&file, ch);
        _ = disk.writeByte(&file, ' ');
        _ = disk.writeByte(&file, '=');
        _ = disk.writeByte(&file, ' ');
        for (p.number[0..p.number_len]) |ch| _ = disk.writeByte(&file, ch);
        if (p.baud != 0) {
            var tmp: [12]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, " {d}", .{p.baud}) catch "";
            for (s) |ch| _ = disk.writeByte(&file, ch);
        }
        _ = disk.writeByte(&file, '\r');
        _ = disk.writeByte(&file, '\n');
    }
    disk.close(&file);
}

fn loadKeys(spec: []const u8) void {
    var file: disk.File = .{};
    if (!openSearch(spec, &file)) {
        io.writeFmt("File {s} not found\r\n", .{spec});
        return;
    }
    defer disk.close(&file);
    keys = @splat(.{});
    var line_buf: [80]u8 = undefined;
    while (disk.readLine(&file, &line_buf)) |line| {
        const t = std.mem.trim(u8, line, " \t");
        if (t.len < 2) continue;
        doKey(t);
    }
}

fn saveKeys(spec: []const u8) void {
    var file: disk.File = .{};
    if (!disk.create(spec, &file)) {
        err("Can't create file");
        return;
    }
    var i: usize = 0;
    while (i < keys.len) : (i += 1) {
        if (keys[i].len == 0) continue;
        _ = disk.writeByte(&file, @intCast(i));
        _ = disk.writeByte(&file, '=');
        for (keys[i].text[0..keys[i].len]) |ch| _ = disk.writeByte(&file, ch);
        _ = disk.writeByte(&file, '\r');
        _ = disk.writeByte(&file, '\n');
    }
    disk.close(&file);
}

fn openSearch(spec: []const u8, file: *disk.File) bool {
    if (disk.openRead(spec, file)) return true;
    if (search_mode == 0 or search_mode == 1) return false;
    const save_d = curDrive();
    const save_u = curUser();
    _ = sys.drvSet(alt_drv);
    _ = sys.fUserNum(alt_user);
    const ok = disk.openRead(spec, file);
    _ = sys.drvSet(save_d);
    _ = sys.fUserNum(save_u);
    return ok;
}

fn hayesDial(number: []const u8) bool {
    if (!modem.uartPresent()) {
        err("No modem (comm channel)");
        return false;
    }
    modem.dtrOn();
    modem.flushInput();
    modem.writeStr(dial_prefix[0..dial_prefix_len]);
    for (number) |ch| {
        if (ch == comment_ch) break;
        if (ch == '-' or ch == ' ' or ch == '(' or ch == ')') continue;
        modem.write(ch);
    }
    modem.write('\r');
    io.writeFmt("Dialing {s}\r\n", .{number});

    var acc: [48]u8 = undefined;
    var n: usize = 0;
    var ticks: u16 = 0;
    while (ticks < 2250) : (ticks += 1) {
        if (modem.consoleCtrlC()) {
            io.writeLine("Aborted");
            modem.write('\r');
            return false;
        }
        if (modem.read()) |ch| {
            if (n < acc.len) {
                acc[n] = upper(ch);
                n += 1;
            }
            if (ch == '\r' or ch == '\n') {
                const line = acc[0..n];
                if (std.mem.indexOf(u8, line, "CONNECT") != null) {
                    io.writeLine("CONNECT");
                    return true;
                }
                if (std.mem.indexOf(u8, line, "BUSY") != null or
                    std.mem.indexOf(u8, line, "NO CARRIER") != null or
                    std.mem.indexOf(u8, line, "NO ANSWER") != null or
                    std.mem.indexOf(u8, line, "NO DIAL") != null)
                {
                    io.writeStr(line);
                    io.writeStr("\r\n");
                    return false;
                }
                n = 0;
            }
        } else _ = sys.pDelay(1);
        if (modem.carrier()) {
            io.writeLine("CONNECT");
            return true;
        }
    }
    io.writeLine("No answer");
    return false;
}

fn resolveNumber(tok: []const u8) []const u8 {
    if (findPhone(tok)) |i| {
        if (phones[i].baud != 0) _ = modem.setBaudRate(phones[i].baud);
        return phones[i].number[0..phones[i].number_len];
    }
    return tok;
}

fn stripComment(s: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, s, comment_ch)) |i| return s[0..i];
    return s;
}

fn tcpDial(target: net.Target) bool {
    if (modem.onTcp()) modem.hangup();
    io.writeFmt("Calling {d}.{d}.{d}.{d}:{d}\r\n", .{
        target.addr[0], target.addr[1], target.addr[2], target.addr[3], target.port,
    });
    net.connect(target) catch |e| {
        net.sayError(e);
        return false;
    };
    io.writeLine("CONNECT");
    return true;
}

fn doCall(args: []const u8, then_term: bool) void {
    var names: [8][]const u8 = undefined;
    var nnames: usize = 0;
    var rest = args;
    var repeat = false;
    var repeat_lim: u16 = 0;
    while (true) {
        const t = token(&rest);
        if (t.len == 0) break;
        if (t[0] == '#') {
            repeat = true;
            if (t.len > 1) repeat_lim = parseNum(t[1..]) orelse 0 else {
                const lim = token(&rest);
                if (lim.len != 0) repeat_lim = parseNum(lim) orelse 0;
            }
            break;
        }
        if (nnames < names.len) {
            names[nnames] = t;
            nnames += 1;
        }
    }
    if (nnames == 0) {
        err("CALL needs a number or library name");
        ret_value = 0;
        return;
    }
    dial_attempts = 0;
    var round: u16 = 0;
    while (true) {
        var i: usize = 0;
        while (i < nnames) : (i += 1) {
            dial_attempts += 1;
            const number = stripComment(resolveNumber(names[i]));
            const ok = if (net.parseTarget(number)) |target| tcpDial(target) else hayesDial(number);
            if (ok) {
                ret_value = @intCast(i + 1);
                if (dial_attempts > 1 and alert_cnt != 0 and bell_on) {
                    var b: u8 = 0;
                    const nbell = if (alert_cnt > 10) 3 else @as(u8, @truncate(alert_cnt));
                    while (b < nbell) : (b += 1) sys.cWrite(7);
                }
                if (then_term) terminal(.none, "");
                return;
            }
        }
        round += 1;
        if (!repeat) break;
        if (repeat_lim != 0 and round >= repeat_lim) break;
        if (modem.consoleCtrlC()) break;
    }
    ret_value = 0;
}

fn keepTail(ch: u8) void {
    if (capture_len < capture.len) {
        capture[capture_len] = ch;
        capture_len += 1;
        return;
    }
    std.mem.copyForwards(u8, capture[0 .. capture.len - 1], capture[1..]);
    capture[capture.len - 1] = ch;
}

fn captureByte(ch: u8) void {
    if (!capture_on or !capture_open) return;
    if (ch == 0x1A) return;
    if (!disk.writeByte(&capture_file, ch)) return;
    capture_written += 1;
    keepTail(ch);
}

fn stampCapture() void {
    if (!tstamp or !capture_open) return;
    var t: sys.TdosTime = .{};
    _ = sys.tGet(&t);
    const ymd = tdos.date.cpmDaysToYmd(t.days);
    var buf: [40]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "\r\n{d:0>2}/{d:0>2}/{d} {d:0>2}:{d:0>2}:{d:0>2}\r\n", .{
        ymd.month, ymd.day, ymd.year, t.hour, t.min, t.sec,
    }) catch return;
    for (s) |ch| captureByte(ch);
}

fn openCapture(name: []const u8, append: bool) void {
    if (name.len == 0) return;
    if (capture_open and !append) {
        err("TERM file already open");
        return;
    }
    if (capture_open) closeCapture(false);
    capture_name_len = @intCast(@min(name.len, capture_name.len));
    @memcpy(capture_name[0..capture_name_len], name[0..capture_name_len]);
    const spec = capture_name[0..capture_name_len];
    capture_len = 0;
    capture_written = 0;
    if (append) {
        var file: disk.File = .{};
        if (disk.openRead(spec, &file)) {
            while (disk.readByte(&file)) |ch| {
                if (ch == 0x1A) break;
                capture_written += 1;
                keepTail(ch);
            }
            disk.close(&file);
        }
    }
    const ok = if (append) disk.openAppend(spec, &capture_file) else disk.create(spec, &capture_file);
    if (!ok) {
        err("Can't write TERM file");
        return;
    }
    capture_open = true;
    capture_on = true;
    io.writeFmt("Capture {s}\r\n", .{spec});
}

fn closeCapture(say: bool) void {
    if (!capture_open) {
        if (say) err("No TERM file");
        return;
    }
    disk.close(&capture_file);
    if (say) io.writeFmt("Wrote {s}\r\n", .{capture_name[0..capture_name_len]});
    capture_open = false;
    capture_on = false;
    capture_len = 0;
    capture_written = 0;
}

fn writeCapture() void {
    closeCapture(true);
}

fn printableTerm(ch: u8) bool {
    if (!filter_on or debug_on) return true;
    return ch >= 32 or ch == '\r' or ch == '\n' or ch == 8 or ch == 9;
}

fn terminal(mode: @TypeOf(echo_mode), filename: []const u8) void {
    if (!needModem()) return;
    echo_mode = mode;
    if (filename.len != 0) openCapture(filename, false);
    stampCapture();
    _ = tdos.tdos.conctlSetProgramMode(.{ .atn_enable = false, .raw_8bit = true });
    io.writeLine("Terminal mode. ESC E exits, ESC ? for help.");
    var pending_esc = false;
    var dbg: [16]u8 = undefined;
    var dbg_n: u8 = 0;
    while (true) {
        if (sys.cRawIo(0xFE) != 0) {
            var ch = sys.cRawIo(0xFD);
            if (rub_on and ch == 8) ch = 0x7F;
            if (pending_esc) {
                pending_esc = false;
                switch (upper(ch)) {
                    'E' => break,
                    '?' => io.writeLine("ESC E exit  ESC S start capture  ESC U pause  ESC T transmit  ESC P printer  ESC ? help"),
                    'S' => capture_on = capture_open,
                    'U' => capture_on = false,
                    'P' => precho = !precho,
                    'T' => {
                        io.writeStr("\r\nFile to transmit: ");
                        var buf: [130]u8 = @splat(0);
                        buf[0] = 127;
                        _ = sys.cReadStr(&buf);
                        if (io.parseReadStrBuf(&buf)) |name| sendAscii(name, false);
                        stop.clear();
                    },
                    else => {
                        modem.write(esc_char);
                        modem.write(ch);
                    },
                }
                continue;
            }
            if (ch == esc_char) {
                pending_esc = true;
                continue;
            }
            if (ch < keys.len and keys[ch].len != 0) {
                sendDelayed(keys[ch].text[0..keys[ch].len]);
            } else {
                modem.write(ch);
                if (echo_mode == .local) sys.cWrite(ch);
            }
        }
        while (modem.read()) |ch| {
            if (cis_on and !debug_on and ch == 0x10) {
                _ = cis.onDle();
                stop.clear();
                continue;
            }
            if (cis_on and ch == 0x05) {
                cis.onEnq();
                continue;
            }
            if (debug_on) {
                io.writeFmt("{X:0>2} ", .{ch});
                dbg[dbg_n] = if (ch >= 32 and ch < 127) ch else '.';
                dbg_n += 1;
                if (dbg_n == 16) {
                    io.writeStr(" ");
                    for (dbg) |d| sys.cWrite(d);
                    io.writeStr("\r\n");
                    dbg_n = 0;
                }
            } else if (printableTerm(ch)) {
                if (tab_on and ch == 9) {
                    sys.cWrite(' ');
                } else sys.cRawWrite(ch);
            }
            if (precho and list_on) _ = sys.cListWrite(ch);
            if (echo_mode == .remote) modem.write(ch);
            captureByte(ch);
        }
        _ = sys.pDispatch();
    }
    _ = tdos.tdos.conctlClearProgramMode();
    io.writeStr("\r\n");
}

fn sendDelayed(s: []const u8) void {
    for (s) |ch| {
        modem.write(ch);
        if (sodelay and !wtecho and wchar != 0) _ = sys.pDelay(wchar);
    }
}

fn sendAscii(spec: []const u8, delays: bool) void {
    var file: disk.File = .{};
    if (!disk.openRead(spec, &file)) {
        io.writeFmt("File {s} not found\r\n", .{spec});
        return;
    }
    defer disk.close(&file);
    while (disk.readByte(&file)) |ch| {
        if (ch == 0x1A) break;
        if (xon_on) {
            while (modem.read()) |r| {
                if (r == 0x13) {
                    while (true) {
                        if (modem.read()) |x| {
                            if (x == 0x11) break;
                        } else _ = sys.pDelay(1);
                        if (modem.consoleCtrlC()) return;
                    }
                }
            }
        }
        modem.write(ch);
        if (delays and wchar != 0) _ = sys.pDelay(wchar);
        if (ch == '\r') {
            if (lf_on) modem.write('\n');
            if (delays and wline != 0) _ = sys.pDelay(@as(u16, wline) * 5);
            if (xline_on) {
                while (true) {
                    if (modem.read()) |x| {
                        if (x == 0x11) break;
                    } else _ = sys.pDelay(1);
                    if (modem.consoleCtrlC()) return;
                }
            }
        }
        if (modem.consoleCtrlC()) break;
    }
}

const ListCtx = struct { col: u8 = 0 };
fn listOne(ctx: *ListCtx, name: []const u8) bool {
    io.writeFmt("{s: <14}", .{name});
    ctx.col += 1;
    if (ctx.col == 5) {
        io.writeStr("\r\n");
        ctx.col = 0;
    }
    return true;
}

fn doDir(spec: []const u8) void {
    var ctx = ListCtx{};
    disk.forEach(if (spec.len == 0) "*.*" else spec, &ctx, listOne);
    if (ctx.col != 0) io.writeStr("\r\n");
    _ = exclude_sys;
}

const EraCtx = struct {};
fn eraOne(_: *EraCtx, name: []const u8) bool {
    io.writeFmt("Erasing: {s}\r\n", .{name});
    _ = disk.delete(name);
    return true;
}

fn doEra(spec: []const u8) void {
    if (spec.len == 0) {
        err("No filename");
        return;
    }
    var ctx = EraCtx{};
    disk.forEach(spec, &ctx, eraOne);
}

fn doType(spec_in: []const u8) void {
    var rest = spec_in;
    const spec = token(&rest);
    const pflag = token(&rest);
    const paging = page_len != 0 and !eql(pflag, "P");
    var file: disk.File = .{};
    if (!disk.openRead(spec, &file)) {
        io.writeFmt("File {s} not found\r\n", .{spec});
        return;
    }
    defer disk.close(&file);
    var lines: u8 = 0;
    while (disk.readByte(&file)) |ch| {
        if (ch == 0x1A) break;
        if (ch == '\n') {
            io.writeStr("\r\n");
            lines += 1;
            if (paging and lines >= page_len) {
                io.writeStr("[ANY KEY]");
                _ = sys.cRawIo(0xFD);
                io.writeStr("\r\n");
                lines = 0;
            }
        } else if (ch != '\r') sys.cWrite(ch);
        if (modem.consoleCtrlC()) break;
    }
    io.writeStr("\r\n");
}

fn parseBaud(s: []const u8) ?u32 {
    return std.fmt.parseInt(u32, s, 10) catch null;
}

fn doSet(args: []const u8) void {
    var rest = args;
    const cmd = token(&rest);
    if (cmd.len == 0 or eql(cmd, "?")) {
        io.writeLine("     SET ?                    (show current parameters)");
        io.writeLine("     SET BAUD <rate>");
        io.writeLine("     SET CHANNEL <n>");
        io.writeLine("      rate choices:  300 600 1200 2400 4800 9600 19200 38400 57600 115200");
        if (eql(cmd, "?")) {
            io.writeFmt("Current BAUD Rate:  {d}\r\n", .{modem.currentBaud()});
            io.writeFmt("Comm Channel {d}\r\n", .{modem.channel});
        }
        return;
    }
    if (starts(cmd, "BAUD") or eql(cmd, "BAUD")) {
        const rate_s = token(&rest);
        if (rate_s.len == 0) {
            io.writeFmt("Current BAUD Rate:  {d}\r\n", .{modem.currentBaud()});
            return;
        }
        const rate = parseBaud(rate_s) orelse {
            err("Unknown baud rate");
            return;
        };
        if (!modem.setBaudRate(rate)) err("Can't set that rate") else io.writeFmt("Modem Speed set to:  {d}\r\n", .{modem.currentBaud()});
        return;
    }
    if (starts(cmd, "CHAN")) {
        const n = token(&rest);
        if (n.len == 0) {
            io.writeFmt("Comm Channel {d}\r\n", .{modem.channel});
            return;
        }
        const ch = std.fmt.parseInt(u8, n, 10) catch {
            err("Bad channel");
            return;
        };
        modem.release();
        modem.channel = ch;
        modem.tryClaim();
        io.writeFmt("Comm Channel {d}\r\n", .{modem.channel});
        return;
    }
    err("Unknown SET option");
}

fn doSset(args: []const u8) void {
    if (args.len == 0 or eql(args, "?")) {
        io.writeLine("SSET INIT <string>   send Hayes init");
        io.writeLine("SSET DIAL T|P        tone or pulse");
        return;
    }
    var rest = args;
    const cmd = token(&rest);
    if (starts(cmd, "INIT")) {
        if (!needModem()) return;
        modem.writeStr(restOf(rest));
        modem.write('\r');
        return;
    }
    if (starts(cmd, "DIAL")) {
        const m = token(&rest);
        if (m.len != 0 and upper(m[0]) == 'P') {
            dial_prefix[3] = 'P';
        } else dial_prefix[3] = 'T';
        io.writeFmt("Dial prefix {s}\r\n", .{dial_prefix[0..dial_prefix_len]});
        return;
    }
    err("Unknown SSET option");
}

fn onOff(s: []const u8) ?bool {
    if (eql(s, "ON")) return true;
    if (eql(s, "OFF")) return false;
    return null;
}

fn showStat() void {
    io.writeLine("                 /-------------- Switches --------------\\");
    io.writeFmt(" CAPTURE. save-in-memory..... {s: <3}        CHECKSUM error check mode... {s}\r\n", .{ if (capture_on) "ON" else "OFF", if (!crc_on) "ON" else "OFF" });
    io.writeFmt(" EXTEND.. READ cmd extender.. {s: <3}        CRC..... error check mode... {s}\r\n", .{ if (extend_on) "ON" else "OFF", if (crc_on) "ON" else "OFF" });
    io.writeFmt(" SILENT.. READ cmd silencer.. {s: <3}        CIS..... Compuserve protocol {s}\r\n", .{ if (silent) "ON" else "OFF", if (cis_on) "ON" else "OFF" });
    io.writeFmt(" DECIMAL. input radix........ {s: <3}        XON..... T-file xon/xoff tst {s}\r\n", .{ if (!hex_mode) "ON" else "OFF", if (xon_on) "ON" else "OFF" });
    io.writeFmt(" HEX..... input radix........ {s: <3}        FILTER.. contrl char trap... {s}\r\n", .{ if (hex_mode) "ON" else "OFF", if (filter_on) "ON" else "OFF" });
    io.writeFmt(" BAK..... backup file create. {s: <3}        INITFILE (startup READ file) {s}\r\n", .{ if (bakfile) "ON" else "OFF", if (initfile) "ON" else "OFF" });
    io.writeFmt(" BELL.... console bell....... {s: <3}        DEBUG... T-mode hex display. {s}\r\n", .{ if (bell_on) "ON" else "OFF", if (debug_on) "ON" else "OFF" });
    io.writeLine("                 /------------- Characters -------------\\");
    io.writeFmt(" TRIGGER. {X:0>2}  CANCEL. {X:0>2}  ESC. {X:0>2}  SEP. {X:0>2}  COMMENT. {c}\r\n", .{ trigger, cancel_ch, esc_char, sep_char, comment_ch });
    io.writeLine("                 /--------------- Values ---------------\\");
    io.writeFmt(" REPLY {d}  RETRY {d}  RTIME {d}  ALERT {d}  CLOCK {d}  SEARCH {d}  PAGE {d}\r\n", .{
        reply_sec, retry_cnt, xmodem.rtime_sec, alert_cnt, clock_val, search_mode, page_len,
    });
    if (modem.onTcp()) {
        io.writeFmt(" WCHAR {d}  WLINE {d}  WECHO {d}  PEER {s}  {s}\r\n", .{
            wchar, wline, wecho_sec, net.peerText(), if (net.isTelnet()) "TELNET" else "TCP",
        });
    } else {
        io.writeFmt(" WCHAR {d}  WLINE {d}  WECHO {d}  BAUD {d}  CHANNEL {d}\r\n", .{
            wchar, wline, wecho_sec, modem.currentBaud(), modem.channel,
        });
    }
}

fn doStat(args: []const u8) void {
    var rest = args;
    const key = token(&rest);
    const val = token(&rest);
    if (key.len == 0) {
        showStat();
        return;
    }
    if (eql(key, "?")) {
        io.writeLine("BAKFILE BELL BUFFER CAPTURE CHECKSUM CIS CRC DEBUG DECIMAL");
        io.writeLine("ESC EXTEND FILTER HEX INITFILE QUEUE RUB SEARCH SEP SILENT");
        io.writeLine("REPLY RETRY RTIME WCHAR WLINE XON CHANNEL BAUD COMMENT");
        return;
    }
    if (eql(key, "SWITCH")) {
        io.writeLine("BAKFILE BELL CAPTURE CHECKSUM CIS CRC DEBUG DECIMAL EXTEND FILTER HEX INITFILE LF LIST PRECHO QUEUE RUB SILENT SODELAY SPLIT TAB TSTAMP WTECHO XLINE XON");
        return;
    }
    if (eql(key, "CHAR")) {
        io.writeLine("CANCEL COMMENT ESC SEP TRIGGER");
        return;
    }
    if (eql(key, "VAL") and val.len == 0) {
        io.writeLine("ALERT CLOCK PAGE REPLY RETRY RTIME SEARCH WCHAR WECHO WLINE");
        return;
    }
    if (starts(key, "CRC")) {
        if (onOff(val)) |v| {
            crc_on = v;
            xmodem.prefer_crc = v;
        }
        io.writeFmt("CRC {s}\r\n", .{if (crc_on) "ON" else "OFF"});
        return;
    }
    if (starts(key, "CHECK")) {
        if (onOff(val)) |v| {
            crc_on = !v;
            xmodem.prefer_crc = !v;
        }
        io.writeFmt("CHECKSUM {s}\r\n", .{if (!crc_on) "ON" else "OFF"});
        return;
    }
    if (starts(key, "CIS")) {
        if (onOff(val)) |v| {
            cis_on = v;
            cis.enabled = v;
        }
        io.writeFmt("CIS {s}\r\n", .{if (cis_on) "ON" else "OFF"});
        return;
    }
    if (starts(key, "SILENT")) {
        if (onOff(val)) |v| silent = v;
        io.writeFmt("SILENT {s}\r\n", .{if (silent) "ON" else "OFF"});
        return;
    }
    if (starts(key, "BELL")) {
        if (onOff(val)) |v| bell_on = v;
        io.writeFmt("BELL {s}\r\n", .{if (bell_on) "ON" else "OFF"});
        return;
    }
    if (starts(key, "BAK")) {
        if (onOff(val)) |v| {
            bakfile = v;
            xmodem.bakfile = v;
            ymodem.bakfile = v;
            zmodem.bakfile = v;
        }
        io.writeFmt("BAKFILE {s}\r\n", .{if (bakfile) "ON" else "OFF"});
        return;
    }
    if (starts(key, "FILTER")) {
        if (onOff(val)) |v| filter_on = v;
        io.writeFmt("FILTER {s}\r\n", .{if (filter_on) "ON" else "OFF"});
        return;
    }
    if (starts(key, "EXTEND")) {
        if (onOff(val)) |v| extend_on = v;
        io.writeFmt("EXTEND {s}\r\n", .{if (extend_on) "ON" else "OFF"});
        return;
    }
    if (starts(key, "INIT")) {
        if (onOff(val)) |v| initfile = v;
        io.writeFmt("INITFILE {s}\r\n", .{if (initfile) "ON" else "OFF"});
        return;
    }
    if (starts(key, "DEBUG")) {
        if (onOff(val)) |v| debug_on = v;
        io.writeFmt("DEBUG {s}\r\n", .{if (debug_on) "ON" else "OFF"});
        return;
    }
    if (starts(key, "HEX")) {
        if (onOff(val)) |v| hex_mode = v;
        io.writeFmt("HEX {s}\r\n", .{if (hex_mode) "ON" else "OFF"});
        return;
    }
    if (starts(key, "DEC")) {
        if (onOff(val)) |v| hex_mode = !v;
        io.writeFmt("DECIMAL {s}\r\n", .{if (!hex_mode) "ON" else "OFF"});
        return;
    }
    if (starts(key, "EXCL")) {
        if (onOff(val)) |v| exclude_sys = v;
        io.writeFmt("EXCLUDE {s}\r\n", .{if (exclude_sys) "ON" else "OFF"});
        return;
    }
    if (starts(key, "ERRID")) {
        if (onOff(val)) |v| errid = v;
        io.writeFmt("ERRID {s}\r\n", .{if (errid) "ON" else "OFF"});
        return;
    }
    if (starts(key, "QUEUE")) {
        if (onOff(val)) |v| queue_on = v;
        io.writeFmt("QUEUE {s}\r\n", .{if (queue_on) "ON" else "OFF"});
        return;
    }
    if (starts(key, "TSTAMP")) {
        if (onOff(val)) |v| tstamp = v;
        io.writeFmt("TSTAMP {s}\r\n", .{if (tstamp) "ON" else "OFF"});
        return;
    }
    if (starts(key, "WTECHO")) {
        if (onOff(val)) |v| wtecho = v;
        io.writeFmt("WTECHO {s}\r\n", .{if (wtecho) "ON" else "OFF"});
        return;
    }
    if (starts(key, "XON")) {
        if (onOff(val)) |v| xon_on = v;
        io.writeFmt("XON {s}\r\n", .{if (xon_on) "ON" else "OFF"});
        return;
    }
    if (starts(key, "XLINE")) {
        if (onOff(val)) |v| xline_on = v;
        io.writeFmt("XLINE {s}\r\n", .{if (xline_on) "ON" else "OFF"});
        return;
    }
    if (starts(key, "ESC")) {
        if (val.len != 0) {
            var tmp: [4]u8 = undefined;
            const n = expandCtrl(val, &tmp);
            if (n != 0) esc_char = tmp[0];
        }
        io.writeFmt("ESC {X:0>2}\r\n", .{esc_char});
        return;
    }
    if (starts(key, "SEP")) {
        if (val.len != 0) sep_char = val[0];
        io.writeFmt("SEP {c}\r\n", .{sep_char});
        return;
    }
    if (starts(key, "COMMENT")) {
        if (val.len != 0) comment_ch = val[0];
        io.writeFmt("COMMENT {c}\r\n", .{comment_ch});
        return;
    }
    if (starts(key, "TRIG")) {
        if (val.len == 0 or eql(val, "\"\"")) trigger = 0 else trigger = val[0];
        io.writeFmt("TRIGGER {X:0>2}\r\n", .{trigger});
        return;
    }
    if (starts(key, "BUFF")) {
        io.writeFmt("Capture {d} bytes\r\n", .{capture_written});
        return;
    }
    if (starts(key, "CAP")) {
        if (onOff(val)) |v| capture_on = v and capture_open;
        io.writeFmt("CAPTURE {s}\r\n", .{if (capture_on) "ON" else "OFF"});
        return;
    }
    if (starts(key, "SEARCH")) {
        if (val.len != 0) search_mode = @truncate(parseNum(val) orelse search_mode);
        io.writeFmt("SEARCH {d}\r\n", .{search_mode});
        return;
    }
    if (starts(key, "REPLY")) {
        if (val.len != 0) reply_sec = @truncate(parseNum(val) orelse reply_sec);
        io.writeFmt("REPLY {d}\r\n", .{reply_sec});
        return;
    }
    if (starts(key, "RETRY")) {
        if (val.len != 0) retry_cnt = @truncate(parseNum(val) orelse retry_cnt);
        io.writeFmt("RETRY {d}\r\n", .{retry_cnt});
        return;
    }
    if (starts(key, "RTIME")) {
        if (val.len != 0) xmodem.rtime_sec = @truncate(parseNum(val) orelse xmodem.rtime_sec);
        io.writeFmt("RTIME {d}\r\n", .{xmodem.rtime_sec});
        return;
    }
    if (starts(key, "PAGE")) {
        if (val.len != 0) page_len = @truncate(parseNum(val) orelse page_len);
        io.writeFmt("PAGE {d}\r\n", .{page_len});
        return;
    }
    if (starts(key, "WCHAR")) {
        if (val.len != 0) wchar = @truncate(parseNum(val) orelse wchar);
        io.writeFmt("WCHAR {d}\r\n", .{wchar});
        return;
    }
    if (starts(key, "WLINE")) {
        if (val.len != 0) wline = @truncate(parseNum(val) orelse wline);
        io.writeFmt("WLINE {d}\r\n", .{wline});
        return;
    }
    if (starts(key, "BAUD") or starts(key, "CHAN")) {
        doSet(args);
        return;
    }
    err("Unknown STAT variable");
}

fn doKey(args: []const u8) void {
    const a = restOf(args);
    if (a.len == 0) {
        var i: usize = 0;
        while (i < keys.len) : (i += 1) {
            if (keys[i].len == 0) continue;
            io.writeFmt("{c}={s}\r\n", .{ @as(u8, @intCast(i)), keys[i].text[0..keys[i].len] });
        }
        return;
    }
    if (a.len >= 2 and a[1] == '=' and a[0] < keys.len) {
        const k = a[0];
        var text = a[2..];
        if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') text = text[1 .. text.len - 1];
        var expanded: [64]u8 = undefined;
        const n = expandCtrl(text, &expanded);
        keys[k].len = @intCast(n);
        @memcpy(keys[k].text[0..n], expanded[0..n]);
        return;
    }
    err("KEY <c>=<string>");
}

fn doPhone(args: []const u8) void {
    const a = restOf(args);
    if (a.len == 0 or eql(a, "PHONEL") or eql(a, "L")) {
        showPhones("");
        return;
    }
    if (std.mem.indexOfScalar(u8, a, '=')) |eq| {
        const name = std.mem.trim(u8, a[0..eq], " \t");
        var rhs = std.mem.trim(u8, a[eq + 1 ..], " \t");
        const number = token(&rhs);
        const baud_tok = token(&rhs);
        const baud = std.fmt.parseInt(u32, baud_tok, 10) catch 0;
        setPhone(name, number, baud);
        return;
    }
    showPhones(a);
}

fn substRead(line: []const u8, params: []const []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < line.len and n < out.len) {
        if (line[i] == '{' and i + 2 < line.len and line[i + 1] >= '1' and line[i + 1] <= '9') {
            const idx = line[i + 1] - '1';
            var j = i + 2;
            var def: []const u8 = "";
            if (j < line.len and line[j] == ':') {
                j += 1;
                const start = j;
                while (j < line.len and line[j] != '}') j += 1;
                def = line[start..j];
            }
            if (j < line.len and line[j] == '}') {
                const src = if (idx < params.len and params[idx].len != 0) params[idx] else def;
                for (src) |ch| {
                    if (n < out.len) {
                        out[n] = ch;
                        n += 1;
                    }
                }
                i = j + 1;
                continue;
            }
        }
        out[n] = line[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}

fn doRead(args: []const u8) void {
    if (read_depth > 4) {
        err("READ nested too deep");
        return;
    }
    var rest = args;
    var spec_buf: [80]u8 = undefined;
    var spec = token(&rest);
    if (spec.len == 0) {
        err("No filename");
        return;
    }
    if (std.mem.indexOfScalar(u8, spec, '.') == null) {
        const n = @min(spec.len, spec_buf.len - 4);
        @memcpy(spec_buf[0..n], spec[0..n]);
        @memcpy(spec_buf[n .. n + 4], ".MEX");
        spec = spec_buf[0 .. n + 4];
    }
    var params: [9][]const u8 = .{ "", "", "", "", "", "", "", "", "" };
    var pc: usize = 0;
    while (pc < params.len) : (pc += 1) {
        const t = token(&rest);
        if (t.len == 0) break;
        params[pc] = t;
    }
    var file: disk.File = .{};
    if (!openSearch(spec, &file)) {
        io.writeFmt("File {s} not found\r\n", .{spec});
        return;
    }
    read_depth += 1;
    stop_read = false;
    var line_buf: [128]u8 = undefined;
    var subst_buf: [128]u8 = undefined;
    while (disk.readLine(&file, &line_buf)) |line| {
        const t = std.mem.trim(u8, line, " \t");
        if (t.len == 0 or t[0] == ';') continue;
        const cooked = substRead(t, &params, &subst_buf);
        if (!silent) {
            prompt();
            io.writeLine(cooked);
        }
        if (skip_next) {
            skip_next = false;
            continue;
        }
        _ = doLine(cooked);
        if (!running or stop_read) break;
        if (modem.consoleCtrlC()) break;
    }
    disk.close(&file);
    read_depth -= 1;
    stop_read = false;
    if (read_depth == 0) io.writeLine("READ terminated.");
}

fn secondaryAndName(args: []const u8) struct { opts: []const u8, name: []const u8 } {
    var rest = args;
    skipBlank(&rest);
    const first = token(&rest);
    if (first.len == 0) return .{ .opts = global_opts[0..global_len], .name = "" };
    if (std.mem.indexOfScalar(u8, first, '.') != null or first.len > 4) {
        return .{ .opts = global_opts[0..global_len], .name = first };
    }
    skipBlank(&rest);
    if (rest.len == 0 and allOptLetters(first)) {
        return .{ .opts = first, .name = "" };
    }
    if (rest.len == 0) return .{ .opts = global_opts[0..global_len], .name = first };
    return .{ .opts = first, .name = restOf(rest) };
}

fn allOptLetters(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (std.mem.indexOfScalar(u8, "ABDEKLQRSTVX", upper(ch)) == null) return false;
    }
    return true;
}

fn hasOpt(opts: []const u8, ch: u8) bool {
    for (opts) |c| if (upper(c) == ch) return true;
    for (global_opts[0..global_len]) |c| if (upper(c) == ch) return true;
    return false;
}

fn afterXfer(opts: []const u8) void {
    if (hasOpt(opts, 'E')) terminal(.remote, "");
    if (hasOpt(opts, 'T')) terminal(.none, "");
    if (hasOpt(opts, 'D') or hasOpt(opts, 'X')) modem.hangup();
    if (hasOpt(opts, 'X')) {
        running = false;
    }
}

fn protoName() []const u8 {
    return switch (proto) {
        .kermit => "Kermit",
        .ymodem => "YMODEM",
        .zmodem => "ZMODEM",
        .modem7 => "MODEM7",
    };
}

fn doSend(args: []const u8, force: ?Proto) void {
    if (!needModem()) return;
    modem.prepareTransfer();
    const p = secondaryAndName(args);
    xmodem.quiet = hasOpt(p.opts, 'Q');
    kermit.quiet = xmodem.quiet;
    ymodem.quiet = xmodem.quiet;
    zmodem.quiet = xmodem.quiet;
    xmodem.view = hasOpt(p.opts, 'V') or hasOpt(p.opts, 'S');
    ymodem.view = xmodem.view;
    zmodem.view = xmodem.view;
    xmodem.use_1k = hasOpt(p.opts, 'K');
    ymodem.use_1k = xmodem.use_1k;
    if (p.name.len == 0) {
        err("No filename");
        return;
    }
    const use = force orelse proto;
    switch (use) {
        .kermit => _ = kermit.sendFiles(p.name),
        .ymodem => _ = ymodem.sendBatch(p.name),
        .zmodem => _ = zmodem.sendBatch(p.name),
        .modem7 => {
            if (hasOpt(p.opts, 'B') or std.mem.indexOfScalar(u8, p.name, '*') != null or std.mem.indexOfScalar(u8, p.name, '?') != null) {
                _ = xmodem.sendBatch(p.name);
            } else {
                _ = xmodem.sendFile(p.name);
            }
        },
    }
    afterXfer(p.opts);
}

fn doRecv(args: []const u8, force: ?Proto) void {
    if (!needModem()) return;
    modem.prepareTransfer();
    const p = secondaryAndName(args);
    xmodem.quiet = hasOpt(p.opts, 'Q');
    kermit.quiet = xmodem.quiet;
    ymodem.quiet = xmodem.quiet;
    zmodem.quiet = xmodem.quiet;
    xmodem.view = hasOpt(p.opts, 'V') or hasOpt(p.opts, 'R');
    ymodem.view = xmodem.view;
    zmodem.view = xmodem.view;
    const use = force orelse proto;
    switch (use) {
        .kermit => _ = kermit.recvFiles(p.name),
        .ymodem => _ = ymodem.recvBatch(),
        .zmodem => _ = zmodem.recvBatch(),
        .modem7 => {
            if (hasOpt(p.opts, 'B') or p.name.len == 0) {
                _ = xmodem.recvBatch();
            } else {
                _ = xmodem.recvFile(p.name);
            }
        },
    }
    afterXfer(p.opts);
}

fn doSendout(args: []const u8) void {
    if (!needModem()) return;
    var text = restOf(args);
    if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') text = text[1 .. text.len - 1];
    var expanded: [128]u8 = undefined;
    const n = expandCtrl(text, &expanded);
    var tries: u8 = 0;
    while (tries < retry_cnt) : (tries += 1) {
        if (prefix_len != 0) modem.writeStr(prefix[0..prefix_len]);
        sendDelayed(expanded[0..n]);
        if (suffix_len != 0) modem.writeStr(suffix[0..suffix_len]);
        var waited: u16 = 0;
        const limit = @as(u16, reply_sec) * 50;
        var got = false;
        while (waited < limit) : (waited += 1) {
            if (modem.read()) |ch| {
                sys.cWrite(ch);
                got = true;
            } else _ = sys.pDelay(1);
        }
        ret_value = if (got or reply_sec == 0) 0 else 1;
        if (ret_value == 0) return;
        modem.write(cancel_ch);
        if (trigger != 0) {
            _ = modem.waitChar(@as(u16, wecho_sec) * 50);
        }
    }
    ret_value = 1;
}

fn doTime() void {
    var t: sys.TdosTime = .{};
    _ = sys.tGet(&t);
    const ymd = tdos.date.cpmDaysToYmd(t.days);
    io.writeFmt("{d:0>2}/{d:0>2}/{d} {d:0>2}:{d:0>2}:{d:0>2}\r\n", .{
        ymd.month, ymd.day, ymd.year, t.hour, t.min, t.sec,
    });
    ret_value = (@as(u16, t.hour) << 8) | t.min;
}

fn doWait(args: []const u8) void {
    var rest = args;
    const kind = token(&rest);
    const spec = token(&rest);
    while (true) {
        var t: sys.TdosTime = .{};
        _ = sys.tGet(&t);
        const ymd = tdos.date.cpmDaysToYmd(t.days);
        if (eql(kind, "TIME") and spec.len >= 5) {
            const hh = std.fmt.parseInt(u8, spec[0..2], 10) catch 0;
            const mm = std.fmt.parseInt(u8, spec[3..5], 10) catch 0;
            if (t.hour > hh or (t.hour == hh and t.min >= mm)) return;
        } else if (eql(kind, "DATE")) {
            io.writeFmt("Waiting for {s}, now {d}/{d}\r\n", .{ spec, ymd.month, ymd.day });
            return;
        } else return;
        if (modem.consoleCtrlC()) return;
        _ = sys.pDelay(50);
    }
}

fn doLog(args: []const u8, reset: bool) void {
    const a = restOf(args);
    if (a.len != 0) {
        var i: usize = 0;
        var user: ?u8 = null;
        var drv: ?u8 = null;
        if (a[0] >= '0' and a[0] <= '9') {
            user = a[0] - '0';
            i = 1;
            if (i < a.len and a[i] >= '0' and a[i] <= '9') {
                user = user.? * 10 + (a[i] - '0');
                i += 1;
            }
        }
        if (i < a.len and upper(a[i]) >= 'A' and upper(a[i]) <= 'P') {
            drv = upper(a[i]) - 'A';
        }
        if (user) |u| _ = sys.fUserNum(u);
        if (drv) |d| _ = sys.drvSet(d);
    }
    if (reset) {
        if (capture_open or read_depth != 0) {
            io.writeLine("Disk reset denied; drive/user logged");
        } else _ = sys.drvAllReset();
    }
}

fn looksLikeDu(cmd: []const u8) bool {
    if (cmd.len < 2 or cmd[cmd.len - 1] != ':') return false;
    var i: usize = 0;
    if (cmd[0] >= '0' and cmd[0] <= '9') {
        i = 1;
        if (i < cmd.len - 1 and cmd[i] >= '0' and cmd[i] <= '9') i += 1;
    }
    if (i < cmd.len - 1 and upper(cmd[i]) >= 'A' and upper(cmd[i]) <= 'P') i += 1;
    return i == cmd.len - 1;
}

fn doClone(args: []const u8) void {
    const name = if (args.len == 0) "MEX.CFG" else args;
    var file: disk.File = .{};
    if (!disk.create(name, &file)) {
        err("Can't create clone file");
        return;
    }
    var tmp: [80]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "CHANNEL {d}\r\nBAUD {d}\r\nCIS {s}\r\nCRC {s}\r\n", .{
        modem.channel, modem.currentBaud(), if (cis_on) "ON" else "OFF", if (crc_on) "ON" else "OFF",
    }) catch "";
    for (s) |ch| _ = disk.writeByte(&file, ch);
    disk.close(&file);
    io.writeFmt("Cloned to {s}\r\n", .{name});
}

fn doSkipIf(args: []const u8) void {
    var rest = args;
    var op: u8 = '=';
    skipBlank(&rest);
    if (rest.len != 0 and (rest[0] == '=' or rest[0] == '!' or rest[0] == '>' or rest[0] == '<')) {
        op = rest[0];
        rest = rest[1..];
    }
    const num = parseNum(token(&rest)) orelse 0;
    skip_next = switch (op) {
        '!' => ret_value != num,
        '>' => num > ret_value,
        '<' => num < ret_value,
        else => ret_value == num,
    };
}

fn doCommand(line_in: []const u8) bool {
    const line = std.mem.trim(u8, line_in, " \t\r\n");
    if (line.len == 0) return true;
    if (line[0] == ';') return true;
    if (line[0] == '*') return doCommand(line[1..]);
    stop.clear();

    var rest = line;
    const cmd = token(&rest);
    const args = restOf(rest);

    if (looksLikeDu(cmd) and args.len == 0) {
        doLog(cmd, false);
        return true;
    }

    if (cmd.len == 1) {
        switch (upper(cmd[0])) {
            'T' => {
                const p = secondaryAndName(args);
                if (p.name.len != 0) openCapture(p.name, hasOpt(p.opts, 'A'));
                terminal(if (hasOpt(p.opts, 'L')) .local else if (hasOpt(p.opts, 'E')) .remote else .none, "");
                return true;
            },
            'E' => {
                terminal(.remote, args);
                return true;
            },
            'L' => {
                terminal(.local, args);
                return true;
            },
            'S' => {
                doSend(line[1..], null);
                return true;
            },
            'R' => {
                doRecv(line[1..], null);
                return true;
            },
            '?' => {
                help.listTopics();
                return true;
            },
            else => {},
        }
    }

    if (cmd.len >= 2 and (upper(cmd[1]) == 'S' or upper(cmd[1]) == 'R')) {
        const force: ?Proto = switch (upper(cmd[0])) {
            'K' => .kermit,
            'M' => .modem7,
            'Y' => .ymodem,
            'Z' => .zmodem,
            else => null,
        };
        if (force) |f| {
            if (upper(cmd[1]) == 'S') doSend(if (cmd.len > 2) line[2..] else args, f) else doRecv(if (cmd.len > 2) line[2..] else args, f);
            return true;
        }
    }

    if (eql(cmd, "BYE") or eql(cmd, "CPM") or eql(cmd, "EXIT") or eql(cmd, "SYSTEM") or eql(cmd, "DOS")) {
        if (capture_open) writeCapture();
        running = false;
        return false;
    }
    if (eql(cmd, "HELP")) {
        help.show(args);
        return true;
    }
    if (eql(cmd, "CALL") or eql(cmd, "CAL")) {
        doCall(args, true);
        return true;
    }
    if (eql(cmd, "DIAL")) {
        doCall(args, false);
        return true;
    }
    if (eql(cmd, "PHONE")) {
        doPhone(args);
        return true;
    }
    if (eql(cmd, "SET")) {
        doSet(args);
        return true;
    }
    if (eql(cmd, "SSET")) {
        doSset(args);
        return true;
    }
    if (eql(cmd, "STAT")) {
        doStat(args);
        return true;
    }
    if (eql(cmd, "DIR")) {
        doDir(args);
        return true;
    }
    if (eql(cmd, "ERA")) {
        doEra(args);
        return true;
    }
    if (eql(cmd, "TYPE")) {
        doType(args);
        return true;
    }
    if (eql(cmd, "READ")) {
        doRead(args);
        return true;
    }
    if (eql(cmd, "KEY") or eql(cmd, "KEYS")) {
        doKey(args);
        return true;
    }
    if (eql(cmd, "LOAD")) {
        if (endsWithIgnore(args, ".PHN")) loadPhones(args) else if (endsWithIgnore(args, ".KEY")) loadKeys(args) else if (endsWithIgnore(args, ".OVR")) {
            io.writeLine("TurboDOS comm-channel and Hayes overlays are built in");
        } else err("LOAD needs .PHN, .KEY or .OVR");
        return true;
    }
    if (eql(cmd, "SAVE")) {
        if (endsWithIgnore(args, ".PHN")) savePhones(args) else if (endsWithIgnore(args, ".KEY")) saveKeys(args) else err("SAVE needs .PHN or .KEY");
        return true;
    }
    if (eql(cmd, "PREFIX")) {
        if (args.len == 0) {
            io.writeFmt("PREFIX {s}\r\n", .{prefix[0..prefix_len]});
            return true;
        }
        var text = args;
        if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') text = text[1 .. text.len - 1];
        prefix_len = @intCast(expandCtrl(text, &prefix));
        return true;
    }
    if (eql(cmd, "SUFFIX")) {
        if (args.len == 0) {
            io.writeFmt("SUFFIX len {d}\r\n", .{suffix_len});
            return true;
        }
        var text = args;
        if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') text = text[1 .. text.len - 1];
        suffix_len = @intCast(expandCtrl(text, &suffix));
        return true;
    }
    if (eql(cmd, "DSC") or eql(cmd, "DISC")) {
        const tcp = modem.onTcp();
        modem.hangup();
        io.writeLine(if (tcp) "Disconnected" else "Disconnecting...");
        return true;
    }
    if (eql(cmd, "CLS")) {
        io.writeStr("\x1A");
        return true;
    }
    if (eql(cmd, "SLEEP")) {
        const secs = parseNum(args) orelse 1;
        var i: u32 = 0;
        while (i < @as(u32, secs) * 50) : (i += 1) {
            if (modem.consoleCtrlC()) break;
            _ = sys.pDelay(1);
        }
        return true;
    }
    if (eql(cmd, "TERM")) {
        openCapture(args, false);
        return true;
    }
    if (eql(cmd, "TERMA")) {
        openCapture(args, true);
        return true;
    }
    if (eql(cmd, "WRT")) {
        writeCapture();
        return true;
    }
    if (eql(cmd, "DEL")) {
        if (capture_open) {
            disk.close(&capture_file);
            _ = disk.delete(capture_name[0..capture_name_len]);
        }
        capture_open = false;
        capture_on = false;
        capture_len = 0;
        capture_written = 0;
        io.writeLine("TERM file discarded");
        return true;
    }
    if (eql(cmd, "SENDOUT")) {
        doSendout(args);
        return true;
    }
    if (eql(cmd, "TRANSMIT")) {
        var r = args;
        const name = token(&r);
        const dly = token(&r);
        if (!needModem()) return true;
        modem.prepareTransfer();
        sendAscii(name, eql(dly, "S"));
        return true;
    }
    if (eql(cmd, "BELL")) {
        const n = parseNum(args) orelse 1;
        var i: u16 = 0;
        while (i < n) : (i += 1) sys.cWrite(7);
        return true;
    }
    if (eql(cmd, "ID")) {
        if (args.len != 0) {
            var text = args;
            if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') text = text[1 .. text.len - 1];
            id_len = @intCast(@min(text.len, id.len));
            @memcpy(id[0..id_len], text[0..id_len]);
        }
        return true;
    }
    if (eql(cmd, "COLD")) {
        phone_count = 0;
        keys = @splat(.{});
        io.writeLine("COLD start");
        return true;
    }
    if (eql(cmd, "CLONE")) {
        doClone(args);
        return true;
    }
    if (eql(cmd, "LOG")) {
        doLog(args, true);
        return true;
    }
    if (eql(cmd, "ALT")) {
        doLog(args, false);
        alt_drv = curDrive();
        alt_user = curUser();
        io.writeFmt("ALT {c}{d}\r\n", .{ @as(u8, 'A') + alt_drv, alt_user });
        return true;
    }
    if (eql(cmd, "REN")) {
        var r = args;
        const old = token(&r);
        const new = token(&r);
        if (old.len == 0 or new.len == 0) err("REN old new") else if (!disk.rename(old, new)) err("Can't rename");
        return true;
    }
    if (eql(cmd, "PROTO")) {
        if (args.len != 0) {
            proto = switch (upper(args[0])) {
                'K' => .kermit,
                'Y' => .ymodem,
                'Z' => .zmodem,
                else => .modem7,
            };
        }
        io.writeFmt("PROTO {s}\r\n", .{protoName()});
        return true;
    }
    if (eql(cmd, "GLOBAL")) {
        global_len = @intCast(@min(args.len, global_opts.len));
        @memcpy(global_opts[0..global_len], args[0..global_len]);
        cis.view = hasOpt(global_opts[0..global_len], 'V');
        io.writeFmt("GLOBAL {s}\r\n", .{global_opts[0..global_len]});
        return true;
    }
    if (eql(cmd, "VIEW")) {
        for (capture[0..capture_len]) |ch| {
            if (ch == '\n') io.writeStr("\r\n") else if (ch != '\r') sys.cWrite(ch);
        }
        io.writeStr("\r\n");
        return true;
    }
    if (eql(cmd, "TIME")) {
        doTime();
        return true;
    }
    if (eql(cmd, "WAIT")) {
        doWait(args);
        return true;
    }
    if (eql(cmd, "VALUE") or eql(cmd, "VAL")) {
        ret_value = parseNum(args) orelse 0;
        return true;
    }
    if (eql(cmd, "PUSH")) {
        ret_stack = ret_value;
        return true;
    }
    if (eql(cmd, "POP")) {
        ret_value = ret_stack;
        return true;
    }
    if (eql(cmd, "SKIPIF")) {
        doSkipIf(args);
        return true;
    }
    if (eql(cmd, "STOP")) {
        stop_read = true;
        return true;
    }
    if (eql(cmd, "KS") or eql(cmd, "KPUT")) {
        doSend(args, .kermit);
        return true;
    }
    if (eql(cmd, "KR")) {
        doRecv(args, .kermit);
        return true;
    }
    if (eql(cmd, "YS")) {
        doSend(args, .ymodem);
        return true;
    }
    if (eql(cmd, "YR")) {
        doRecv(args, .ymodem);
        return true;
    }
    if (eql(cmd, "ZS")) {
        doSend(args, .zmodem);
        return true;
    }
    if (eql(cmd, "ZR")) {
        doRecv(args, .zmodem);
        return true;
    }
    if (eql(cmd, "KGET")) {
        if (!needModem()) return true;
        modem.prepareTransfer();
        _ = kermit.getRemote(args);
        return true;
    }
    if (eql(cmd, "KBYE")) {
        _ = kermit.serverCmd('L', "");
        return true;
    }
    if (eql(cmd, "KFIN")) {
        _ = kermit.serverCmd('F', "");
        return true;
    }
    if (eql(cmd, "KLOG")) {
        _ = kermit.serverCmd('I', args);
        return true;
    }
    if (eql(cmd, "KSET")) {
        io.writeFmt("KSET {s}\r\n", .{args});
        return true;
    }
    if (eql(cmd, "INSTALL")) {
        io.writeLine("Optional MEX modules are built in on this system");
        return true;
    }

    if (cmd.len > 1 and allOptLetters(cmd[1..])) {
        switch (upper(cmd[0])) {
            'T' => {
                const p = secondaryAndName(line[1..]);
                if (p.name.len != 0) openCapture(p.name, hasOpt(p.opts, 'A'));
                terminal(if (hasOpt(p.opts, 'L')) .local else if (hasOpt(p.opts, 'E')) .remote else .none, "");
                return true;
            },
            'S' => {
                doSend(line[1..], null);
                return true;
            },
            'R' => {
                doRecv(line[1..], null);
                return true;
            },
            else => {},
        }
    }

    if (extend_on) {
        doRead(line);
        return true;
    }
    err("Unknown Command");
    return true;
}

fn endsWithIgnore(s: []const u8, suf: []const u8) bool {
    if (s.len < suf.len) return false;
    return eql(s[s.len - suf.len ..], suf);
}

fn doLine(line_in: []const u8) bool {
    var start: usize = 0;
    var i: usize = 0;
    var in_quote = false;
    while (i <= line_in.len) : (i += 1) {
        if (i < line_in.len and line_in[i] == '"') in_quote = !in_quote;
        if (i == line_in.len or (!in_quote and line_in[i] == sep_char)) {
            const part = std.mem.trim(u8, line_in[start..i], " \t");
            if (part.len != 0) {
                if (!doCommand(part)) return false;
            }
            start = i + 1;
            if (!running) return false;
        }
    }
    return true;
}

fn banner() void {
    io.writeLine("MEX+ (Modem EXecutive) V1.65  TurboDOS-Zig");
    io.writeLine("NightOwl Software / Ron Fowler command set");
    if (modem.uartPresent()) {
        io.writeFmt("For TurboDOS, Comm Channel {d}, {d} baud\r\n", .{ modem.channel, modem.currentBaud() });
    } else {
        io.writeLine("For TurboDOS, TCP: CALL an address such as 10.0.0.1:23");
    }
    io.writeLine("(for aid, type HELP or \"?\")");
}

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    var first = true;
    var cmd_tail: [128]u8 = undefined;
    var cmd_len: usize = 0;
    while (tdos.args.nextToken(&rest)) |tok| {
        if (first) {
            first = false;
            if (tok.len != 0 and tok[0] >= '0' and tok[0] <= '9' and tok.len <= 2) {
                modem.channel = std.fmt.parseInt(u8, tok, 10) catch 0;
                continue;
            }
        }
        if (cmd_len != 0 and cmd_len < cmd_tail.len) {
            cmd_tail[cmd_len] = ' ';
            cmd_len += 1;
        }
        const n = @min(tok.len, cmd_tail.len - cmd_len);
        @memcpy(cmd_tail[cmd_len .. cmd_len + n], tok[0..n]);
        cmd_len += n;
    }
    modem.tryClaim();
    modem.dtrOn();
    banner();
    if (initfile and disk.exists("MEX.INI")) doRead("MEX.INI");
    if (cmd_len != 0) _ = doLine(cmd_tail[0..cmd_len]);

    var line_buf: [130]u8 = undefined;
    while (running) {
        prompt();
        line_buf = @splat(0);
        line_buf[0] = 127;
        _ = sys.cReadStr(&line_buf);
        const line = io.parseReadStrBuf(&line_buf) orelse continue;
        _ = doLine(line);
    }
    modem.release();
    io.writeLine("++ Exit to system ++");
    return 0;
}
