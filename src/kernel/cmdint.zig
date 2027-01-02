//! TurboDOS Command Interpreter (`CMDINT`).
//!
//! Runs in the local-user process (`dspchr`), matching classic `CMDINT.A`:
//! - Drive-aware `QRYDRV`/`PRPATH` prompt (`0A}`, `A}`, `A/SUB}`, `0A/SUB}`)
//! - Bare drive/user switch (`B:`, `3:`, `3B:`, `B3:`)
//! - `\` (`CLSCHR`) command chaining
//! - External program lookup & load (`.R64`/`.R32`/`.X64`, then `.386` with
//!   `LOD386` and `.CMD` with `EMU86`; `SRHDRV` + root fallback, `FCD_FIRST`
//!   `T-0` reset after loading, `USRSAV` restore, `T-28` + `T-0` cleanup)
//! - Pending `BDOS 150` (`P_CLI`) command execution.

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
const lod386 = if (builtin.is_test) struct {} else @import("lod386.zig");
const emu86 = if (builtin.is_test) struct {} else @import("emu86.zig");
const domgr = if (builtin.is_test) struct {} else @import("domgr.zig");
const session = if (builtin.is_test) struct {} else @import("session.zig");
const logon = if (builtin.is_test) struct {} else @import("logon.zig");
const svcmgr = if (builtin.is_test) struct {} else @import("svcmgr.zig");
const svctab = @import("svctab.zig");
const conrdr = if (builtin.is_test) struct {
    const enabled = true;
    const Names = struct { input: []const u8 = "", output: []const u8 = "", append: bool = false };
} else @import("conrdr.zig");
const sysdsk = if (builtin.is_test) struct {} else @import("sysdsk.zig");
const autlod = if (builtin.is_test) struct {} else @import("autlod.zig");

pub const MAX_SAVED_LINES: usize = 16;
pub const MAX_LINE_LEN: usize = 1023;
/// For all saved lines of a session together.
const SAVED_TEXT: usize = 2560;
/// What fits after a command in the base page, where CP/M has it. A program for this
/// CPU finds the whole line in `elf_load.TAIL`.
const MAX_SHORT_TAIL: usize = 125;

/// The text is in `LineState.saved_text`, in the same order.
pub const SavedLine = struct {
    len: u16 = 0,
    quiet: bool = false,
    clbflg: bool = false,
};

pub const LineState = struct {
    cur_buf: [MAX_LINE_LEN]u8 = @splat(0),
    cur_pos: usize = 0,
    cur_len: usize = 0,
    cur_quiet: bool = false,
    restore_flag: bool = false,
    saved: [MAX_SAVED_LINES]SavedLine = @splat(.{}),
    saved_len: usize = 0,
    saved_text: [SAVED_TEXT]u8 = @splat(0),
    saved_text_len: usize = 0,

    pub fn clear(self: *LineState) void {
        self.cur_pos = 0;
        self.cur_len = 0;
        self.cur_quiet = false;
        self.restore_flag = false;
        self.saved_len = 0;
        self.saved_text_len = 0;
    }

    pub fn hasPendingOrSaved(self: *const LineState) bool {
        return self.cur_pos < self.cur_len or self.saved_len > 0 or self.restore_flag;
    }

    /// `line` may be the start of `cur_buf`.
    pub fn setLine(self: *LineState, line: []const u8) void {
        const n = @min(line.len, MAX_LINE_LEN);
        if (line.ptr != &self.cur_buf) @memcpy(self.cur_buf[0..n], line[0..n]);
        self.cur_pos = 0;
        self.cur_len = n;
        self.cur_quiet = (n > 0 and self.cur_buf[0] == '\\');
    }

    fn pushCurrent(self: *LineState) bool {
        const rem = std.mem.trim(u8, self.cur_buf[self.cur_pos..self.cur_len], " \t\r\n");
        if (self.saved_len >= MAX_SAVED_LINES or rem.len > SAVED_TEXT - self.saved_text_len) return false;
        self.saved[self.saved_len] = .{
            .len = @intCast(rem.len),
            .quiet = self.cur_quiet,
            .clbflg = self.restore_flag,
        };
        self.saved_len += 1;
        @memcpy(self.saved_text[self.saved_text_len..][0..rem.len], rem);
        self.saved_text_len += rem.len;
        return true;
    }

    /// `SAVCLB`: saves any remaining command text (or an empty marker if outer
    /// saved lines exist so nested EOFs do not prematurely pop outer lines).
    pub fn saveCommandLine(self: *LineState) bool {
        const rem = std.mem.trim(u8, self.cur_buf[self.cur_pos..self.cur_len], " \t\r\n");
        if (rem.len > 0 or self.saved_len > 0) {
            if (!self.pushCurrent()) return false;
        }
        self.cur_pos = 0;
        self.cur_len = 0;
        self.cur_quiet = false;
        self.restore_flag = false;
        return true;
    }

    /// `SCLFCN` (`T-18` / `BDOS 150` `P_CLI`): stacks any remaining current command
    /// text/restore_flag, installs `line` as active, and sets `cur_quiet` on leading `\`.
    pub fn sendCommandLine(self: *LineState, line: []const u8) bool {
        if (line.len == 0) return true;
        const rem = std.mem.trim(u8, self.cur_buf[self.cur_pos..self.cur_len], " \t\r\n");
        const should_restore = (rem.len > 0 or self.restore_flag);
        if (should_restore) {
            if (!self.pushCurrent()) return false;
        }
        self.setLine(line);
        self.restore_flag = should_restore;
        return true;
    }

    /// `SETCBF`: requests restoring the newest saved command line after the active line.
    pub fn setRestoreFlag(self: *LineState) void {
        self.restore_flag = true;
    }

    /// Pops one saved command line if `restore_flag` is set.
    pub fn popRestoredLine(self: *LineState) bool {
        if (!self.restore_flag) return false;
        self.restore_flag = false;
        if (self.saved_len == 0) return false;
        self.saved_len -= 1;
        const entry = self.saved[self.saved_len];
        self.restore_flag = entry.clbflg;
        self.cur_quiet = entry.quiet;
        self.cur_pos = 0;
        self.cur_len = entry.len;
        self.saved_text_len -= entry.len;
        @memcpy(self.cur_buf[0..entry.len], self.saved_text[self.saved_text_len..][0..entry.len]);
        return true;
    }

    pub fn nextPendingCommand(self: *LineState) ?SplitCmd {
        var rest: []const u8 = self.cur_buf[self.cur_pos..self.cur_len];
        const res = nextChainedCommand(&rest);
        self.cur_pos = self.cur_len - rest.len;
        if (res == null) {
            self.cur_pos = self.cur_len;
        }
        return res;
    }
};

var default_line_state: LineState = .{};

pub const LineStateProvider = *const fn () ?*LineState;
var line_state_provider: ?LineStateProvider = null;

pub fn setLineStateProvider(p: ?LineStateProvider) void {
    line_state_provider = p;
}

fn activeLineState() *LineState {
    return if (line_state_provider) |f| (f() orelse &default_line_state) else &default_line_state;
}

pub fn saveCommandLine() bool {
    return activeLineState().saveCommandLine();
}

pub fn clearSavedLines() void {
    activeLineState().clear();
}

pub fn setRestoreFlag() void {
    activeLineState().setRestoreFlag();
}

pub fn sendCommandLine(line: []const u8) bool {
    return activeLineState().sendCommandLine(line);
}

pub fn hasPendingOrSaved() bool {
    return activeLineState().hasPendingOrSaved();
}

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
    /// All of it, as it was typed.
    text: []const u8 = "",
};

/// Where the first of `stops` is that isn't between quotes, or the end.
/// A quote without its partner goes on to the end of the line.
fn endOfToken(text: []const u8, stops: []const u8) usize {
    var quoted = false;
    for (text, 0..) |ch, i| {
        if (ch == '"') quoted = !quoted else if (!quoted and std.mem.indexOfScalar(u8, stops, ch) != null) return i;
    }
    return text.len;
}

/// `"LETTER.TXT"` without its quotes.
fn unquote(tok: []const u8) []const u8 {
    if (tok.len < 2 or tok[0] != '"' or std.mem.indexOfScalar(u8, tok[1..], '"') != tok.len - 2) return tok;
    return tok[1 .. tok.len - 1];
}

/// Splits a command line into its leading command token and trimmed argument tail.
pub fn splitCommandLine(line: []const u8) ?SplitCmd {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;
    const i = endOfToken(trimmed, if (conrdr.enabled) " \t<>|" else " \t"); // `DIR>LIST.TXT`
    const cmd = unquote(trimmed[0..i]);
    const args = std.mem.trim(u8, trimmed[i..], " \t");
    return .{ .cmd = cmd, .args = args, .text = trimmed };
}

const RedirectError = error{ NoName, Twice };

/// Takes `> file`, `>> file` and `< file` off the arguments; the rest goes to `out`.
/// Null: there are none.
fn takeFiles(args: []const u8, names: *conrdr.Names, out: *[MAX_LINE_LEN]u8) RedirectError!?[]const u8 {
    names.* = .{};
    var n: usize = 0;
    var i: usize = 0;
    while (true) {
        const at = i + endOfToken(args[i..], "<>");
        @memcpy(out[n..][0 .. at - i], args[i..at]);
        n += at - i;
        if (at == args.len) break;
        const input = args[at] == '<';
        const append = !input and at + 1 < args.len and args[at + 1] == '>';
        const rest = args[at + 1 + @intFromBool(append) ..];
        const name = std.mem.trimStart(u8, rest, " \t");
        const len = endOfToken(name, " \t<>");
        if (len == 0) return error.NoName;
        const to = if (input) &names.input else &names.output;
        if (to.len != 0) return error.Twice;
        to.* = name[0..len];
        names.append = names.append or append;
        i = args.len - name.len + len;
    }
    if (names.input.len + names.output.len == 0) return null;
    return std.mem.trim(u8, out[0..n], " \t");
}

/// The commands between the `|` of a pipe.
const Parts = struct {
    rest: ?[]const u8,
    count: usize = 0,

    fn next(self: *Parts) ?[]const u8 {
        const text = self.rest orelse return null;
        const at = endOfToken(text, "|");
        self.rest = if (at == text.len) null else text[at + 1 ..];
        self.count += 1;
        return text[0..at];
    }

    /// Whether another one follows, or before the first `next` whether there is a pipe at all.
    fn more(self: Parts) bool {
        const rest = self.rest orelse return false;
        return self.count != 0 or endOfToken(rest, "|") != rest.len;
    }
};

/// `AUTOLOAD` and `BATCH` get their whole line: it has commands for later.
fn takesCommands(cmd: []const u8) bool {
    const parsed = parseFcb(cmd) catch return false;
    return std.mem.eql(u8, parsed.fcb[1..9], "AUTOLOAD") or std.mem.eql(u8, parsed.fcb[1..9], "BATCH   ");
}

pub fn nextToken(rest: *[]const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, rest.*, " \t");
    if (trimmed.len == 0) {
        rest.* = "";
        return null;
    }
    const i = endOfToken(trimmed, " \t");
    rest.* = std.mem.trimStart(u8, trimmed[i..], " \t");
    return trimmed[0..i];
}

/// Splits the next command from a `\`-separated (`CLSCHR`) command line.
/// `/` is the sole path separator, so `\` always separates commands, except in quotes.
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

        const sep = endOfToken(trimmed, "\\");
        if (sep < trimmed.len) {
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

// --- Interactive Shell Runtime ---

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

fn populateBasePage(base_addr: usize, args: []const u8) !void {
    var bp: [256]u8 = @splat(0);
    @memset(bp[0x5D..0x68], ' ');
    @memset(bp[0x6D..0x78], ' ');

    var rest = args;
    if (nextToken(&rest)) |tok1| {
        if (parseFcb(unquote(tok1))) |p1| {
            @memcpy(bp[0x5C..0x68], p1.fcb[0..12]);
        } else |_| {}
        if (nextToken(&rest)) |tok2| {
            if (parseFcb(unquote(tok2))) |p2| {
                @memcpy(bp[0x6C..0x78], p2.fcb[0..12]);
            } else |_| {}
        }
    }

    if (args.len > 0) {
        const max_copy: usize = @min(args.len, MAX_SHORT_TAIL);
        bp[0x80] = @intCast(1 + max_copy);
        bp[0x81] = ' ';
        @memcpy(bp[0x82 .. 0x82 + max_copy], args[0..max_copy]);
    }

    if (!hal.copyToUser(base_addr, &bp)) {
        return error.UserCopyFailed;
    }
}

fn tryOpenOnDriveWithRootFallback(fcb: *[36]u8, target_drv: u8, cur_drv: u8, try_current_cwd: bool) !u8 {
    if (try_current_cwd) {
        fcb[0] = target_drv + 1;
        fcb[6] |= 0x80;
        const rc = try osntry.fOpen(fcb);
        if (rc == 0) return 0;
    }

    var saved_cwd: [124]u8 = @splat(0);
    var out_drv: u8 = 0;
    const info = vfs.getcwdInfo(target_drv + 1, cur_drv, &out_drv, &saved_cwd) catch return 0xFF;
    const nul = std.mem.indexOfScalar(u8, &saved_cwd, 0) orelse saved_cwd.len;
    const cwd_slice = saved_cwd[0..nul];
    const is_nonroot = cwd_slice.len > 1 or (cwd_slice.len == 1 and cwd_slice[0] != '\\' and cwd_slice[0] != '/');
    if (info.al != 0 or !is_nonroot) return 0xFF;

    var root_cmd: [3]u8 = .{ 'A' + target_drv, ':', '/' };
    var restore_buf: [128]u8 = undefined;
    restore_buf[0] = 'A' + target_drv;
    restore_buf[1] = ':';
    const copy_len = @min(cwd_slice.len, restore_buf.len - 2);
    for (0..copy_len) |i| {
        restore_buf[2 + i] = if (cwd_slice[i] == '\\') '/' else cwd_slice[i];
    }
    const restore_path = restore_buf[0 .. 2 + copy_len];

    const ch_rc = vfs.chdir(cur_drv, &root_cmd) catch return 0xFF;
    if (ch_rc != 0) return 0xFF;
    defer _ = vfs.chdir(cur_drv, restore_path) catch {};

    fcb[0] = target_drv + 1;
    fcb[6] |= 0x80;
    return try osntry.fOpen(fcb);
}

/// A command failed: cancels the do-files and the rest of the command line.
fn commandFailed(reason: svctab.Reason) void {
    session.noteEnd(reason, 0);
    if (conrdr.enabled) conrdr.fail();
    cancelDoAndLines();
}

fn cancelDoAndLines() void {
    if (session.current()) |s| {
        if (s.warm == .running) s.warm = .failed;
    }
    domgr.cancelAll();
    activeLineState().clear();
}

/// File types to try for a command without one, on each drive in turn.
const default_types = blk: {
    const native: [3]u8 = hal.arch_ext[1..4].*;
    break :blk [_][3]u8{native} ++
        (if (lod386.enabled) [_][3]u8{"386".*} else [_][3]u8{}) ++
        (if (emu86.enabled) [_][3]u8{"CMD".*} else [_][3]u8{});
};

fn isType(fcb: *const [36]u8, comptime file_type: *const [3]u8) bool {
    for (fcb[9..12], file_type) |c, want| {
        if (c & 0x7F != want) return false; // bit 7 holds a file attribute
    }
    return true;
}

/// Opens the command file with the first of `types` that exists: on the drive
/// of the FCB, or on `search_drv` with its root directory as fallback.
fn openCommandFile(fcb: *[36]u8, types: []const [3]u8, search_drv: ?u8, cur_drv: u8) !u8 {
    const name = fcb.*;
    for (types) |t| {
        fcb.* = name;
        @memcpy(fcb[9..12], &t);
        // Per OPENCM in TurboDOS86/CMDINT.A, open command file read-only (f6' = bit 7 of byte 6).
        fcb[6] |= 0x80;
        const rc = if (search_drv) |drv|
            try tryOpenOnDriveWithRootFallback(fcb, drv, cur_drv, drv != cur_drv)
        else
            try osntry.fOpen(fcb);
        if (rc == 0) return 0;
    }
    fcb.* = name;
    return 0xFF;
}

/// The second drive for commands, 0 is A. Asked for only when the current drive doesn't
/// have the command, because the system disk may not be known yet.
fn searchDrive(number: u8) ?u8 {
    return switch (number) {
        0xFF => sysdsk.drive(),
        1...16 => number - 1,
        else => null,
    };
}

const Program = struct {
    /// The open file.
    fcb: [36]u8,
    is_386: bool,
    /// A `.CMD` file, which EMU86 is to open, or zeros.
    cmd_name: [12]u8,
};

/// False: it can't run, and the user has been told.
noinline fn openProgram(program: *Program, cmd: []const u8, args: []const u8) !bool {
    var parsed = parseFcb(cmd) catch return refuse(cmd, "Invalid command", .not_found);
    if (!parsed.has_name or parsed.has_wild) return refuse(cmd, "Invalid command", .not_found);

    const cur_drv = osntry.currentDrive() catch 0;
    const srhdrv = if (netreq.currentSession()) |log| log.srhdrv else |_| 0;

    var types: []const [3]u8 = &default_types;
    if (!std.mem.eql(u8, parsed.fcb[9..12], "   ")) types = &.{parsed.fcb[9..12].*};

    var open_rc = try openCommandFile(&parsed.fcb, types, null, cur_drv);
    if (open_rc != 0 and !parsed.has_drive) {
        if (searchDrive(srhdrv)) |drv| open_rc = try openCommandFile(&parsed.fcb, types, drv, cur_drv);
    }

    if (open_rc != 0) return refuse(cmd, "Command not found", .not_found);

    const is_386 = lod386.enabled and isType(&parsed.fcb, "386");
    const is_cmd = emu86.enabled and isType(&parsed.fcb, "CMD");
    if ((is_386 or is_cmd) and args.len > MAX_SHORT_TAIL) {
        _ = osntry.fClose(&parsed.fcb) catch {};
        return refuse(cmd, "Command line too long for this program", .load_error);
    }

    // A `.CMD` file is run by the program EMU86, which opens it again.
    var cmd_name: [12]u8 = @splat(0);
    if (is_cmd) {
        for (&cmd_name, parsed.fcb[0..12]) |*c, f| c.* = f & 0x7F; // without attributes
        if (cmd_name[0] == 0) cmd_name[0] = cur_drv + 1;
        _ = osntry.fClose(&parsed.fcb) catch {};

        parsed.fcb = @splat(0);
        @memcpy(parsed.fcb[1..9], "EMU86   ");
        open_rc = try openCommandFile(&parsed.fcb, default_types[0..1], null, cur_drv);
        if (open_rc != 0) {
            if (searchDrive(srhdrv)) |drv| open_rc = try openCommandFile(&parsed.fcb, default_types[0..1], drv, cur_drv);
        }
        if (open_rc != 0) return refuse(cmd, "EMU86" ++ hal.arch_ext ++ " not found", .not_found);
    }
    program.* = .{ .fcb = parsed.fcb, .is_386 = is_386, .cmd_name = cmd_name };
    return true;
}

fn refuse(cmd: []const u8, text: []const u8, reason: svctab.Reason) bool {
    conmgr.writeStr(cmd);
    conmgr.writeStr(" <-- ");
    conmgr.writeStr(text);
    conmgr.writeStr("\r\n");
    commandFailed(reason);
    return false;
}

noinline fn tryRunProgram(cmd: []const u8, args: []const u8) !void {
    const saved_user = osntry.currentUser() catch 0;
    const cfg = sysgen_par.readConfig();
    var program: Program = undefined;
    if (!try openProgram(&program, cmd, args)) return;
    const is_386 = lod386.enabled and program.is_386;
    const cmd_name = program.cmd_name;

    // Save current user (USRSAV in CMDINT.A) and restore on every exit path,
    // while preserving any drive change made via C-14.
    // A log-on or log-off stays, of course.
    const log = try netreq.currentSession();
    const log_count = log.log_count;
    defer if (log.log_count == log_count) netreq.setUser(saved_user) catch {};

    const service = if (session.current()) |s| s.service else null;
    const own_mb = if (service) |d| d.options.mem_mb else 0;
    const tpa_mb: usize = if (own_mb != 0) own_mb else cfg.tpamb;
    // A limit, not a size: the program gets memory where it touches it.
    const tpa_size: usize = if (is_386)
        lod386.TPA_SIZE
    else
        @min(std.math.mul(usize, tpa_mb, 1024 * 1024) catch std.math.maxInt(usize), hal.mmuMaxTpaSize());

    var ummu = hal.mmuCreateUser(tpa_size) catch |err| {
        _ = osntry.fClose(&program.fcb) catch {};
        osntry.endProgramCleanup();
        if (err == error.OutOfMemory) conmgr.writeStr("Not enough memory\r\n") else writeFmt("Program load error: {s}\r\n", .{@errorName(err)});
        commandFailed(.no_memory);
        return;
    };
    dspchr.setCurrentUserMmu(ummu);
    defer {
        dspchr.setCurrentUserMmu(null);
        hal.mmuDestroyUser(&ummu);
    }
    defer osntry.endProgramCleanup();

    const loaded = if (is_386)
        lod386.loadFromOpenFcb(&program.fcb)
    else
        elf_load.loadFromOpenFcb(&program.fcb, tpa_size);
    const entry = loaded catch |err| {
        if (err == error.Aborted) return error.Aborted;
        if (hal.takeUserOutOfMemory()) {
            conmgr.writeStr("Not enough memory\r\n");
            commandFailed(.no_memory);
            return;
        }
        writeFmt("Program load unsuccessful ({s})\r\n", .{@errorName(err)});
        commandFailed(.load_error);
        return;
    };
    if (session.isCurrentExiting()) return error.Aborted;

    // Reset loader session so the loaded program starts with FCD_FIRST (0x29).
    netreq.resetSession() catch {};

    if (is_386) {
        // The base page is at offset 0, and .386 programs expect capitals.
        var upper: [MAX_SHORT_TAIL]u8 = undefined;
        try populateBasePage(lod386.TPA_BASE, std.ascii.upperString(&upper, args));
    } else {
        try populateBasePage(elf_load.BASE_PAGE_ADDR, args);
        const len: u16 = @intCast(args.len);
        if (!hal.copyToUser(elf_load.TAIL, std.mem.asBytes(&len)) or
            !hal.copyToUser(elf_load.TAIL + 2, args)) return error.UserCopyFailed;
        if (emu86.enabled and cmd_name[0] != 0 and
            !hal.copyToUser(elf_load.BASE_PAGE_ADDR + emu86.BASE_PAGE_NAME, &cmd_name)) return error.UserCopyFailed;
    }

    osntry.resetProgramState();
    // Ctrl-S Ctrl-C while the program was loading: don't start it.
    try conmgr.checkAttention();
    if (conrdr.enabled and !try conrdr.open()) return commandFailed(.other_error);

    const fp_ptr = session.currentFpState();
    if (fp_ptr) |fp| fp.initialized = false;
    dspchr.setCurrentUserMode(true, fp_ptr);
    const exit = if (is_386) blk: {
        lod386.begin();
        defer lod386.end();
        break :blk hal.enterUser386(entry, lod386.INITIAL_SP);
    } else hal.enterUser(entry, elf_load.TPA_BASE + tpa_size);
    dspchr.setCurrentUserMode(false, null);
    conmgr.closeCode();
    if (conrdr.enabled) conrdr.close();
    switch (exit) {
        .exited => |code| {
            osntry.setReturnCode(code);
            session.noteEnd(.exited, code);
            if (conrdr.enabled and conrdr.tellProblem()) commandFailed(.other_error);
        },
        .fault => |f| {
            const n = hal.fault_names;
            writeFmt("\r\nProgram fault: " ++ n[0] ++ "=0x{x} " ++ n[1] ++ "=0x{x} " ++ n[2] ++ "=0x{x}\r\n", .{
                f.scause,
                f.sepc,
                f.stval,
            });
            commandFailed(.fault);
        },
        .no_memory => {
            conmgr.writeStr("\r\nNot enough memory\r\n");
            commandFailed(.no_memory);
        },
        .aborted => {
            if (!session.isCurrentExiting() and !(conrdr.enabled and conrdr.tellProblem())) {
                conmgr.writeStr("\r\n^C\r\n");
            }
            commandFailed(if (conmgr.takeWantedKeyboard()) .keyboard else .aborted);
            conmgr.clearAbort();
        },
    }
}

noinline fn executeSingleCommand(split: SplitCmd) !void {
    if (!conrdr.enabled or std.mem.indexOfAny(u8, split.text, "<>|") == null or takesCommands(split.cmd)) return executePlain(split);
    const kept = conrdr.begin(split.text) orelse {
        conmgr.writeStr("Not enough memory\r\n");
        return commandFailed(.no_memory);
    };
    defer conrdr.end();
    var parts: Parts = .{ .rest = kept.line };
    if (parts.more()) {
        // A mistake in the last command is found before the first one runs.
        while (parts.next()) |text| {
            const part = takePart(text, parts, kept.args) orelse return;
            var program: Program = undefined;
            if (!try openProgram(&program, part.cmd, part.args)) return;
            _ = try osntry.fClose(&program.fcb);
        }
        parts = .{ .rest = kept.line };
    }
    while (parts.next()) |text| {
        const part = takePart(text, parts, kept.args) orelse return;
        conrdr.want(part.names);
        if (part.names.pipe_in or part.names.pipe_out) {
            try tryRunProgram(part.cmd, part.args);
        } else {
            try executePlain(.{ .cmd = part.cmd, .args = part.args });
        }
        if (conrdr.hasFailed()) return;
    }
}

const Part = struct { cmd: []const u8, args: []const u8, names: conrdr.Names };

/// Null: there is a mistake in it, and the user has been told.
fn takePart(text: []const u8, parts: Parts, buf: *[MAX_LINE_LEN]u8) ?Part {
    var names: conrdr.Names = .{};
    const error_text = blk: {
        const split = splitCommandLine(text) orelse break :blk "| <-- Command missing\r\n";
        const args = takeFiles(split.args, &names, buf) catch |err| {
            conmgr.writeStr(split.args);
            break :blk if (err == error.NoName) " <-- Filename missing\r\n" else " <-- Only one file for the output and one for the input\r\n";
        };
        names.pipe_in = parts.count > 1;
        names.pipe_out = parts.more();
        if ((names.pipe_in and names.input.len != 0) or (names.pipe_out and names.output.len != 0)) {
            conmgr.writeStr(split.text);
            break :blk " <-- A pipe and a file at once\r\n";
        }
        return .{ .cmd = split.cmd, .args = args orelse split.args, .names = names };
    };
    conmgr.writeStr(error_text);
    commandFailed(.other_error);
    return null;
}

fn executePlain(split: SplitCmd) !void {
    const cmd = split.cmd;

    if (split.args.len == 0) {
        if (parseDriveUserSwitch(cmd)) |sw| {
            if (sw.drive) |d| {
                const rc = try osntry.drvSet(d);
                if (rc != 0) {
                    conmgr.writeStr("Invalid drive\r\n");
                    cancelDoAndLines();
                    return;
                }
            }
            if (sw.user) |u| {
                if (try osntry.fUserNum(u) != u) {
                    conmgr.writeStr("Privileged users only\r\n");
                    cancelDoAndLines();
                }
            }
            return;
        } else |err| switch (err) {
            error.InvalidDrive => {
                conmgr.writeStr("Invalid drive\r\n");
                cancelDoAndLines();
                return;
            },
            error.InvalidUser => {
                conmgr.writeStr("Invalid user number (0..31)\r\n");
                cancelDoAndLines();
                return;
            },
            error.NotSwitch => {},
        }
    }

    try tryRunProgram(cmd, split.args);
}

/// False: Ctrl-C, or the session ends.
fn waitForReturn(text: []const u8) bool {
    conmgr.writeStr(text);
    var buf: [80]u8 = undefined;
    _ = conmgr.readLine(&buf) catch return false;
    return !session.isCurrentExiting();
}

/// Nobody is logged on: runs `LOGON` from drive A, from the library for it or as
/// a global command. See `logon`.
fn runLogon(log: *netreq.Session) void {
    log.privileged = true;
    vfs.resetDirectories(); // `LOGON` and its files are in the root
    const log_count = log.log_count;
    for ([_]u8{ logon.USER, 0 }) |user| {
        log.user = user;
        var fcb = (parseFcb("A:LOGON") catch unreachable).fcb;
        const rc = openCommandFile(&fcb, default_types[0..1], null, 0) catch break;
        if (rc != 0) continue;
        _ = osntry.fClose(&fcb) catch {};
        tryRunProgram("A:LOGON" ++ hal.arch_ext, "") catch |err| {
            osntry.endProgramCleanup();
            if (err != error.Aborted) writeFmt("Unable to log on ({s})\r\n", .{@errorName(err)});
        };
        conmgr.clearAbort();
        break;
    } else conmgr.writeStr("A:LOGON" ++ hal.arch_ext ++ " not found\r\n");
    if (log.log_count == log_count) logon.nobody(log);
}

/// `COLDSTRT.AUT` runs once, not again when session 1 is started again.
var cold_done: bool = false;

/// Runs one command. An error ends the rest of the line and of the do-files.
fn runCommand(split: SplitCmd) void {
    executeSingleCommand(split) catch |err| switch (err) {
        error.Aborted, error.ServerAbort => {
            if (!session.isCurrentExiting()) conmgr.writeStr("\r\n^C\r\n");
            commandFailed(if (err == error.ServerAbort) .server_lost else .aborted);
            osntry.endProgramCleanup();
            conmgr.clearAbort();
        },
        error.LocalDriveNotImplemented => {
            conmgr.writeStr("Local drive not implemented\r\n");
            commandFailed(.other_error);
        },
        error.InvalidDrive => {
            conmgr.writeStr("Invalid drive\r\n");
            commandFailed(.other_error);
        },
        else => {
            writeFmt("Error: {s}\r\n", .{@errorName(err)});
            commandFailed(.other_error);
        },
    };
}

/// Runs what `autlod` has found. False: nothing.
fn runAutoload(found: autlod.Found) bool {
    switch (found) {
        .commands => |line| activeLineState().setLine(line),
        .program => |name| runCommand(.{ .cmd = name, .args = "" }),
        else => return false,
    }
    return true;
}

/// The warm start. False: ask the user for a command.
fn warmStart(s: *session.SessionCtx, privileged: bool) bool {
    if (s.warm == .failed) {
        // Not again and again without anybody there. Only a privileged user gets out.
        const text = if (privileged) "Press RETURN to go on, or Ctrl-C for the prompt: " else "Press RETURN to go on: ";
        if (waitForReturn(text)) {
            s.warm = .on;
        } else {
            conmgr.clearAbort();
            if (privileged) s.warm = .off;
            return true;
        }
    }
    // Commands like `A:` never wait, and the other sessions need the CPU too.
    if (s.warm == .running) dspchr.delay(1);
    const found = autlod.warm(s, &activeLineState().cur_buf) catch return true;
    return runAutoload(found);
}

/// Until a server answers. `tell`: says why it takes long, where the network
/// card can tell a missing cable from a missing server.
fn waitForLink(tell: bool) void {
    if (comptime !netreq.has_network) return;
    const TELL_AFTER = 5 * 50; // ticks: a new link takes up to 3 seconds
    var ticks: usize = 0;
    var told: ?bool = null;
    while (!link_v3.isUp() and !session.isCurrentExiting()) {
        dspchr.delay(1);
        ticks += 1;
        if (!tell) continue;
        // The card may still come: on USB, or with a driver from a file.
        const cable = hal.linkCable() orelse {
            ticks = 0;
            continue;
        };
        if (ticks < TELL_AFTER or told == cable) continue;
        told = cable;
        ticks = 0;
        conmgr.writeStr(if (cable)
            "The network cable is connected, but no tdfsd answers yet\r\n"
        else
            "No network link: check the cable\r\n");
    }
}

/// Runs the current session: commands from its console, or the one command line
/// of a service.
pub fn shellProc(_: usize) callconv(.c) void {
    const service = if (session.current()) |s| s.service else null;
    waitForLink(service == null and session.currentId() <= 1);

    osntry.initSession();
    vfs.resetDirectories(); // of a process that had this number before
    if (netreq.currentSession()) |log| {
        if (session.current()) |s| logon.begin(s, log);
    } else |_| {}
    osntry.syncLocalClockFromMaster();

    const sid = session.currentId();
    if (service) |def| {
        activeLineState().setLine(def.command());
        session.noteEnd(.exited, 0); // unless a command of the line fails
    } else if (sid <= 1) {
        if (comptime hal.has_start_screen) {
            if (comptime !netreq.has_network) conmgr.writeStr("Network     none (single-user system)\r\n\r\n") else writeFmt("Network     node {x:0>4}, server {x:0>4}\r\n\r\n", .{
                link_v3.myNode(),
                link_v3.peerNode(),
            });
        } else if (comptime !netreq.has_network) conmgr.writeStr("Single-user system\r\n") else writeFmt("Link up: node=0x{x:0>4}, peer=0x{x:0>4}\r\n", .{
            link_v3.myNode(),
            link_v3.peerNode(),
        });
    } else {
        writeFmt("Session {d} ready\r\n", .{sid});
    }

    var tried_logon = false;
    if (sid == 1 and !cold_done) {
        cold_done = true;
        _ = runAutoload(autlod.cold(&activeLineState().cur_buf));
    }
    while (true) {
        if (session.isCurrentExiting()) break;
        conmgr.clearAbort();
        if (service == null) conmgr.freshLine();
        // What a program has left behind after the log-off is not for the next user.
        if (logon.hasLoggedOff()) {
            cancelDoAndLines();
            vfs.resetDirectories(); // they are not for the next user
        }
        if (activeLineState().nextPendingCommand()) |split| {
            runCommand(split);
            if (session.isCurrentExiting()) break;
            continue;
        }

        if (activeLineState().popRestoredLine()) {
            continue;
        }

        if (service != null and !domgr.isActive()) break;

        activeLineState().cur_quiet = false;
        if (session.current()) |s| {
            const log = netreq.currentSession() catch break;
            switch (logon.next(s, log, tried_logon)) {
                .go_on => tried_logon = false,
                .end => break,
                .run_logon => {
                    // `LOGON` would read a do-file that `COLDSTRT.AUT` has started.
                    if (domgr.isActive()) {
                        conmgr.writeStr("Do-file ended: nobody is logged on\r\n");
                        cancelDoAndLines();
                    }
                    // Not again and again without anybody there.
                    if (!tried_logon or waitForReturn("Press RETURN to log on: ")) runLogon(log);
                    tried_logon = true;
                    continue;
                },
            }
        }
        if (session.current()) |s| if (service == null and !domgr.isActive()) {
            const privileged = (netreq.currentSession() catch break).privileged;
            if (warmStart(s, privileged)) continue;
        };
        if (svcmgr.enabled and service == null) if (svcmgr.takeNotice()) |text| conmgr.writeStr(text);
        printPrompt();
        // Nothing is left of the line before, so the next one can go right into its place:
        // it is too long for the stack.
        const line = &activeLineState().cur_buf;
        const len = conmgr.readLine(line) catch |err| {
            switch (err) {
                error.Aborted => {
                    if (session.isCurrentExiting()) break;
                    cancelDoAndLines();
                    conmgr.clearAbort();
                    continue;
                },
                error.EndOfInput => continue,
            }
        };
        if (session.isCurrentExiting()) break;
        activeLineState().setLine(line[0..len]);
    }

    if (session.current()) |sess| {
        const reason = sess.end_reason;
        const code = sess.end_code;
        const index = session.currentServiceIndex();
        session.destroy(sess);
        if (svcmgr.enabled) if (index) |i| svcmgr.serviceEnded(i, reason, code);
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

    const s3 = splitCommandLine("CD /").?;
    try std.testing.expectEqualStrings("CD", s3.cmd);
    try std.testing.expectEqualStrings("/", s3.args);
}

test "takeFiles" {
    var buf: [MAX_LINE_LEN]u8 = undefined;
    var names: conrdr.Names = undefined;
    const s = splitCommandLine("DIR>>\"B:My > list.txt\"").?;
    try std.testing.expectEqualStrings("DIR", s.cmd);
    try std.testing.expectEqualStrings("", (try takeFiles(s.args, &names, &buf)).?);
    try std.testing.expectEqualStrings("\"B:My > list.txt\"", names.output);
    try std.testing.expect(names.append);
    try std.testing.expectEqualStrings("a  \"<b>\" c", (try takeFiles("a < IN \"<b>\" c> B:\"x y\"/z", &names, &buf)).?);
    try std.testing.expectEqualStrings("IN", names.input);
    try std.testing.expectEqualStrings("B:\"x y\"/z", names.output);
    try std.testing.expect(!names.append);
    try std.testing.expectEqual(null, try takeFiles("\"a>b\" \"<", &names, &buf));
    for ([_][]const u8{ ">", "a >  ", "> > b", ">>> b", "<<b", "< > b" }) |line| try std.testing.expectError(error.NoName, takeFiles(line, &names, &buf));
    for ([_][]const u8{ "> a >> b", "<a <b" }) |line| try std.testing.expectError(error.Twice, takeFiles(line, &names, &buf));
    try std.testing.expectEqualStrings("DIR", splitCommandLine("DIR|more").?.cmd);
    var parts: Parts = .{ .rest = "DIR \"a|b\"|| more" };
    for ([_][]const u8{ "DIR \"a|b\"", "", " more" }, 1..) |want, i| {
        try std.testing.expect(parts.more());
        try std.testing.expectEqualStrings(want, parts.next().?);
        try std.testing.expectEqual(i, parts.count);
    }
    try std.testing.expect(parts.next() == null and !parts.more());
    parts = .{ .rest = "DIR \"|\"" };
    try std.testing.expect(!parts.more());
    try std.testing.expect(takesCommands("b:autoload.r64") and takesCommands("BATCH") and !takesCommands("DIR"));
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

test "between quotes a \\ and a space are ordinary characters" {
    const t = std.testing;
    var rest: []const u8 = "COPY \"My\\old Letters.txt\" B:\\\"b:type.x64\" B:\"a b\"c  \"d";
    const copy = nextChainedCommand(&rest).?;
    try t.expectEqualStrings("COPY", copy.cmd);
    try t.expectEqualStrings("\"My\\old Letters.txt\" B:", copy.args);
    const show = nextChainedCommand(&rest).?;
    try t.expectEqualStrings("b:type.x64", show.cmd);
    var args = show.args;
    try t.expectEqualStrings("B:\"a b\"c", nextToken(&args).?);
    try t.expectEqualStrings("\"d", nextToken(&args).?);
    try t.expect(nextToken(&args) == null and nextChainedCommand(&rest) == null);

    // A quote without its partner goes on to the end of the line.
    rest = "TYPE \"a b\\VER";
    try t.expectEqualStrings("\"a b\\VER", nextChainedCommand(&rest).?.args);
    try t.expect(nextChainedCommand(&rest) == null);
    for ([_][]const u8{ "\"", "\"a", "a\"b\"", "\"a\"b\"c\"" }) |odd| try t.expectEqualStrings(odd, unquote(odd));
    try t.expectEqualStrings("", unquote("\"\""));
}

test "saved lines of the full length" {
    const t = std.testing;
    var ls: LineState = .{};
    const long: [MAX_LINE_LEN - 2]u8 = @splat('x');
    // Two fit next to each other, and a third is refused without losing them.
    for ([_]bool{ true, true, false }, "abc") |fits, c| {
        ls.setLine(&([_]u8{ c, '\\' } ++ long));
        try t.expectEqualStrings(&.{c}, ls.nextPendingCommand().?.cmd);
        try t.expectEqual(fits, ls.saveCommandLine());
    }
    ls.setLine("");
    for (0..2) |_| {
        ls.setRestoreFlag();
        try t.expect(ls.popRestoredLine());
        try t.expectEqualStrings(&long, ls.nextPendingCommand().?.cmd);
    }
    try t.expectEqual(0, ls.saved_len + ls.saved_text_len);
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

test "LineState handles DO X\\VER, nested DO, P_CLI, and stack overflow" {
    var ls: LineState = .{};

    // 1. DO X\VER: DO X saves VER, X.DO runs, EOF sets restore_flag -> VER pops and runs.
    ls.setLine("DO X\\VER");
    const first = ls.nextPendingCommand().?;
    try std.testing.expectEqualStrings("DO", first.cmd);
    try std.testing.expectEqualStrings("X", first.args);
    try std.testing.expect(ls.saveCommandLine());
    try std.testing.expect(ls.nextPendingCommand() == null);
    try std.testing.expect(!ls.popRestoredLine());

    // Inside X.DO: run USER
    ls.setLine("USER");
    const x1 = ls.nextPendingCommand().?;
    try std.testing.expectEqualStrings("USER", x1.cmd);
    try std.testing.expect(ls.nextPendingCommand() == null);

    // X.DO hits EOF -> setRestoreFlag -> pop VER
    ls.setRestoreFlag();
    try std.testing.expect(ls.popRestoredLine());
    const restored = ls.nextPendingCommand().?;
    try std.testing.expectEqualStrings("VER", restored.cmd);
    try std.testing.expect(ls.nextPendingCommand() == null);
    try std.testing.expect(!ls.popRestoredLine());

    // 2. Nested DO inside DO OUTER\VER + P_CLI("1:") inside INNER.DO
    ls.clear();
    ls.setLine("DO OUTER\\VER");
    _ = ls.nextPendingCommand().?;
    try std.testing.expect(ls.saveCommandLine()); // saves "VER"

    // OUTER.DO runs DO INNER (no \)
    ls.setLine("DO INNER");
    _ = ls.nextPendingCommand().?;
    try std.testing.expect(ls.saveCommandLine()); // pushes empty marker so INNER EOF doesn't pop VER

    // INNER.DO runs USER 1 -> P_CLI("1:")
    ls.setLine("USER 1");
    _ = ls.nextPendingCommand().?;
    try std.testing.expect(ls.sendCommandLine("\\1:"));
    try std.testing.expect(ls.cur_quiet);
    const cli_cmd = ls.nextPendingCommand().?;
    try std.testing.expectEqualStrings("1:", cli_cmd.cmd);
    try std.testing.expect(!ls.popRestoredLine()); // VER must NOT pop yet!

    // INNER.DO hits EOF -> pops OUTER's empty marker, VER still protected
    ls.setRestoreFlag();
    try std.testing.expect(ls.popRestoredLine());
    try std.testing.expect(ls.nextPendingCommand() == null);

    // OUTER.DO hits EOF -> pops VER!
    ls.setRestoreFlag();
    try std.testing.expect(ls.popRestoredLine());
    const outer_restored = ls.nextPendingCommand().?;
    try std.testing.expectEqualStrings("VER", outer_restored.cmd);

    // 3. Stack overflow returns false
    ls.clear();
    for (0..MAX_SAVED_LINES) |_| {
        ls.setLine("A\\B");
        _ = ls.nextPendingCommand().?;
        try std.testing.expect(ls.saveCommandLine());
    }
    ls.setLine("A\\B");
    _ = ls.nextPendingCommand().?;
    try std.testing.expect(!ls.saveCommandLine());

    // 4. Tail-recursive DO LOOP without trailing CR/LF never grows saved stack (60+ rounds)
    ls.clear();
    ls.setLine("DO LOOP");
    const init_do = ls.nextPendingCommand().?;
    try std.testing.expectEqualStrings("DO", init_do.cmd);
    try std.testing.expect(ls.saveCommandLine());
    try std.testing.expectEqual(@as(usize, 0), ls.saved_len);
    try std.testing.expect(!ls.restore_flag);

    for (0..60) |_| {
        ls.setLine("VER");
        const ver_cmd = ls.nextPendingCommand().?;
        try std.testing.expectEqualStrings("VER", ver_cmd.cmd);
        try std.testing.expect(ls.nextPendingCommand() == null);

        // Last line of LOOP.DO has no trailing CR/LF -> EOF sets restore_flag before DO LOOP runs.
        ls.setLine("DO LOOP");
        ls.setRestoreFlag();
        const tail_do = ls.nextPendingCommand().?;
        try std.testing.expectEqualStrings("DO", tail_do.cmd);
        try std.testing.expectEqualStrings("LOOP", tail_do.args);
        try std.testing.expect(ls.saveCommandLine());
        try std.testing.expectEqual(@as(usize, 0), ls.saved_len);
        try std.testing.expect(!ls.restore_flag);
    }

    // 5. DO OUT\DATE where OUT.DO ends with DO INNER (no trailing CR/LF) still runs DATE
    ls.clear();
    ls.setLine("DO OUT\\DATE");
    const out_do = ls.nextPendingCommand().?;
    try std.testing.expectEqualStrings("DO", out_do.cmd);
    try std.testing.expectEqualStrings("OUT", out_do.args);
    try std.testing.expect(ls.saveCommandLine());
    try std.testing.expectEqual(@as(usize, 1), ls.saved_len);

    // OUT.DO's last line calls DO INNER without CR/LF -> EOF sets restore_flag before DO INNER activates.
    ls.setLine("DO INNER");
    ls.setRestoreFlag();
    const inner_do = ls.nextPendingCommand().?;
    try std.testing.expectEqualStrings("DO", inner_do.cmd);
    try std.testing.expectEqualStrings("INNER", inner_do.args);
    try std.testing.expect(ls.saveCommandLine());
    try std.testing.expectEqual(@as(usize, 2), ls.saved_len);
    try std.testing.expect(!ls.restore_flag);

    // INNER.DO runs USER and hits EOF -> sets restore_flag
    ls.setLine("USER");
    _ = ls.nextPendingCommand().?;
    ls.setRestoreFlag();

    // First pop restores OUT.DO's empty marker with clbflg=true (since OUT.DO already hit EOF)
    try std.testing.expect(ls.popRestoredLine());
    try std.testing.expect(ls.nextPendingCommand() == null);
    try std.testing.expect(ls.restore_flag);

    // Second pop restores "DATE" from the original DO OUT\DATE line
    try std.testing.expect(ls.popRestoredLine());
    const date_cmd = ls.nextPendingCommand().?;
    try std.testing.expectEqualStrings("DATE", date_cmd.cmd);
    try std.testing.expect(!ls.restore_flag);
    try std.testing.expect(!ls.popRestoredLine());
}
