//! 8.3 files through FCBs, so MEX works on CP/M, tdfsd and FAT drives.

const tdos = @import("libtdos");

const sys = tdos.sys;

pub var dma: [128]u8 = @splat(0);

pub const File = struct {
    fcb: [36]u8 = @splat(0),
    hold: [128]u8 = @splat(0x1A),
    open: bool = false,
    rec: u8 = 0,
    rec_len: u8 = 0,
    writing: bool = false,
    eof: bool = false,
};

pub fn setDma() void {
    _ = sys.fDmaOff(&dma);
}

pub fn parse(spec: []const u8) ?[36]u8 {
    const parsed = tdos.path.parseFcb(spec) catch return null;
    if (!parsed.has_name or parsed.has_wild) return null;
    return parsed.fcb;
}

pub fn parseWild(spec: []const u8) ?[36]u8 {
    const parsed = tdos.path.parseFcb(if (spec.len == 0) "*.*" else spec) catch return null;
    if (!parsed.has_name) return null;
    return parsed.fcb;
}

pub fn exists(spec: []const u8) bool {
    var fcb = parse(spec) orelse return false;
    setDma();
    const ok = sys.fOpen(&fcb) < 4;
    if (ok) _ = sys.fClose(&fcb);
    return ok;
}

pub fn openRead(spec: []const u8, file: *File) bool {
    file.* = .{};
    file.fcb = parse(spec) orelse return false;
    setDma();
    if (sys.fOpen(&file.fcb) >= 4) return false;
    file.open = true;
    file.fcb[32] = 0;
    return true;
}

/// Record count times 128, as YM.COM reported the YMODEM length field.
pub fn byteSize(file: *File) u32 {
    if (!file.open) return 0;
    setDma();
    _ = sys.fSize(&file.fcb);
    const recs = @as(u32, file.fcb[33]) | (@as(u32, file.fcb[34]) << 8) | (@as(u32, file.fcb[35]) << 16);
    file.fcb[32] = 0;
    file.rec = 0;
    file.rec_len = 0;
    file.eof = false;
    return recs * 128;
}

pub fn create(spec: []const u8, file: *File) bool {
    file.* = .{};
    file.fcb = parse(spec) orelse return false;
    setDma();
    _ = sys.fDelete(&file.fcb);
    file.fcb = parse(spec) orelse return false;
    if (sys.fMake(&file.fcb) >= 4) return false;
    file.open = true;
    file.writing = true;
    file.fcb[32] = 0;
    @memset(&file.hold, 0x1A);
    return true;
}

pub fn close(file: *File) void {
    if (!file.open) return;
    if (file.writing) _ = flush(file);
    setDma();
    _ = sys.fClose(&file.fcb);
    file.open = false;
}

pub fn readByte(file: *File) ?u8 {
    if (!file.open or file.eof or file.writing) return null;
    if (file.rec >= file.rec_len) {
        setDma();
        if (sys.fReadSeq(&file.fcb) != 0) {
            file.eof = true;
            return null;
        }
        file.hold = dma;
        file.rec = 0;
        file.rec_len = 128;
    }
    const ch = file.hold[file.rec];
    file.rec += 1;
    return ch;
}

pub fn writeByte(file: *File, ch: u8) bool {
    if (!file.open or !file.writing) return false;
    file.hold[file.rec] = ch;
    file.rec += 1;
    if (file.rec == 128) {
        setDma();
        dma = file.hold;
        if (sys.fWriteSeq(&file.fcb) != 0) return false;
        file.rec = 0;
        @memset(&file.hold, 0x1A);
    }
    return true;
}

pub fn flush(file: *File) bool {
    if (!file.open or !file.writing) return false;
    if (file.rec == 0) return true;
    setDma();
    @memset(&dma, 0x1A);
    @memcpy(dma[0..file.rec], file.hold[0..file.rec]);
    if (sys.fWriteSeq(&file.fcb) != 0) return false;
    file.rec = 0;
    @memset(&file.hold, 0x1A);
    return true;
}

pub fn readRecord(file: *File, buf: *[128]u8) bool {
    if (!file.open or file.writing) return false;
    setDma();
    if (sys.fReadSeq(&file.fcb) != 0) return false;
    buf.* = dma;
    return true;
}

pub fn writeRecord(file: *File, buf: *const [128]u8) bool {
    if (!file.open or !file.writing) return false;
    setDma();
    dma = buf.*;
    return sys.fWriteSeq(&file.fcb) == 0;
}

pub fn bakName(spec: []const u8, out: *[16]u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < spec.len and spec[i] != '.' and n < 12) : (i += 1) {
        out[n] = spec[i];
        n += 1;
    }
    const bak = ".BAK";
    @memcpy(out[n .. n + 4], bak);
    return out[0 .. n + 4];
}

pub fn makeBak(spec: []const u8) void {
    if (!exists(spec)) return;
    var bak_buf: [16]u8 = undefined;
    const bak = bakName(spec, &bak_buf);
    _ = delete(bak);
    _ = rename(spec, bak);
}

pub fn delete(spec: []const u8) bool {
    var fcb = parseWild(spec) orelse return false;
    setDma();
    return sys.fDelete(&fcb) < 4;
}

pub fn rename(old: []const u8, new: []const u8) bool {
    var fcb = parse(old) orelse return false;
    const dest = parse(new) orelse return false;
    @memcpy(fcb[16..28], dest[0..12]);
    setDma();
    return sys.fRename(&fcb) < 4;
}

pub fn nameFromDir(entry: *const [32]u8, out: *[12]u8) []const u8 {
    var n: usize = 0;
    var i: usize = 1;
    while (i <= 8) : (i += 1) {
        const ch = entry[i] & 0x7F;
        if (ch == ' ') break;
        out[n] = ch;
        n += 1;
    }
    var ext_len: usize = 0;
    i = 9;
    while (i <= 11) : (i += 1) {
        if ((entry[i] & 0x7F) != ' ') ext_len = i - 8;
    }
    if (ext_len > 0) {
        out[n] = '.';
        n += 1;
        i = 0;
        while (i < ext_len) : (i += 1) {
            out[n] = entry[9 + i] & 0x7F;
            n += 1;
        }
    }
    return out[0..n];
}

pub fn forEach(spec: []const u8, ctx: anytype, comptime visit: fn (@TypeOf(ctx), []const u8) bool) void {
    var fcb = parseWild(spec) orelse return;
    setDma();
    var code = sys.fSearchFirst(&fcb);
    while (code < 4) {
        const slot = @as(usize, code) * 32;
        var name_buf: [12]u8 = undefined;
        const name = nameFromDir(dma[slot..][0..32], &name_buf);
        if (!visit(ctx, name)) return;
        setDma();
        code = sys.fSearchNext(&fcb);
    }
}

pub fn readLine(file: *File, buf: []u8) ?[]const u8 {
    var n: usize = 0;
    while (readByte(file)) |ch| {
        if (ch == 0x1A) {
            if (n == 0) return null;
            break;
        }
        if (ch == '\r') continue;
        if (ch == '\n') break;
        if (n < buf.len) {
            buf[n] = ch;
            n += 1;
        }
    } else if (n == 0) return null;
    return buf[0..n];
}
