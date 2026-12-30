//! TurboDOS Command Interpreter (`CMDINT`).
//!
//! Runs in the local-user process (`dspchr`):
//! - Prompt: `<user><DRIVE>}` (e.g., `0A}`, `1B}`), matching `CMDINT.A`.
//! - Built-in TurboDOS commands (User's Guide Chapter 5): `DIR`, `TYPE`, `DATE`,
//!   `DRIVE`, `USER`, `DELETE`, `RENAME` (`REN`), `CD`, `MKDIR` (`MD`),
//!   `RMDIR` (`RD`), `VER`, `SHUTDOWN`.
//! - Drive switch (`A:`..`P:`) and clean `SHUTDOWN`.

const std = @import("std");
const builtin = @import("builtin");

const hal = if (builtin.is_test) struct {} else @import("hal");
const dspchr = if (builtin.is_test) struct {} else @import("dspchr.zig");
const link_v3 = if (builtin.is_test) struct {} else @import("link_v3.zig");
const sysgen_par = @import("sysgen_par.zig");
const netreq = @import("netreq.zig");
const conmgr = if (builtin.is_test) struct {} else @import("conmgr.zig");
const osntry = if (builtin.is_test) struct {} else @import("osntry.zig");
const vfs = if (builtin.is_test) struct {} else @import("vfs.zig");
const elf_load = if (builtin.is_test) struct {} else @import("elf_load.zig");
const memmgr = if (builtin.is_test) struct {} else @import("memmgr.zig");

pub const FcbParseError = error{
    InvalidDrive,
    InvalidFilename,
};

pub const ParsedFcb = struct {
    fcb: [36]u8 = @splat(0),
    has_drive: bool = false,
    has_name: bool = false,
    has_wild: bool = false,
};

fn isValidFcbChar(c: u8) bool {
    if (c <= ' ' or c >= 0x7F) return false;
    return switch (c) {
        '.', ':', ';', ',', '=', '<', '>', '[', ']', '|', '/', '\\', '"' => false,
        else => true,
    };
}

/// Parses `[D:]NAME[.EXT]` into a 36-byte CP/M/TurboDOS FCB:
/// - `fcb[0]`: `0` = default drive, `1..16` = `A:`..`P:`
/// - `fcb[1..9]`: 8-byte space-padded uppercase name (`*` expands to `?`)
/// - `fcb[9..12]`: 3-byte space-padded uppercase extension (`*` expands to `?`)
pub fn parseFcb(raw_spec: []const u8) FcbParseError!ParsedFcb {
    const spec = std.mem.trim(u8, raw_spec, " \t\r\n");
    if (spec.len == 0) return error.InvalidFilename;

    var out: ParsedFcb = .{};
    @memset(out.fcb[1..12], ' ');

    var rest = spec;
    if (rest.len >= 2 and rest[1] == ':') {
        const drv_c = std.ascii.toUpper(rest[0]);
        if (drv_c < 'A' or drv_c > 'P') return error.InvalidDrive;
        out.fcb[0] = (drv_c - 'A') + 1;
        out.has_drive = true;
        rest = rest[2..];
        if (rest.len == 0) {
            return out;
        }
    } else if (std.mem.indexOfScalar(u8, rest, ':') != null) {
        return error.InvalidDrive;
    }

    const dot_idx = std.mem.indexOfScalar(u8, rest, '.');
    const name_part = if (dot_idx) |idx| rest[0..idx] else rest;
    if (name_part.len == 0) return error.InvalidFilename;

    var ni: usize = 0;
    var saw_star = false;
    for (name_part) |raw_c| {
        if (raw_c == '*') {
            while (ni < 8) : (ni += 1) {
                out.fcb[1 + ni] = '?';
            }
            out.has_wild = true;
            saw_star = true;
            continue;
        }
        if (saw_star or ni >= 8 or !isValidFcbChar(raw_c)) {
            return error.InvalidFilename;
        }
        const c = std.ascii.toUpper(raw_c);
        if (c == '?') out.has_wild = true;
        out.fcb[1 + ni] = c;
        ni += 1;
    }
    out.has_name = true;

    if (dot_idx) |idx| {
        const ext_part = rest[idx + 1 ..];
        if (std.mem.indexOfScalar(u8, ext_part, '.') != null) {
            return error.InvalidFilename;
        }
        var ei: usize = 0;
        var ext_star = false;
        for (ext_part) |raw_c| {
            if (raw_c == '*') {
                while (ei < 3) : (ei += 1) {
                    out.fcb[9 + ei] = '?';
                }
                out.has_wild = true;
                ext_star = true;
                continue;
            }
            if (ext_star or ei >= 3 or !isValidFcbChar(raw_c)) {
                return error.InvalidFilename;
            }
            const c = std.ascii.toUpper(raw_c);
            if (c == '?') out.has_wild = true;
            out.fcb[9 + ei] = c;
            ei += 1;
        }
    }

    return out;
}

pub const SplitCmd = struct {
    cmd: []const u8,
    args: []const u8,
};

/// Splits a command line into its leading command token and trimmed argument tail.
pub fn splitCommandLine(line: []const u8) ?SplitCmd {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;
    var i: usize = 0;
    while (i < trimmed.len and trimmed[i] != ' ' and trimmed[i] != '\t') : (i += 1) {}
    const cmd = trimmed[0..i];
    const args = std.mem.trim(u8, trimmed[i..], " \t");
    return .{ .cmd = cmd, .args = args };
}

pub fn nextToken(rest: *[]const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, rest.*, " \t");
    if (trimmed.len == 0) {
        rest.* = "";
        return null;
    }
    var i: usize = 0;
    while (i < trimmed.len and trimmed[i] != ' ' and trimmed[i] != '\t') : (i += 1) {}
    rest.* = std.mem.trimStart(u8, trimmed[i..], " \t");
    return trimmed[0..i];
}

/// Splits the next command from a `\`-separated (`CLSCHR`) command line.
/// `/` is the sole path separator, so `\` always separates commands.
pub fn nextChainedCommand(rest: *[]const u8) ?SplitCmd {
    while (true) {
        const trimmed = std.mem.trim(u8, rest.*, " \t\r\n");
        if (trimmed.len == 0) {
            rest.* = "";
            return null;
        }
        if (trimmed[0] == '\\') {
            rest.* = trimmed[1..];
            continue;
        }

        if (std.mem.indexOfScalar(u8, trimmed, '\\')) |sep| {
            const seg = std.mem.trim(u8, trimmed[0..sep], " \t");
            rest.* = trimmed[sep + 1 ..];
            if (splitCommandLine(seg)) |s| return s;
            continue;
        }

        rest.* = "";
        return splitCommandLine(trimmed);
    }
}

pub const DriveUserSwitch = struct {
    drive: ?u8 = null,
    user: ?u8 = null,
};

pub const DriveUserError = error{
    InvalidDrive,
    InvalidUser,
    NotSwitch,
};

fn parseDecimalUser(s: []const u8) DriveUserError!u8 {
    if (s.len == 0) return error.NotSwitch;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return error.NotSwitch;
    }
    const val = std.fmt.parseInt(u8, s, 10) catch return error.InvalidUser;
    if (val > 31) return error.InvalidUser;
    return val;
}

/// Parses bare drive/user switches (`B:`, `3:`, `3B:`, `B3:`).
pub fn parseDriveUserSwitch(tok: []const u8) DriveUserError!DriveUserSwitch {
    if (tok.len < 2 or tok[tok.len - 1] != ':') return error.NotSwitch;
    const body = tok[0 .. tok.len - 1];
    if (body.len == 0) return error.NotSwitch;

    if (body.len == 1 and std.ascii.isAlphabetic(body[0])) {
        const c = std.ascii.toUpper(body[0]);
        if (c < 'A' or c > 'P') return error.InvalidDrive;
        return .{ .drive = c - 'A' };
    }

    var all_digits = true;
    for (body) |c| {
        if (!std.ascii.isDigit(c)) {
            all_digits = false;
            break;
        }
    }
    if (all_digits) {
        return .{ .user = try parseDecimalUser(body) };
    }

    if (body.len >= 2 and std.ascii.isAlphabetic(body[0])) {
        const u = try parseDecimalUser(body[1..]);
        const c = std.ascii.toUpper(body[0]);
        if (c < 'A' or c > 'P') return error.InvalidDrive;
        return .{ .drive = c - 'A', .user = u };
    }

    if (body.len >= 2 and std.ascii.isAlphabetic(body[body.len - 1])) {
        const u = try parseDecimalUser(body[0 .. body.len - 1]);
        const c = std.ascii.toUpper(body[body.len - 1]);
        if (c < 'A' or c > 'P') return error.InvalidDrive;
        return .{ .drive = c - 'A', .user = u };
    }

    return error.NotSwitch;
}

pub const Ymd = struct {
    year: u16,
    month: u8,
    day: u8,
};

/// Converts 1-based CP/M days since `1977-12-31` (`1 = 1978-01-01`) to civil `(year, month, day)`.
pub fn cpmDaysToYmd(cpm_days: u16) Ymd {
    // Unix epoch 1970-01-01 is day 0; 1978-01-01 is Unix day 2922, so unix_days = cpm_days + 2921.
    const z: i64 = @as(i64, cpm_days) + 2921 + 719468;
    const era: i64 = @divFloor(if (z >= 0) z else z - 146096, 146097);
    const doe: i64 = z - era * 146097;
    const yoe: i64 = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const y: i64 = yoe + era * 400;
    const doy: i64 = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp: i64 = @divFloor(5 * doy + 2, 153);
    const d: i64 = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m: i64 = mp + (if (mp < 10) @as(i64, 3) else @as(i64, -9));
    const yr: i64 = y + @as(i64, if (m <= 2) 1 else 0);
    return .{
        .year = @intCast(yr),
        .month = @intCast(m),
        .day = @intCast(d),
    };
}

pub const DeleteArgs = struct {
    spec: []const u8,
    no_confirm: bool,
};

pub fn parseDeleteArgs(args_in: []const u8) error{ MissingArg, InvalidOption }!DeleteArgs {
    var rest = args_in;
    var spec: ?[]const u8 = null;
    var no_confirm = false;

    while (nextToken(&rest)) |tok| {
        if (tok[0] == ';') {
            if (tok.len == 2 and std.ascii.toUpper(tok[1]) == 'N') {
                no_confirm = true;
            } else {
                return error.InvalidOption;
            }
            continue;
        }
        if (spec != null) return error.InvalidOption;
        if (std.mem.indexOfScalar(u8, tok, ';')) |semi| {
            const opt = tok[semi + 1 ..];
            if (opt.len == 1 and std.ascii.toUpper(opt[0]) == 'N') {
                no_confirm = true;
                spec = tok[0..semi];
            } else {
                return error.InvalidOption;
            }
        } else {
            spec = tok;
        }
    }

    const s = spec orelse return error.MissingArg;
    if (s.len == 0) return error.MissingArg;
    return .{ .spec = s, .no_confirm = no_confirm };
}

pub fn formatPromptWithDir(
    user: u8,
    drive: u8,
    is_fat: bool,
    dir_path: ?[]const u8,
    out: *[160]u8,
) []const u8 {
    const drv_ch: u8 = 'A' + @as(u8, @intCast(drive & 0x0F));
    if (dir_path) |raw_path| {
        const nul = std.mem.indexOfScalar(u8, raw_path, 0) orelse raw_path.len;
        const path = raw_path[0..nul];
        const is_nonroot = path.len > 1 or (path.len == 1 and path[0] != '\\' and path[0] != '/');
        if (is_nonroot and (is_fat or user == 0)) {
            var slash_path: [124]u8 = undefined;
            const n = @min(path.len, slash_path.len);
            for (0..n) |i| {
                slash_path[i] = if (path[i] == '\\') '/' else path[i];
            }
            if (is_fat) {
                return std.fmt.bufPrint(out, "{c}{s}}}", .{ drv_ch, slash_path[0..n] }) catch "A}";
            }
            return std.fmt.bufPrint(out, "0{c}{s}}}", .{ drv_ch, slash_path[0..n] }) catch "0A}";
        }
        if (is_fat) {
            return std.fmt.bufPrint(out, "{c}}}", .{drv_ch}) catch "A}";
        }
    }
    return std.fmt.bufPrint(out, "{d}{c}}}", .{ user, drv_ch }) catch "0A}";
}

pub fn formatPrompt(user: u8, drive: u8, out: *[16]u8) []const u8 {
    var big: [160]u8 = undefined;
    const res = formatPromptWithDir(user, drive, false, null, &big);
    const n = @min(res.len, out.len);
    @memcpy(out[0..n], res[0..n]);
    return out[0..n];
}

pub fn formatName83Trimmed(name11: *const [11]u8, out: *[12]u8) []const u8 {
    const name = std.mem.trimEnd(u8, name11[0..8], " ");
    const ext = std.mem.trimEnd(u8, name11[8..11], " ");
    @memcpy(out[0..name.len], name);
    if (ext.len > 0) {
        out[name.len] = '.';
        @memcpy(out[name.len + 1 .. name.len + 1 + ext.len], ext);
        return out[0 .. name.len + 1 + ext.len];
    }
    return out[0..name.len];
}

pub const skip_page_size: usize = 4096;

pub const PageAlloc = struct {
    ctx: *anyopaque,
    allocPage: *const fn (ctx: *anyopaque) ?[*]align(skip_page_size) u8,
    freePage: *const fn (ctx: *anyopaque, ptr: [*]align(skip_page_size) u8) void,
};

const NameChunk = struct {
    next: ?*NameChunk,
    len: usize,
    names: [names_per_chunk][11]u8,

    const header_size = @sizeOf(?*anyopaque) + @sizeOf(usize);
    const names_per_chunk = (skip_page_size - header_size) / 11;
};

comptime {
    if (@sizeOf(NameChunk) > skip_page_size) {
        @compileError("NameChunk must fit within one 4096-byte page");
    }
    if (@alignOf(NameChunk) > skip_page_size) {
        @compileError("NameChunk alignment exceeds 4096-byte page");
    }
}

/// Paged set of 11-byte CP/M filenames backed by 4 KB pages.
/// Allocates pages lazily on first `add` so normal `;N` deletes allocate 0 pages.
pub const SkipNameSet = struct {
    alloc: PageAlloc,
    head: ?*NameChunk = null,

    pub fn init(alloc: PageAlloc) SkipNameSet {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *SkipNameSet) void {
        var cur = self.head;
        while (cur) |chunk| {
            const next = chunk.next;
            const raw: [*]align(skip_page_size) u8 = @ptrCast(@alignCast(chunk));
            self.alloc.freePage(self.alloc.ctx, raw);
            cur = next;
        }
        self.head = null;
    }

    pub fn contains(self: *const SkipNameSet, name11: *const [11]u8) bool {
        var cur = self.head;
        while (cur) |chunk| {
            for (chunk.names[0..chunk.len]) |*entry| {
                if (std.mem.eql(u8, entry, name11)) return true;
            }
            cur = chunk.next;
        }
        return false;
    }

    pub fn add(self: *SkipNameSet, name11: *const [11]u8) error{OutOfMemory}!void {
        if (self.contains(name11)) return;
        if (self.head) |head| {
            if (head.len < NameChunk.names_per_chunk) {
                head.names[head.len] = name11.*;
                head.len += 1;
                return;
            }
        }
        const raw = self.alloc.allocPage(self.alloc.ctx) orelse return error.OutOfMemory;
        const chunk: *NameChunk = @ptrCast(@alignCast(raw));
        chunk.next = self.head;
        chunk.len = 1;
        chunk.names[0] = name11.*;
        self.head = chunk;
    }
};

fn batchContains(entries: []const [11]u8, name11: *const [11]u8) bool {
    for (entries) |*entry| {
        if (std.mem.eql(u8, entry, name11)) return true;
    }
    return false;
}

/// Deletes all files matching `parsed_fcb` across batches of `batch.len`,
/// tracking declined or undeletable filenames in `SkipNameSet` so each file
/// is offered at most once without assuming search state survives `fDelete`.
pub fn deleteWildcard(
    parsed_fcb: *const [36]u8,
    no_confirm: bool,
    batch: [][11]u8,
    page_alloc: PageAlloc,
    ops: anytype,
) !void {
    std.debug.assert(batch.len > 0);
    var skipped = SkipNameSet.init(page_alloc);
    defer skipped.deinit();

    var any_found = false;
    var confirm_each = false;

    while (true) {
        var srch_fcb = parsed_fcb.*;
        var count: usize = 0;
        var hit_full = false;

        var al = try ops.searchFirst(&srch_fcb);
        const dma = ops.dmaBuf();
        while (al <= 3) {
            try ops.checkAbort();
            const off = @as(usize, al) * 32;
            const entry = dma[off .. off + 32];
            if (entry[0] != 0xE5) {
                var name11: [11]u8 = undefined;
                for (0..11) |i| {
                    name11[i] = entry[1 + i] & 0x7F;
                }
                if (!skipped.contains(&name11) and !batchContains(batch[0..count], &name11)) {
                    if (count == batch.len) {
                        hit_full = true;
                        break;
                    }
                    batch[count] = name11;
                    count += 1;
                }
            }
            al = try ops.searchNext(&srch_fcb);
        }

        if (count == 0) {
            if (!any_found) {
                ops.writeStr("File not found\r\n");
            }
            break;
        }

        if (!any_found) {
            any_found = true;
            if (!no_confirm) {
                confirm_each = try ops.promptYesNo("Ambiguous filename: confirm individual files (y/n)? ");
            }
        }

        for (batch[0..count]) |*name11| {
            try ops.checkAbort();
            var name_buf: [12]u8 = undefined;
            const name_str = formatName83Trimmed(name11, &name_buf);
            if (confirm_each) {
                var prompt_buf: [48]u8 = undefined;
                const p = std.fmt.bufPrint(&prompt_buf, "Delete {s} (y/n)? ", .{name_str}) catch "Delete file (y/n)? ";
                if (!try ops.promptYesNo(p)) {
                    skipped.add(name11) catch {
                        ops.writeStr("Out of memory\r\n");
                        return;
                    };
                    continue;
                }
            }
            var del_fcb: [36]u8 = @splat(0);
            del_fcb[0] = parsed_fcb[0];
            @memcpy(del_fcb[1..12], name11);
            const rc = try ops.fDelete(&del_fcb);
            if (rc == 0) {
                ops.writeStr(name_str);
                ops.writeStr("\r\n");
            } else {
                skipped.add(name11) catch {
                    ops.writeStr("Out of memory\r\n");
                    return;
                };
            }
        }

        if (!hit_full) break;
    }
}

// --- Interactive Shell Runtime ---

var delete_match_buf: [256][11]u8 = undefined;

// Most commands and this are `noinline`: inlined into `shellProc`, they make the
// kernel 30 to 40 KB larger, or not, after a change anywhere.
noinline fn writeFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch "<fmt overflow>";
    conmgr.writeStr(s);
}

fn printPrompt() void {
    const user = osntry.currentUser() catch 0;
    const drv = osntry.currentDrive() catch 0;
    var path_buf: [124]u8 = @splat(0);
    var out_drv: u8 = 0;
    var out: [160]u8 = undefined;
    if (vfs.getcwdInfo(0, drv, &out_drv, &path_buf)) |info| {
        if (info.al == 0) {
            conmgr.writeStr(formatPromptWithDir(user, drv, info.is_fat, &path_buf, &out));
            return;
        }
    } else |_| {}
    conmgr.writeStr(formatPromptWithDir(user, drv, false, null, &out));
}

fn formatEntry83(entry: []const u8, out: *[12]u8) void {
    for (0..8) |i| {
        out[i] = entry[1 + i] & 0x7F;
    }
    const ro = (entry[9] & 0x80) != 0;
    out[8] = if (ro) ':' else '.';
    for (0..3) |i| {
        out[9 + i] = entry[9 + i] & 0x7F;
    }
}

noinline fn cmdDir(args_in: []const u8) !void {
    var rest = args_in;
    const spec_opt = nextToken(&rest);

    var fcb: [36]u8 = @splat(0);
    if (spec_opt) |spec| {
        const parsed = parseFcb(spec) catch {
            conmgr.writeStr("Invalid filename\r\n");
            return;
        };
        fcb = parsed.fcb;
        if (!parsed.has_name) {
            @memset(fcb[1..12], '?');
        }
    } else {
        @memset(fcb[1..12], '?');
    }

    var al = try osntry.fSearchFirst(&fcb);
    if (al == 0xFF) {
        conmgr.writeStr("No file\r\n");
        return;
    }

    var col: usize = 0;
    var count: usize = 0;
    const dma = osntry.dmaBuf();

    while (al <= 3) {
        try osntry.checkAbort();
        const off = @as(usize, al) * 32;
        const entry = dma[off .. off + 32];
        if (entry[0] != 0xE5) {
            var name_buf: [12]u8 = undefined;
            formatEntry83(entry, &name_buf);
            if (col > 0) conmgr.writeStr("  ");
            conmgr.writeStr(&name_buf);
            col += 1;
            count += 1;
            if (col == 4) {
                conmgr.writeStr("\r\n");
                col = 0;
            }
        }
        al = try osntry.fSearchNext(&fcb);
    }

    if (col > 0) {
        conmgr.writeStr("\r\n");
    }
    if (count == 0) {
        conmgr.writeStr("No file\r\n");
    }
}

noinline fn cmdType(args_in: []const u8) !void {
    var rest = args_in;
    const spec = nextToken(&rest) orelse {
        conmgr.writeStr("Usage: TYPE filename\r\n");
        return;
    };
    var parsed = parseFcb(spec) catch {
        conmgr.writeStr("Invalid filename\r\n");
        return;
    };
    if (!parsed.has_name or parsed.has_wild) {
        conmgr.writeStr("Invalid filename\r\n");
        return;
    }

    const open_rc = try osntry.fOpen(&parsed.fcb);
    if (open_rc != 0) {
        conmgr.writeStr("File not found\r\n");
        return;
    }
    defer {
        // Close FCB cleanly even on abort (without aborting the close itself).
        var regs: netreq.Regs = .{ .cl = 16 };
        netreq.callCFunction(&regs, &parsed.fcb, null, null) catch {};
    }

    var last_ch: u8 = '\n';
    const dma = osntry.dmaBuf();
    while (true) {
        try osntry.checkAbort();
        const rd_rc = try osntry.fReadSeq(&parsed.fcb);
        if (rd_rc != 0) break;

        var hit_eof = false;
        var print_end: usize = 128;
        for (dma, 0..) |b, idx| {
            if (b == 0x1A) {
                hit_eof = true;
                print_end = idx;
                break;
            }
        }
        if (print_end > 0) {
            for (dma[0..print_end]) |b| {
                try osntry.checkAbort();
                conmgr.writeByte(b);
                last_ch = b;
            }
        }
        if (hit_eof) break;
    }
    if (last_ch != '\n') {
        conmgr.writeStr("\r\n");
    }
}

noinline fn cmdDate(args_in: []const u8) !void {
    var rest = args_in;
    if (nextToken(&rest) != null) {
        conmgr.writeStr("DATE: setting date/time not supported yet\r\n");
        return;
    }
    var t: osntry.TdosTime = .{};
    const rc = try osntry.tGet(&t);
    if (rc != 0) {
        conmgr.writeStr("Unable to read date/time\r\n");
        return;
    }
    const ymd = cpmDaysToYmd(t.days);
    writeFmt("Date: {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}\r\n", .{
        ymd.year,
        ymd.month,
        ymd.day,
        t.hour,
        t.min,
        t.sec,
    });
}

noinline fn cmdDrive(args_in: []const u8) !void {
    var rest = args_in;
    if (nextToken(&rest)) |tok| {
        const clean = if (tok.len >= 2 and tok[1] == ':') tok[0..1] else tok;
        if (clean.len != 1) {
            conmgr.writeStr("Invalid drive\r\n");
            return;
        }
        const c = std.ascii.toUpper(clean[0]);
        if (c < 'A' or c > 'P') {
            conmgr.writeStr("Invalid drive\r\n");
            return;
        }
        const rc = try osntry.drvSet(c - 'A');
        if (rc != 0) {
            conmgr.writeStr("Invalid drive\r\n");
            return;
        }
        return;
    }

    const drv = try osntry.drvGet();
    const drv_ch: u8 = 'A' + @as(u8, @intCast(drv & 0x0F));
    var ai: osntry.TdosAllocInfo = .{ .drv = drv };
    const rc = try osntry.tdosAllocInfo(&ai);
    if (rc == 0) {
        const shift: u5 = @intCast(ai.blksiz & 0x07);
        const rec_per_blk: u32 = @as(u32, 1) << shift;
        const blk_kb: u32 = rec_per_blk / 8;
        const total_kb: u32 = @as(u32, ai.total_blks) * blk_kb;
        const free_kb: u32 = @as(u32, ai.free_blks) * blk_kb;
        writeFmt("Drive {c}: {d}K total, {d}K free ({d}K blocks)\r\n", .{
            drv_ch,
            total_kb,
            free_kb,
            blk_kb,
        });
    } else {
        writeFmt("Current drive: {c}:\r\n", .{drv_ch});
    }
}

noinline fn cmdUser(args_in: []const u8) !void {
    var rest = args_in;
    if (nextToken(&rest)) |tok| {
        const n = std.fmt.parseInt(u8, tok, 10) catch {
            conmgr.writeStr("Invalid user number (0..31)\r\n");
            return;
        };
        if (n > 31) {
            conmgr.writeStr("Invalid user number (0..31)\r\n");
            return;
        }
        _ = try osntry.fUserNum(n);
    } else {
        const cur = try osntry.fUserNum(0xFF);
        writeFmt("Current user: {d}\r\n", .{cur});
    }
}

fn promptYesNo(prompt: []const u8) !bool {
    conmgr.writeStr(prompt);
    while (true) {
        try osntry.checkAbort();
        const ch = try conmgr.readChar();
        switch (ch) {
            'Y', 'y' => {
                conmgr.writeStr("Y\r\n");
                return true;
            },
            'N', 'n' => {
                conmgr.writeStr("N\r\n");
                return false;
            },
            0x03 => return error.Aborted,
            '\r', '\n' => {},
            else => conmgr.writeByte(0x07),
        }
    }
}

var kernel_page_alloc_dummy: u8 = 0;

fn kernelAllocPage(_: *anyopaque) ?[*]align(skip_page_size) u8 {
    comptime {
        if (memmgr.PAGE_SIZE != skip_page_size) @compileError("memmgr.PAGE_SIZE mismatch");
    }
    return memmgr.allocPages(1);
}

fn kernelFreePage(_: *anyopaque, ptr: [*]align(skip_page_size) u8) void {
    memmgr.freePages(ptr, 1);
}

fn kernelPageAlloc() PageAlloc {
    return .{
        .ctx = &kernel_page_alloc_dummy,
        .allocPage = kernelAllocPage,
        .freePage = kernelFreePage,
    };
}

fn kernelPromptYesNo(prompt: []const u8) !bool {
    return promptYesNo(prompt);
}

const KernelDeleteOps = struct {
    fn checkAbort(_: @This()) !void {
        return osntry.checkAbort();
    }
    fn searchFirst(_: @This(), fcb: *[36]u8) !u8 {
        return osntry.fSearchFirst(fcb);
    }
    fn searchNext(_: @This(), fcb: *[36]u8) !u8 {
        return osntry.fSearchNext(fcb);
    }
    fn dmaBuf(_: @This()) *const [128]u8 {
        return osntry.dmaBuf();
    }
    fn fDelete(_: @This(), fcb: *[36]u8) !u8 {
        return osntry.fDelete(fcb);
    }
    fn promptYesNo(_: @This(), prompt: []const u8) !bool {
        return kernelPromptYesNo(prompt);
    }
    fn writeStr(_: @This(), s: []const u8) void {
        conmgr.writeStr(s);
    }
};

fn cmdDelete(args_in: []const u8) !void {
    const del_args = parseDeleteArgs(args_in) catch |err| {
        switch (err) {
            error.MissingArg => conmgr.writeStr("Usage: DELETE filename[;N]\r\n"),
            error.InvalidOption => conmgr.writeStr("Invalid option\r\n"),
        }
        return;
    };

    var parsed = parseFcb(del_args.spec) catch {
        conmgr.writeStr("Invalid filename\r\n");
        return;
    };
    if (!parsed.has_name) {
        conmgr.writeStr("Invalid filename\r\n");
        return;
    }

    if (!parsed.has_wild) {
        const rc = try osntry.fDelete(&parsed.fcb);
        if (rc != 0) {
            conmgr.writeStr("File not found\r\n");
            return;
        }
        var name_buf: [12]u8 = undefined;
        const name_str = formatName83Trimmed(parsed.fcb[1..12], &name_buf);
        conmgr.writeStr(name_str);
        conmgr.writeStr("\r\n");
        return;
    }

    try deleteWildcard(
        &parsed.fcb,
        del_args.no_confirm,
        &delete_match_buf,
        kernelPageAlloc(),
        KernelDeleteOps{},
    );
}

noinline fn cmdRename(args_in: []const u8) !void {
    var old_spec: []const u8 = "";
    var new_spec: []const u8 = "";

    if (std.mem.indexOfScalar(u8, args_in, '=')) |eq_idx| {
        // CP/M / REN syntax: RENAME new=old
        new_spec = std.mem.trim(u8, args_in[0..eq_idx], " \t");
        old_spec = std.mem.trim(u8, args_in[eq_idx + 1 ..], " \t");
    } else {
        // TurboDOS User's Guide Ch. 5 syntax: RENAME old new
        var rest = args_in;
        old_spec = nextToken(&rest) orelse {
            conmgr.writeStr("Usage: RENAME oldname newname\r\n");
            return;
        };
        new_spec = nextToken(&rest) orelse {
            conmgr.writeStr("Usage: RENAME oldname newname\r\n");
            return;
        };
    }

    const old_fcb = parseFcb(old_spec) catch {
        conmgr.writeStr("Invalid filename 1\r\n");
        return;
    };
    const new_fcb = parseFcb(new_spec) catch {
        conmgr.writeStr("Invalid filename 2\r\n");
        return;
    };
    if (!old_fcb.has_name or old_fcb.has_wild or !new_fcb.has_name or new_fcb.has_wild) {
        conmgr.writeStr("Invalid filename\r\n");
        return;
    }
    if (new_fcb.fcb[0] != 0 and old_fcb.fcb[0] != 0 and new_fcb.fcb[0] != old_fcb.fcb[0]) {
        conmgr.writeStr("Invalid drive letter usage\r\n");
        return;
    }

    var ren_fcb: [36]u8 = @splat(0);
    ren_fcb[0] = if (old_fcb.fcb[0] != 0) old_fcb.fcb[0] else new_fcb.fcb[0];
    @memcpy(ren_fcb[1..12], old_fcb.fcb[1..12]);
    @memcpy(ren_fcb[17..28], new_fcb.fcb[1..12]);

    const rc = try osntry.fRename(&ren_fcb);
    if (rc != 0) {
        conmgr.writeStr("File not found or rename failed\r\n");
    }
}

noinline fn cmdCd(args_in: []const u8) !void {
    var rest = args_in;
    if (nextToken(&rest)) |path| {
        if (path.len == 2 and path[1] == ':') {
            const c = std.ascii.toUpper(path[0]);
            if (c < 'A' or c > 'P') {
                conmgr.writeStr("Invalid drive\r\n");
                return;
            }
            var cwd: osntry.TdosCwd = .{ .drv = (c - 'A') + 1 };
            const rc = try osntry.tdosGetcwd(&cwd);
            if (rc != 0) {
                conmgr.writeStr("Unable to get current directory\r\n");
                return;
            }
            const path_len = std.mem.indexOfScalar(u8, &cwd.path, 0) orelse cwd.path.len;
            const drv_ch: u8 = 'A' + @as(u8, @intCast((cwd.drv -| 1) & 0x0F));
            writeFmt("{c}:{s}\r\n", .{ drv_ch, cwd.path[0..path_len] });
            return;
        }
        const rc = try osntry.tdosChdir(path);
        if (rc != 0) {
            conmgr.writeStr("Directory not found\r\n");
        }
    } else {
        var cwd: osntry.TdosCwd = .{ .drv = 0 };
        const rc = try osntry.tdosGetcwd(&cwd);
        if (rc != 0) {
            conmgr.writeStr("Unable to get current directory\r\n");
            return;
        }
        const path_len = std.mem.indexOfScalar(u8, &cwd.path, 0) orelse cwd.path.len;
        const drv_ch: u8 = 'A' + @as(u8, @intCast((cwd.drv -| 1) & 0x0F));
        writeFmt("{c}:{s}\r\n", .{ drv_ch, cwd.path[0..path_len] });
    }
}

noinline fn cmdMkdir(args_in: []const u8) !void {
    var rest = args_in;
    const path = nextToken(&rest) orelse {
        conmgr.writeStr("Usage: MKDIR path\r\n");
        return;
    };
    const rc = try osntry.tdosMkdir(path);
    if (rc != 0) {
        conmgr.writeStr("Unable to create directory\r\n");
    }
}

noinline fn cmdRmdir(args_in: []const u8) !void {
    var rest = args_in;
    const path = nextToken(&rest) orelse {
        conmgr.writeStr("Usage: RMDIR path\r\n");
        return;
    };
    const rc = try osntry.tdosRmdir(path);
    if (rc != 0) {
        conmgr.writeStr("Unable to remove directory\r\n");
    }
}

noinline fn cmdVer() !void {
    var ni: osntry.TdosNodeInfo = .{};
    _ = try osntry.tdosNodeInfo(&ni);
    const osver = try osntry.sOsVer();
    writeFmt("TurboDOS-Zig 0.1 ({s}, OS=0x{x:0>4}, node=0x{x:0>4}, peer=0x{x:0>4})\r\n", .{
        hal.arch_name,
        osver,
        ni.unit,
        link_v3.peerNode(),
    });
}

fn doShutdown() noreturn {
    conmgr.writeStr("\r\nShutting down.\r\n");
    netreq.resetSession() catch {};
    hal.shutdown();
}

fn populateBasePage(args: []const u8) !void {
    var bp: [256]u8 = @splat(0);
    @memset(bp[0x5D..0x68], ' ');
    @memset(bp[0x6D..0x78], ' ');

    var rest = args;
    if (nextToken(&rest)) |tok1| {
        if (parseFcb(tok1)) |p1| {
            @memcpy(bp[0x5C..0x68], p1.fcb[0..12]);
        } else |_| {}
        if (nextToken(&rest)) |tok2| {
            if (parseFcb(tok2)) |p2| {
                @memcpy(bp[0x6C..0x78], p2.fcb[0..12]);
            } else |_| {}
        }
    }

    if (args.len > 0) {
        const max_copy: usize = @min(args.len, 125);
        bp[0x80] = @intCast(1 + max_copy);
        bp[0x81] = ' ';
        @memcpy(bp[0x82 .. 0x82 + max_copy], args[0..max_copy]);
    }

    if (!hal.copyToUser(elf_load.BASE_PAGE_ADDR, &bp)) {
        return error.UserCopyFailed;
    }
}

noinline fn tryRunProgram(cmd: []const u8, args: []const u8, report_not_found: bool) !bool {
    var parsed = parseFcb(cmd) catch {
        if (report_not_found) {
            conmgr.writeStr(cmd);
            conmgr.writeStr(" <-- Invalid command\r\n");
        }
        return false;
    };
    if (!parsed.has_name or parsed.has_wild) {
        if (report_not_found) {
            conmgr.writeStr(cmd);
            conmgr.writeStr(" <-- Invalid command\r\n");
        }
        return false;
    }

    if (std.mem.eql(u8, parsed.fcb[9..12], "   ")) {
        @memcpy(parsed.fcb[9..12], hal.arch_ext[1..4]);
    }

    // Per OPENCM in TurboDOS86/CMDINT.A, open command file read-only (f6' = bit 7 of byte 6).
    parsed.fcb[6] |= 0x80;
    var open_rc = try osntry.fOpen(&parsed.fcb);
    if (open_rc != 0 and !parsed.has_drive) {
        const cfg = sysgen_par.readConfig();
        const srh_1based: u8 = if (cfg.srhdrv == 0xFF)
            1
        else if (cfg.srhdrv <= 16)
            cfg.srhdrv
        else
            0;
        const cur_drv = osntry.currentDrive() catch 0;
        if (srh_1based != 0) {
            if ((srh_1based - 1) != cur_drv) {
                parsed.fcb[0] = srh_1based;
                parsed.fcb[6] |= 0x80;
                open_rc = try osntry.fOpen(&parsed.fcb);
            }
            if (open_rc != 0) {
                var saved_cwd: [124]u8 = @splat(0);
                var out_drv: u8 = 0;
                if (vfs.getcwdInfo(srh_1based, cur_drv, &out_drv, &saved_cwd)) |info| {
                    const nul = std.mem.indexOfScalar(u8, &saved_cwd, 0) orelse saved_cwd.len;
                    const cwd_slice = saved_cwd[0..nul];
                    const is_nonroot = cwd_slice.len > 1 or (cwd_slice.len == 1 and cwd_slice[0] != '\\' and cwd_slice[0] != '/');
                    if (info.al == 0 and is_nonroot) {
                        const srh_drv: u8 = srh_1based - 1;
                        var root_cmd: [3]u8 = .{ 'A' + srh_drv, ':', '\\' };
                        var restore_buf: [128]u8 = undefined;
                        restore_buf[0] = 'A' + srh_drv;
                        restore_buf[1] = ':';
                        const copy_len = @min(cwd_slice.len, restore_buf.len - 2);
                        @memcpy(restore_buf[2 .. 2 + copy_len], cwd_slice[0..copy_len]);
                        const restore_path = restore_buf[0 .. 2 + copy_len];

                        if (vfs.chdir(cur_drv, &root_cmd)) |ch_rc| {
                            if (ch_rc == 0) {
                                parsed.fcb[0] = srh_1based;
                                parsed.fcb[6] |= 0x80;
                                open_rc = osntry.fOpen(&parsed.fcb) catch |err| {
                                    _ = vfs.chdir(cur_drv, restore_path) catch {};
                                    return err;
                                };
                                _ = vfs.chdir(cur_drv, restore_path) catch {};
                            }
                        } else |_| {}
                    }
                } else |_| {}
            }
        }
    }

    if (open_rc != 0) {
        if (report_not_found) {
            conmgr.writeStr(cmd);
            conmgr.writeStr(" <-- Command not found\r\n");
        }
        return false;
    }

    // Save current user (USRSAV in CMDINT.A) and restore on every exit path,
    // while preserving any drive change made via C-14.
    const saved_user = osntry.currentUser() catch 0;
    defer netreq.setUser(saved_user) catch {};

    const cfg = sysgen_par.readConfig();
    const tpa_size: usize = @as(usize, cfg.tpamb) * 1024 * 1024;

    hal.mmuCreateUser(tpa_size) catch |err| {
        var close_regs: netreq.Regs = .{ .cl = 16 };
        netreq.callCFunction(&close_regs, &parsed.fcb, null, null) catch {};
        osntry.endProgramCleanup();
        writeFmt("Program load error: {s}\r\n", .{@errorName(err)});
        return true;
    };
    defer hal.mmuDestroyUser();
    defer osntry.endProgramCleanup();

    const entry = elf_load.loadFromOpenFcb(&parsed.fcb, tpa_size) catch |err| {
        if (err == error.Aborted) return error.Aborted;
        writeFmt("Program load unsuccessful ({s})\r\n", .{@errorName(err)});
        return true;
    };

    // Reset loader session so the loaded program starts with FCD_FIRST (0x29).
    netreq.resetSession() catch {};

    try populateBasePage(args);

    osntry.state.user_dma_addr = 0x1080;
    osntry.state.return_code = 0;
    osntry.state.string_delim = '$';
    osntry.state.last_lock_count_m1 = 0;
    conmgr.clearAbort();

    const user_sp = elf_load.TPA_BASE + tpa_size;
    const exit = hal.enterUser(entry, user_sp);
    switch (exit) {
        .exited => |code| {
            osntry.state.return_code = code;
        },
        .fault => |f| {
            const n = hal.fault_names;
            writeFmt("\r\nProgram fault: " ++ n[0] ++ "=0x{x} " ++ n[1] ++ "=0x{x} " ++ n[2] ++ "=0x{x}\r\n", .{
                f.scause,
                f.sepc,
                f.stval,
            });
        },
        .aborted => {
            conmgr.writeStr("\r\n^C\r\n");
            osntry.clearPendingCli();
            conmgr.clearAbort();
        },
    }
    return true;
}

fn isExternalFirstBuiltin(cmd: []const u8) bool {
    const cmds = [_][]const u8{
        "VER", "SHUTDOWN", "USER", "DRIVE", "CD", "MKDIR", "RMDIR", "DATE",
    };
    for (cmds) |name| {
        if (std.ascii.eqlIgnoreCase(cmd, name)) return true;
    }
    return false;
}

fn executeSingleCommand(split: SplitCmd) !void {
    const cmd = split.cmd;

    if (split.args.len == 0) {
        if (parseDriveUserSwitch(cmd)) |sw| {
            if (sw.drive) |d| {
                const rc = try osntry.drvSet(d);
                if (rc != 0) {
                    conmgr.writeStr("Invalid drive\r\n");
                    return;
                }
            }
            if (sw.user) |u| {
                _ = try osntry.fUserNum(u);
            }
            return;
        } else |err| switch (err) {
            error.InvalidDrive => {
                conmgr.writeStr("Invalid drive\r\n");
                return;
            },
            error.InvalidUser => {
                conmgr.writeStr("Invalid user number (0..31)\r\n");
                return;
            },
            error.NotSwitch => {},
        }
    }

    if (isExternalFirstBuiltin(cmd)) {
        if (try tryRunProgram(cmd, split.args, false)) return;
    }

    if (std.ascii.eqlIgnoreCase(cmd, "DIR")) {
        try cmdDir(split.args);
    } else if (std.ascii.eqlIgnoreCase(cmd, "TYPE")) {
        try cmdType(split.args);
    } else if (std.ascii.eqlIgnoreCase(cmd, "DATE")) {
        try cmdDate(split.args);
    } else if (std.ascii.eqlIgnoreCase(cmd, "DRIVE")) {
        try cmdDrive(split.args);
    } else if (std.ascii.eqlIgnoreCase(cmd, "USER")) {
        try cmdUser(split.args);
    } else if (std.ascii.eqlIgnoreCase(cmd, "DELETE")) {
        try cmdDelete(split.args);
    } else if (std.ascii.eqlIgnoreCase(cmd, "RENAME") or
        std.ascii.eqlIgnoreCase(cmd, "REN"))
    {
        try cmdRename(split.args);
    } else if (std.ascii.eqlIgnoreCase(cmd, "CD")) {
        try cmdCd(split.args);
    } else if (std.ascii.eqlIgnoreCase(cmd, "MKDIR") or
        std.ascii.eqlIgnoreCase(cmd, "MD"))
    {
        try cmdMkdir(split.args);
    } else if (std.ascii.eqlIgnoreCase(cmd, "RMDIR") or
        std.ascii.eqlIgnoreCase(cmd, "RD"))
    {
        try cmdRmdir(split.args);
    } else if (std.ascii.eqlIgnoreCase(cmd, "VER")) {
        try cmdVer();
    } else if (std.ascii.eqlIgnoreCase(cmd, "SHUTDOWN")) {
        doShutdown();
    } else {
        _ = try tryRunProgram(cmd, split.args, true);
    }
}

fn executeCommand(line: []const u8) !void {
    var rest = line;
    while (nextChainedCommand(&rest)) |split| {
        try executeSingleCommand(split);
    }
}

pub fn shellProc(_: usize) callconv(.c) void {
    while (!link_v3.isUp()) {
        dspchr.delay(1);
    }

    osntry.init();
    _ = netreq.currentSession() catch {};

    writeFmt("Link up: node=0x{x:0>4}, peer=0x{x:0>4}\r\n", .{
        link_v3.myNode(),
        link_v3.peerNode(),
    });

    var line_buf: [160]u8 = undefined;
    var pending_buf: [160]u8 = undefined;
    while (true) {
        conmgr.clearAbort();
        const line: []const u8 = if (osntry.takePendingCli(&pending_buf)) |cli|
            cli
        else blk: {
            printPrompt();
            const len = conmgr.readLine(&line_buf) catch |err| {
                switch (err) {
                    error.Aborted => {
                        osntry.clearPendingCli();
                        conmgr.clearAbort();
                        continue;
                    },
                    error.EndOfInput => continue,
                }
            };
            break :blk line_buf[0..len];
        };

        executeCommand(line) catch |err| {
            switch (err) {
                error.Aborted, error.ServerAbort => {
                    conmgr.writeStr("\r\n^C\r\n");
                    osntry.clearPendingCli();
                    osntry.endProgramCleanup();
                    conmgr.clearAbort();
                },
                error.LocalDriveNotImplemented => {
                    conmgr.writeStr("Local drive not implemented\r\n");
                },
                error.InvalidDrive => {
                    conmgr.writeStr("Invalid drive\r\n");
                },
                else => {
                    writeFmt("Error: {s}\r\n", .{@errorName(err)});
                },
            }
        };
    }
}

// --- Host unit tests ---

test "parseFcb handles 8.3 names, drives, wildcards, and invalid inputs" {
    const p1 = try parseFcb("hello.txt");
    try std.testing.expectEqual(@as(u8, 0), p1.fcb[0]);
    try std.testing.expect(p1.has_name and !p1.has_wild and !p1.has_drive);
    try std.testing.expectEqualSlices(u8, "HELLO   TXT", p1.fcb[1..12]);

    const p2 = try parseFcb("b:*.dat");
    try std.testing.expectEqual(@as(u8, 2), p2.fcb[0]);
    try std.testing.expect(p2.has_drive and p2.has_name and p2.has_wild);
    try std.testing.expectEqualSlices(u8, "????????DAT", p2.fcb[1..12]);

    const p3 = try parseFcb("p:*.*");
    try std.testing.expectEqual(@as(u8, 16), p3.fcb[0]);
    try std.testing.expect(p3.has_wild);
    try std.testing.expectEqualSlices(u8, "???????????", p3.fcb[1..12]);

    const p4 = try parseFcb("A:ab*");
    try std.testing.expectEqual(@as(u8, 1), p4.fcb[0]);
    try std.testing.expectEqualSlices(u8, "AB??????   ", p4.fcb[1..12]);

    const p5 = try parseFcb("C:");
    try std.testing.expectEqual(@as(u8, 3), p5.fcb[0]);
    try std.testing.expect(p5.has_drive and !p5.has_name);
    try std.testing.expectEqualSlices(u8, "           ", p5.fcb[1..12]);

    try std.testing.expectError(error.InvalidDrive, parseFcb("Q:FOO.TXT"));
    try std.testing.expectError(error.InvalidFilename, parseFcb(""));
    try std.testing.expectError(error.InvalidFilename, parseFcb(".TXT"));
    try std.testing.expectError(error.InvalidFilename, parseFcb("TOOLONGNAME.TXT"));
    try std.testing.expectError(error.InvalidFilename, parseFcb("FOO.TOOLONG"));
}

test "splitCommandLine and nextToken split commands and arguments" {
    try std.testing.expect(splitCommandLine("   \t ") == null);

    const s1 = splitCommandLine("  DIR   B:*.TXT  ").?;
    try std.testing.expectEqualStrings("DIR", s1.cmd);
    try std.testing.expectEqualStrings("B:*.TXT", s1.args);

    const s2 = splitCommandLine("RENAME OLD.TXT NEW.TXT").?;
    try std.testing.expectEqualStrings("RENAME", s2.cmd);
    var rest = s2.args;
    try std.testing.expectEqualStrings("OLD.TXT", nextToken(&rest).?);
    try std.testing.expectEqualStrings("NEW.TXT", nextToken(&rest).?);
    try std.testing.expect(nextToken(&rest) == null);

    const s3 = splitCommandLine("CD \\").?;
    try std.testing.expectEqualStrings("CD", s3.cmd);
    try std.testing.expectEqualStrings("\\", s3.args);
}

test "formatPromptWithDir translates \\ to / for CP/M, FAT (DH=0xFA), and tdfsd prompts" {
    var out: [160]u8 = undefined;

    // CP/M (no dir_path)
    try std.testing.expectEqualStrings("0A}", formatPromptWithDir(0, 0, false, null, &out));
    try std.testing.expectEqualStrings("3B}", formatPromptWithDir(3, 1, false, null, &out));

    // FAT (is_fat = true, omits user)
    try std.testing.expectEqualStrings("A}", formatPromptWithDir(0, 0, true, "\\", &out));
    try std.testing.expectEqualStrings("A/SUB}", formatPromptWithDir(0, 0, true, "\\SUB", &out));
    try std.testing.expectEqualStrings("C/SUB/FOO}", formatPromptWithDir(5, 2, true, "\\SUB\\FOO\x00extra", &out));

    // tdfsd (is_fat = false, user 0 shows dir, user > 0 hides dir)
    try std.testing.expectEqualStrings("0A}", formatPromptWithDir(0, 0, false, "\\", &out));
    try std.testing.expectEqualStrings("0A/SUB}", formatPromptWithDir(0, 0, false, "\\SUB", &out));
    try std.testing.expectEqualStrings("1A}", formatPromptWithDir(1, 0, false, "\\SUB", &out));
}

test "parseDriveUserSwitch parses B:, 3:, 3B:, B3: and rejects invalid" {
    const s1 = try parseDriveUserSwitch("b:");
    try std.testing.expectEqual(@as(?u8, 1), s1.drive);
    try std.testing.expectEqual(@as(?u8, null), s1.user);

    const s2 = try parseDriveUserSwitch("3:");
    try std.testing.expectEqual(@as(?u8, null), s2.drive);
    try std.testing.expectEqual(@as(?u8, 3), s2.user);

    const s3 = try parseDriveUserSwitch("3B:");
    try std.testing.expectEqual(@as(?u8, 1), s3.drive);
    try std.testing.expectEqual(@as(?u8, 3), s3.user);

    const s4 = try parseDriveUserSwitch("b31:");
    try std.testing.expectEqual(@as(?u8, 1), s4.drive);
    try std.testing.expectEqual(@as(?u8, 31), s4.user);

    try std.testing.expectError(error.InvalidDrive, parseDriveUserSwitch("Q:"));
    try std.testing.expectError(error.InvalidUser, parseDriveUserSwitch("32:"));
    try std.testing.expectError(error.InvalidUser, parseDriveUserSwitch("A32:"));
    try std.testing.expectError(error.NotSwitch, parseDriveUserSwitch("DIR"));
    try std.testing.expectError(error.NotSwitch, parseDriveUserSwitch(":"));
}

test "nextChainedCommand always splits on \\ (no FIXPTH) and keeps / in paths" {
    var rest: []const u8 = "1:\\USER\\DRIVE";
    const c1 = nextChainedCommand(&rest).?;
    try std.testing.expectEqualStrings("1:", c1.cmd);
    try std.testing.expectEqualStrings("", c1.args);
    const c2 = nextChainedCommand(&rest).?;
    try std.testing.expectEqualStrings("USER", c2.cmd);
    try std.testing.expectEqualStrings("", c2.args);
    const c3 = nextChainedCommand(&rest).?;
    try std.testing.expectEqualStrings("DRIVE", c3.cmd);
    try std.testing.expectEqualStrings("", c3.args);
    try std.testing.expect(nextChainedCommand(&rest) == null);

    var path_rest: []const u8 = "CD SUB\\DIR\\CD /";
    const p1 = nextChainedCommand(&path_rest).?;
    try std.testing.expectEqualStrings("CD", p1.cmd);
    try std.testing.expectEqualStrings("SUB", p1.args);
    const p2 = nextChainedCommand(&path_rest).?;
    try std.testing.expectEqualStrings("DIR", p2.cmd);
    try std.testing.expectEqualStrings("", p2.args);
    const p3 = nextChainedCommand(&path_rest).?;
    try std.testing.expectEqualStrings("CD", p3.cmd);
    try std.testing.expectEqualStrings("/", p3.args);
    try std.testing.expect(nextChainedCommand(&path_rest) == null);

    var slash_rest: []const u8 = "MKDIR A:/SUB1/SUB2";
    const mk = nextChainedCommand(&slash_rest).?;
    try std.testing.expectEqualStrings("MKDIR", mk.cmd);
    try std.testing.expectEqualStrings("A:/SUB1/SUB2", mk.args);
    try std.testing.expect(nextChainedCommand(&slash_rest) == null);
}

test "cpmDaysToYmd converts CP/M 1978 epoch days accurately" {
    const d1 = cpmDaysToYmd(1);
    try std.testing.expectEqual(@as(u16, 1978), d1.year);
    try std.testing.expectEqual(@as(u8, 1), d1.month);
    try std.testing.expectEqual(@as(u8, 1), d1.day);

    const d2 = cpmDaysToYmd(365);
    try std.testing.expectEqual(@as(u16, 1978), d2.year);
    try std.testing.expectEqual(@as(u8, 12), d2.month);
    try std.testing.expectEqual(@as(u8, 31), d2.day);

    // 2000-02-29 is leap day: 1978..1999 = 22 years (5 leap years: 80,84,88,92,96) -> 8035 + 31 + 29 = 8095
    const d3 = cpmDaysToYmd(8095);
    try std.testing.expectEqual(@as(u16, 2000), d3.year);
    try std.testing.expectEqual(@as(u8, 2), d3.month);
    try std.testing.expectEqual(@as(u8, 29), d3.day);
}

test "parseDeleteArgs handles ;N option and invalid syntax" {
    const d1 = try parseDeleteArgs("FOO.TXT");
    try std.testing.expectEqualStrings("FOO.TXT", d1.spec);
    try std.testing.expect(!d1.no_confirm);

    const d2 = try parseDeleteArgs("*.TXT;N");
    try std.testing.expectEqualStrings("*.TXT", d2.spec);
    try std.testing.expect(d2.no_confirm);

    const d3 = try parseDeleteArgs("*.TXT ;n");
    try std.testing.expectEqualStrings("*.TXT", d3.spec);
    try std.testing.expect(d3.no_confirm);

    try std.testing.expectError(error.MissingArg, parseDeleteArgs("   "));
    try std.testing.expectError(error.InvalidOption, parseDeleteArgs("*.TXT;X"));
}

test "AUTUSR = 0x83 sets both prompt user (3A}) and netreq session user to 3" {
    const saved_cfg = sysgen_par.sys_config;
    defer sysgen_par.sys_config = saved_cfg;

    sysgen_par.sys_config = sysgen_par.SysConfig.defaultConfig();
    sysgen_par.sys_config.autusr = 0x83;
    netreq.init();

    const sess = try netreq.currentSession();
    try std.testing.expectEqual(@as(u8, 3), sess.user);
    try std.testing.expectEqual(@as(u8, 0), sess.current_drive);
    try std.testing.expect(sess.logged_on);
    try std.testing.expect(sess.privileged);

    var prompt_buf: [16]u8 = undefined;
    const prompt = formatPrompt(sess.user, sess.current_drive, &prompt_buf);
    try std.testing.expectEqualStrings("3A}", prompt);
}

const TestPageAllocCtx = struct {
    allocator: std.mem.Allocator,
    fail_after: ?usize = null,
    allocs: usize = 0,
    live_pages: usize = 0,

    fn pageAlloc(self: *@This()) PageAlloc {
        return .{
            .ctx = self,
            .allocPage = allocFn,
            .freePage = freeFn,
        };
    }

    fn allocFn(ctx_raw: *anyopaque) ?[*]align(skip_page_size) u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx_raw));
        if (self.fail_after) |limit| {
            if (self.allocs >= limit) return null;
        }
        const slice = self.allocator.alignedAlloc(u8, .fromByteUnits(skip_page_size), skip_page_size) catch return null;
        self.allocs += 1;
        self.live_pages += 1;
        return slice.ptr;
    }

    fn freeFn(ctx_raw: *anyopaque, ptr: [*]align(skip_page_size) u8) void {
        const self: *@This() = @ptrCast(@alignCast(ctx_raw));
        self.live_pages -= 1;
        self.allocator.free(ptr[0..skip_page_size]);
    }
};

const MockFile = struct {
    name11: [11]u8,
    deleted: bool = false,
    fail_delete: bool = false,
    decline_prompt: bool = false,
    prompt_count: usize = 0,
    attr_mask: u8 = 0,
};

const MockDeleteOps = struct {
    files: []MockFile,
    expected_srch_fcb: [36]u8,
    dma: [128]u8 = @splat(0),
    search_idx: usize = 0,
    search_active: bool = false,
    search_first_calls: usize = 0,
    ambiguous_prompts: usize = 0,
    confirm_individual: bool = true,
    reset_search_on_delete: bool = true,
    abort_after_prompts: ?usize = null,
    prompts_seen: usize = 0,
    out_buf: [16384]u8 = undefined,
    out_len: usize = 0,

    fn matchesPattern(name11: *const [11]u8, pat11: *const [11]u8) bool {
        for (0..11) |i| {
            if (pat11[i] != '?' and name11[i] != pat11[i]) return false;
        }
        return true;
    }

    fn nextMatch(self: *@This(), fcb: *const [36]u8) u8 {
        while (self.search_idx < self.files.len) {
            const idx = self.search_idx;
            self.search_idx += 1;
            const f = &self.files[idx];
            if (f.deleted) continue;
            if (!matchesPattern(&f.name11, fcb[1..12])) continue;
            @memset(&self.dma, 0);
            self.dma[0] = 0;
            for (0..11) |i| {
                self.dma[1 + i] = f.name11[i] | (if (i >= 8) f.attr_mask else 0);
            }
            return 0;
        }
        self.search_active = false;
        return 0xFF;
    }

    fn checkAbort(self: *@This()) error{Aborted}!void {
        if (self.abort_after_prompts) |limit| {
            if (self.prompts_seen >= limit) return error.Aborted;
        }
    }

    fn searchFirst(self: *@This(), fcb: *[36]u8) error{Aborted}!u8 {
        try self.checkAbort();
        // Verify each batch starts with a fresh copy of parsed.fcb.
        std.debug.assert(std.mem.eql(u8, fcb[0..12], self.expected_srch_fcb[0..12]));
        self.search_first_calls += 1;
        self.search_active = true;
        self.search_idx = 0;
        return self.nextMatch(fcb);
    }

    fn searchNext(self: *@This(), fcb: *[36]u8) error{ Aborted, SearchCursorLost }!u8 {
        try self.checkAbort();
        if (!self.search_active) return error.SearchCursorLost;
        return self.nextMatch(fcb);
    }

    fn dmaBuf(self: *@This()) *const [128]u8 {
        return &self.dma;
    }

    fn fDelete(self: *@This(), fcb: *[36]u8) error{Aborted}!u8 {
        try self.checkAbort();
        if (self.reset_search_on_delete) {
            // Simulate a server that clobbers directory search state on C-19.
            self.search_active = false;
        }
        for (self.files) |*f| {
            if (!f.deleted and std.mem.eql(u8, &f.name11, fcb[1..12])) {
                if (f.fail_delete) return 0xFF;
                f.deleted = true;
                return 0;
            }
        }
        return 0xFF;
    }

    fn promptYesNo(self: *@This(), prompt: []const u8) error{Aborted}!bool {
        try self.checkAbort();
        if (std.mem.eql(u8, prompt, "Ambiguous filename: confirm individual files (y/n)? ")) {
            self.ambiguous_prompts += 1;
            return self.confirm_individual;
        }
        self.prompts_seen += 1;
        for (self.files) |*f| {
            var name_buf: [12]u8 = undefined;
            const s = formatName83Trimmed(&f.name11, &name_buf);
            var expected: [48]u8 = undefined;
            const exp_p = std.fmt.bufPrint(&expected, "Delete {s} (y/n)? ", .{s}) catch unreachable;
            if (std.mem.eql(u8, prompt, exp_p)) {
                f.prompt_count += 1;
                return !f.decline_prompt;
            }
        }
        @panic("unexpected prompt in MockDeleteOps");
    }

    fn writeStr(self: *@This(), s: []const u8) void {
        if (self.out_len + s.len <= self.out_buf.len) {
            @memcpy(self.out_buf[self.out_len .. self.out_len + s.len], s);
            self.out_len += s.len;
        }
    }

    fn output(self: *const @This()) []const u8 {
        return self.out_buf[0..self.out_len];
    }
};

fn makeTmpName11(prefix: u8, idx: usize) [11]u8 {
    var raw: [16]u8 = undefined;
    const spec = std.fmt.bufPrint(&raw, "{c}{d}.TMP", .{ prefix, idx }) catch unreachable;
    const p = parseFcb(spec) catch unreachable;
    return p.fcb[1..12].*;
}

test "deleteWildcard deletes 300 and 600 files with ;N across multiple batches and 0 pages allocated" {
    for ([_]usize{ 300, 600 }) |total| {
        const files = try std.testing.allocator.alloc(MockFile, total);
        defer std.testing.allocator.free(files);
        for (files, 0..) |*f, i| {
            f.* = .{
                .name11 = makeTmpName11('E', i),
                // Also verify bit 7 attributes are stripped cleanly.
                .attr_mask = if (i % 7 == 0) 0x80 else 0,
            };
        }

        const parsed = try parseFcb("E*.TMP");
        var batch: [256][11]u8 = undefined;
        var page_ctx: TestPageAllocCtx = .{ .allocator = std.testing.allocator };
        var ops: MockDeleteOps = .{
            .files = files,
            .expected_srch_fcb = parsed.fcb,
            .reset_search_on_delete = true,
        };

        try deleteWildcard(&parsed.fcb, true, &batch, page_ctx.pageAlloc(), &ops);
        try std.testing.expectEqual(@as(usize, 0), page_ctx.allocs);
        try std.testing.expectEqual(@as(usize, 0), page_ctx.live_pages);
        try std.testing.expectEqual(@as(usize, 0), ops.ambiguous_prompts);
        try std.testing.expectEqual(@as(usize, (total + 255) / 256), ops.search_first_calls);
        for (files) |f| {
            try std.testing.expect(f.deleted);
        }
    }
}

test "deleteWildcard interactive confirmation across 300 files prompts once per file and preserves declined" {
    const files = try std.testing.allocator.alloc(MockFile, 300);
    defer std.testing.allocator.free(files);
    for (files, 0..) |*f, i| {
        // Decline files in both batch 1 (<256) and batch 2 (>=256).
        const decline = (i == 5 or i == 100 or i == 255 or i == 260 or i == 299);
        f.* = .{
            .name11 = makeTmpName11('C', i),
            .decline_prompt = decline,
        };
    }

    const parsed = try parseFcb("C*.TMP");
    var batch: [256][11]u8 = undefined;
    var page_ctx: TestPageAllocCtx = .{ .allocator = std.testing.allocator };
    var ops: MockDeleteOps = .{
        .files = files,
        .expected_srch_fcb = parsed.fcb,
        .confirm_individual = true,
        .reset_search_on_delete = true,
    };

    try deleteWildcard(&parsed.fcb, false, &batch, page_ctx.pageAlloc(), &ops);
    try std.testing.expectEqual(@as(usize, 1), ops.ambiguous_prompts);
    try std.testing.expectEqual(@as(usize, 1), page_ctx.allocs);
    try std.testing.expectEqual(@as(usize, 0), page_ctx.live_pages);
    for (files) |f| {
        try std.testing.expectEqual(@as(usize, 1), f.prompt_count);
        try std.testing.expectEqual(!f.decline_prompt, f.deleted);
    }
}

test "deleteWildcard terminates without infinite loop when all 400 files fail fDelete" {
    const files = try std.testing.allocator.alloc(MockFile, 400);
    defer std.testing.allocator.free(files);
    for (files, 0..) |*f, i| {
        f.* = .{
            .name11 = makeTmpName11('F', i),
            .fail_delete = true,
        };
    }

    const parsed = try parseFcb("F*.TMP");
    var batch: [256][11]u8 = undefined;
    var page_ctx: TestPageAllocCtx = .{ .allocator = std.testing.allocator };
    var ops: MockDeleteOps = .{
        .files = files,
        .expected_srch_fcb = parsed.fcb,
    };

    try deleteWildcard(&parsed.fcb, true, &batch, page_ctx.pageAlloc(), &ops);
    try std.testing.expectEqual(@as(usize, 2), ops.search_first_calls);
    // 400 entries > 370 entries per 4 KB page -> 2 pages allocated and freed.
    try std.testing.expectEqual(@as(usize, 2), page_ctx.allocs);
    try std.testing.expectEqual(@as(usize, 0), page_ctx.live_pages);
    for (files) |f| {
        try std.testing.expect(!f.deleted);
    }
}

test "deleteWildcard boundary cases: 0 files, 256 files (1 pass), and 257 files (2 passes)" {
    // 0 files
    {
        var files = [_]MockFile{};
        const parsed = try parseFcb("Z*.TMP");
        var batch: [256][11]u8 = undefined;
        var page_ctx: TestPageAllocCtx = .{ .allocator = std.testing.allocator };
        var ops: MockDeleteOps = .{
            .files = &files,
            .expected_srch_fcb = parsed.fcb,
        };
        try deleteWildcard(&parsed.fcb, false, &batch, page_ctx.pageAlloc(), &ops);
        try std.testing.expectEqualStrings("File not found\r\n", ops.output());
        try std.testing.expectEqual(@as(usize, 0), ops.ambiguous_prompts);
        try std.testing.expectEqual(@as(usize, 0), page_ctx.allocs);
    }

    // Exactly 256 files -> only 1 search pass needed!
    {
        const files = try std.testing.allocator.alloc(MockFile, 256);
        defer std.testing.allocator.free(files);
        for (files, 0..) |*f, i| f.* = .{ .name11 = makeTmpName11('B', i) };

        const parsed = try parseFcb("B*.TMP");
        var batch: [256][11]u8 = undefined;
        var page_ctx: TestPageAllocCtx = .{ .allocator = std.testing.allocator };
        var ops: MockDeleteOps = .{
            .files = files,
            .expected_srch_fcb = parsed.fcb,
        };
        try deleteWildcard(&parsed.fcb, true, &batch, page_ctx.pageAlloc(), &ops);
        try std.testing.expectEqual(@as(usize, 1), ops.search_first_calls);
        try std.testing.expectEqual(@as(usize, 0), page_ctx.allocs);
        for (files) |f| try std.testing.expect(f.deleted);
    }

    // 257 files -> 2 batches
    {
        const files = try std.testing.allocator.alloc(MockFile, 257);
        defer std.testing.allocator.free(files);
        for (files, 0..) |*f, i| f.* = .{ .name11 = makeTmpName11('B', i) };

        const parsed = try parseFcb("B*.TMP");
        var batch: [256][11]u8 = undefined;
        var page_ctx: TestPageAllocCtx = .{ .allocator = std.testing.allocator };
        var ops: MockDeleteOps = .{
            .files = files,
            .expected_srch_fcb = parsed.fcb,
        };
        try deleteWildcard(&parsed.fcb, true, &batch, page_ctx.pageAlloc(), &ops);
        try std.testing.expectEqual(@as(usize, 2), ops.search_first_calls);
        try std.testing.expectEqual(@as(usize, 0), page_ctx.allocs);
        for (files) |f| try std.testing.expect(f.deleted);
    }
}

test "deleteWildcard mid-batch Aborted frees SkipNameSet pages and OOM stops cleanly" {
    // Mid-batch Aborted after declining some files
    {
        const files = try std.testing.allocator.alloc(MockFile, 300);
        defer std.testing.allocator.free(files);
        for (files, 0..) |*f, i| {
            f.* = .{
                .name11 = makeTmpName11('A', i),
                .decline_prompt = (i < 5),
            };
        }

        const parsed = try parseFcb("A*.TMP");
        var batch: [256][11]u8 = undefined;
        var page_ctx: TestPageAllocCtx = .{ .allocator = std.testing.allocator };
        var ops: MockDeleteOps = .{
            .files = files,
            .expected_srch_fcb = parsed.fcb,
            .abort_after_prompts = 10,
        };

        try std.testing.expectError(error.Aborted, deleteWildcard(&parsed.fcb, false, &batch, page_ctx.pageAlloc(), &ops));
        try std.testing.expectEqual(@as(usize, 1), page_ctx.allocs);
        try std.testing.expectEqual(@as(usize, 0), page_ctx.live_pages);
    }

    // OOM on SkipNameSet stops gracefully without infinite loop
    {
        const files = try std.testing.allocator.alloc(MockFile, 10);
        defer std.testing.allocator.free(files);
        for (files, 0..) |*f, i| {
            f.* = .{
                .name11 = makeTmpName11('O', i),
                .fail_delete = true,
            };
        }

        const parsed = try parseFcb("O*.TMP");
        var batch: [256][11]u8 = undefined;
        var page_ctx: TestPageAllocCtx = .{ .allocator = std.testing.allocator, .fail_after = 0 };
        var ops: MockDeleteOps = .{
            .files = files,
            .expected_srch_fcb = parsed.fcb,
        };

        try deleteWildcard(&parsed.fcb, true, &batch, page_ctx.pageAlloc(), &ops);
        try std.testing.expect(std.mem.endsWith(u8, ops.output(), "Out of memory\r\n"));
        try std.testing.expectEqual(@as(usize, 0), page_ctx.live_pages);
    }
}
