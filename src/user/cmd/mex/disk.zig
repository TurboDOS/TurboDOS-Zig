//! Files for MEX: 8.3 names, `/` paths on FATDIR drives, and exact lengths
//! through T-44, T-45, T-48 and T-49 where the drive has them.

const std = @import("std");
const tdos = @import("libtdos");

const sys = tdos.sys;

pub var dma: [128]u8 = @splat(0);
/// When false, a complete receive leaves an older file of that name.
pub var replace: bool = true;
/// Received files that gave way to an older one, because `replace` is off.
pub var left_out: u32 = 0;

pub const File = struct {
    fcb: [36]u8 = @splat(0),
    hold: [128]u8 = @splat(0x1A),
    open: bool = false,
    rec: u8 = 0,
    rec_len: u8 = 0,
    writing: bool = false,
    eof: bool = false,
    exact: bool = false,
    left: u32 = 0,
    written: u32 = 0,
    saved: tdos.tdos.SavedCwd = .{},
};

const Spec = struct {
    fcb: [36]u8,
    drv: u8,
    dir: []const u8,
    leaf: []const u8,
};

pub fn setDma() void {
    _ = sys.fDmaOff(&dma);
}

fn parseSpec(spec: []const u8, wild: bool) ?Spec {
    const sp = tdos.path.splitDirAndLeaf(spec) catch return null;
    if (sp.leaf.len == 0) return null;
    const parsed = tdos.path.parseFcb(sp.leaf) catch return null;
    if (!parsed.has_name) return null;
    if (!wild and parsed.has_wild) return null;
    var fcb = parsed.fcb;
    const drv = sp.drive orelse sys.drvGet();
    fcb[0] = drv + 1;
    return .{ .fcb = fcb, .drv = drv, .dir = sp.dir_path, .leaf = sp.leaf };
}

fn enter(spec: Spec, saved: *tdos.tdos.SavedCwd) bool {
    if (spec.dir.len == 0) return true;
    const caps = tdos.fs_cap.probeDrive(spec.drv);
    const user = sys.fUserNum(0xFF);
    if (!caps.has_fatdir or (user != 0 and caps.kind != .fat)) return false;
    return saved.enter(spec.drv, spec.dir);
}

pub fn leaf(spec: []const u8) []const u8 {
    const parsed = parseSpec(spec, true) orelse return spec;
    return parsed.leaf;
}

pub fn parse(spec: []const u8) ?[36]u8 {
    const parsed = parseSpec(spec, false) orelse return null;
    return parsed.fcb;
}

pub fn parseWild(spec: []const u8) ?[36]u8 {
    const parsed = parseSpec(if (spec.len == 0) "*.*" else spec, true) orelse return null;
    return parsed.fcb;
}

fn resetSeq(file: *File) void {
    file.fcb[12] = 0;
    file.fcb[14] = 0;
    file.fcb[32] = 0;
    file.rec = 0;
    file.rec_len = 0;
    file.eof = false;
}

fn takeLen(fcb: *[36]u8) u32 {
    return std.mem.readInt(u32, fcb[32..36], .little);
}

fn putLen(fcb: *[36]u8, n: u32) void {
    std.mem.writeInt(u32, fcb[32..36], n, .little);
}

pub fn rewind(file: *File) void {
    if (!file.open or file.writing) return;
    resetSeq(file);
    if (file.exact) {
        file.left = file.written;
    }
}

pub fn exists(spec: []const u8) bool {
    var file: File = .{};
    if (!openRead(spec, &file)) return false;
    close(&file);
    return true;
}

pub fn openRead(spec: []const u8, file: *File) bool {
    file.* = .{};
    const parsed = parseSpec(spec, false) orelse return false;
    if (!enter(parsed, &file.saved)) return false;
    file.fcb = parsed.fcb;
    setDma();
    file.fcb[32] = 1; // T-44 open read-only, exact length
    if (sys.tdosOpenLen(&file.fcb) == 0) {
        file.exact = true;
        file.left = takeLen(&file.fcb);
        file.written = file.left;
        resetSeq(file);
    } else {
        resetSeq(file);
        file.fcb[6] |= 0x80;
        if (sys.fOpen(&file.fcb) >= 4) {
            file.saved.restore();
            return false;
        }
        resetSeq(file);
    }
    file.open = true;
    return true;
}

/// Exact length from T-49, or the record count times 128.
pub fn byteSize(file: *File) u32 {
    if (!file.open) return 0;
    if (file.exact) return file.written;
    setDma();
    if (sys.tdosGetLen(&file.fcb) == 0) {
        const n = takeLen(&file.fcb);
        resetSeq(file);
        file.exact = true;
        file.left = n;
        file.written = n;
        return n;
    }
    setDma();
    _ = sys.fSize(&file.fcb);
    const recs = @as(u32, file.fcb[33]) | (@as(u32, file.fcb[34]) << 8) | (@as(u32, file.fcb[35]) << 16);
    resetSeq(file);
    return recs * 128;
}

fn makeNew(parsed: Spec, file: *File) bool {
    file.fcb = parsed.fcb;
    setDma();
    _ = sys.fDelete(&file.fcb);
    file.fcb = parsed.fcb;
    if (sys.tdosMakeLen(&file.fcb) == 0) {
        file.exact = true;
    } else {
        file.fcb = parsed.fcb;
        if (sys.fMake(&file.fcb) >= 4) return false;
        file.exact = false;
    }
    resetSeq(file);
    file.open = true;
    file.writing = true;
    file.written = 0;
    @memset(&file.hold, 0);
    return true;
}

pub fn create(spec: []const u8, file: *File) bool {
    file.* = .{};
    const parsed = parseSpec(spec, false) orelse return false;
    if (!enter(parsed, &file.saved)) return false;
    if (!makeNew(parsed, file)) {
        file.saved.restore();
        return false;
    }
    return true;
}

/// Opens an existing file at its end, or creates it.
pub fn openAppend(spec: []const u8, file: *File) bool {
    if (!exists(spec)) return create(spec, file);
    file.* = .{};
    const parsed = parseSpec(spec, false) orelse return false;
    if (!enter(parsed, &file.saved)) return false;
    file.fcb = parsed.fcb;
    resetSeq(file);
    setDma();
    if (sys.fOpen(&file.fcb) >= 4) {
        file.saved.restore();
        return false;
    }
    file.open = true;
    const size = byteSize(file);
    file.written = size;
    if (size != 0 and !lastRecord(file, size)) {
        close(file);
        return false;
    }
    file.writing = true;
    return true;
}

/// Goes to the end. What the last record holds already is written again with what follows.
fn lastRecord(file: *File, size: u32) bool {
    file.fcb[33..36].* = .{
        @truncate((size - 1) >> 7), @truncate((size - 1) >> 15), @truncate((size - 1) >> 23),
    };
    setDma();
    // The next sequential call is for the same record.
    if (sys.fReadRand(&file.fcb) != 0) return false;
    var used: usize = (size - 1) % 128 + 1;
    if (!file.exact) used = std.mem.indexOfScalar(u8, &dma, 0x1A) orelse 128;
    file.written = size - @as(u32, @intCast((size - 1) % 128 + 1)) + @as(u32, @intCast(used));
    if (used == 128) return sys.fReadSeq(&file.fcb) == 0;
    @memcpy(file.hold[0..used], dma[0..used]);
    @memset(file.hold[used..], 0);
    file.rec = @intCast(used);
    return true;
}

/// A file that is being received has the type $$$, so that an older one of its name
/// stays until the new one is complete.
pub fn createTemp(spec: []const u8, file: *File) bool {
    var buf: [80]u8 = undefined;
    return create(withType(spec, ".$$$", &buf), file);
}

pub fn discardTemp(spec: []const u8, file: *File) void {
    close(file);
    var buf: [80]u8 = undefined;
    _ = delete(withType(spec, ".$$$", &buf));
}

/// The file is complete: it gets the name `dest`, in place of an older one. `dest` has
/// the name and the directory of `spec`.
pub fn keepTemp(spec: []const u8, dest: []const u8, file: *File, bak: bool) bool {
    close(file);
    var buf: [80]u8 = undefined;
    const temp = withType(spec, ".$$$", &buf);
    if (std.ascii.eqlIgnoreCase(temp, dest)) return true;
    if (bak) makeBak(dest) else if (exists(dest)) {
        if (!replace) {
            _ = delete(temp);
            left_out += 1;
            return true;
        }
        _ = delete(dest);
    }
    if (rename(temp, dest)) return true;
    tdos.io.writeFmt("Can't replace {s}, the new file is {s}\r\n", .{ dest, temp });
    return false;
}

pub fn close(file: *File) void {
    if (!file.open) {
        file.saved.restore();
        return;
    }
    if (file.writing) _ = flush(file);
    if (file.writing and file.exact) {
        putLen(&file.fcb, file.written);
        setDma();
        _ = sys.tdosSetLen(&file.fcb);
    }
    setDma();
    _ = sys.fClose(&file.fcb);
    file.open = false;
    file.saved.restore();
}

pub fn readByte(file: *File) ?u8 {
    if (!file.open or file.eof or file.writing) return null;
    if (file.exact and file.left == 0) {
        file.eof = true;
        return null;
    }
    if (file.rec >= file.rec_len) {
        setDma();
        if (sys.fReadSeq(&file.fcb) != 0) {
            file.eof = true;
            return null;
        }
        file.hold = dma;
        file.rec = 0;
        file.rec_len = 128;
        if (file.exact and file.left < 128) file.rec_len = @intCast(file.left);
    }
    const ch = file.hold[file.rec];
    file.rec += 1;
    if (file.exact) file.left -= 1;
    return ch;
}

pub fn writeByte(file: *File, ch: u8) bool {
    if (!file.open or !file.writing) return false;
    file.hold[file.rec] = ch;
    file.rec += 1;
    file.written += 1;
    if (file.rec == 128) {
        setDma();
        dma = file.hold;
        if (sys.fWriteSeq(&file.fcb) != 0) return false;
        file.rec = 0;
        @memset(&file.hold, 0);
    }
    return true;
}

pub fn flush(file: *File) bool {
    if (!file.open or !file.writing) return false;
    if (file.rec == 0) return true;
    setDma();
    @memset(&dma, if (file.exact) 0 else 0x1A);
    @memcpy(dma[0..file.rec], file.hold[0..file.rec]);
    if (sys.fWriteSeq(&file.fcb) != 0) return false;
    file.rec = 0;
    @memset(&file.hold, 0);
    return true;
}

pub fn readRecord(file: *File, buf: *[128]u8) bool {
    if (!file.open or file.writing) return false;
    if (file.exact and file.left == 0) return false;
    setDma();
    if (sys.fReadSeq(&file.fcb) != 0) return false;
    buf.* = dma;
    if (file.exact) {
        if (file.left < 128) {
            @memset(buf[file.left..], 0);
            file.left = 0;
        } else file.left -= 128;
    }
    return true;
}

pub fn writeRecord(file: *File, buf: *const [128]u8) bool {
    if (!file.open or !file.writing) return false;
    setDma();
    dma = buf.*;
    if (sys.fWriteSeq(&file.fcb) != 0) return false;
    file.written += 128;
    return true;
}

fn withType(spec: []const u8, comptime typ: *const [4]u8, out: *[80]u8) []const u8 {
    const leaf_name = leaf(spec);
    const stem = std.mem.indexOfScalar(u8, leaf_name, '.') orelse leaf_name.len;
    const n = @min(spec.len - leaf_name.len + stem, out.len - typ.len);
    @memcpy(out[0..n], spec[0..n]);
    @memcpy(out[n..][0..typ.len], typ);
    return out[0 .. n + typ.len];
}

pub fn makeBak(spec: []const u8) void {
    if (!exists(spec)) return;
    var bak_buf: [80]u8 = undefined;
    const bak = withType(spec, ".BAK", &bak_buf);
    _ = delete(bak);
    _ = rename(spec, bak);
}

pub fn delete(spec: []const u8) bool {
    const parsed = parseSpec(spec, true) orelse return false;
    var saved: tdos.tdos.SavedCwd = .{};
    if (!enter(parsed, &saved)) return false;
    defer saved.restore();
    var fcb = parsed.fcb;
    setDma();
    return sys.fDelete(&fcb) < 4;
}

pub fn rename(old: []const u8, new: []const u8) bool {
    const src = parseSpec(old, false) orelse return false;
    const dst = parseSpec(new, false) orelse return false;
    var saved: tdos.tdos.SavedCwd = .{};
    if (!enter(src, &saved)) return false;
    defer saved.restore();
    var fcb = src.fcb;
    @memcpy(fcb[16..28], dst.fcb[0..12]);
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

pub fn forEach(spec_in: []const u8, ctx: anytype, comptime visit: fn (@TypeOf(ctx), []const u8) bool) void {
    const spec = if (spec_in.len == 0) "*.*" else spec_in;
    const parsed = parseSpec(spec, true) orelse return;
    var saved: tdos.tdos.SavedCwd = .{};
    if (!enter(parsed, &saved)) return;
    defer saved.restore();
    var fcb = parsed.fcb;
    setDma();
    var code = sys.fSearchFirst(&fcb);
    while (code < 4) {
        const slot = @as(usize, code) * 32;
        var name_buf: [12]u8 = undefined;
        const name = nameFromDir(dma[slot..][0..32], &name_buf);
        // Stay in the directory while visiting: opening `SUB/NAME` again would
        // chdir `SUB` from inside `SUB` and fail.
        if (!visit(ctx, name)) return;
        setDma();
        code = sys.fSearchNext(&fcb);
    }
}

/// Is there a file of that name, or one that fits the wildcards?
pub fn any(spec: []const u8) bool {
    const Ctx = struct {
        found: bool = false,
        fn one(self: *@This(), _: []const u8) bool {
            self.found = true;
            return false;
        }
    };
    var ctx = Ctx{};
    forEach(spec, &ctx, Ctx.one);
    return ctx.found;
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
