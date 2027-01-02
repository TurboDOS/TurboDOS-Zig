//! Shared TurboDOS User's Guide Chapter 5 (UG5) prompt and option helpers.

const std = @import("std");
const sys = @import("sys.zig");
const io = @import("io.zig");
const args = @import("args.zig");

pub const ConfirmMode = enum {
    all,
    ask_each,
};

pub const OptionFlags = struct {
    opt_a: bool = false,
    opt_b: bool = false,
    opt_c: bool = false,
    opt_d: bool = false,
    opt_e: bool = false,
    opt_l: bool = false,
    opt_n: bool = false,
    opt_r: bool = false,
    opt_x: bool = false,
    opt_y: bool = false,
    set_a: ?bool = null,
    set_f: ?bool = null,
    set_g: ?bool = null,
    set_r: ?bool = null,
    set_d: ?bool = null,

    pub fn hasAttrOps(self: OptionFlags) bool {
        return self.set_a != null or self.set_f != null or
            self.set_g != null or self.set_r != null or self.set_d != null;
    }

    pub fn hasNonDriveAttrOps(self: OptionFlags) bool {
        return self.set_a != null or self.set_f != null or
            self.set_g != null or self.set_d != null;
    }
};

pub const AllowedOptions = struct {
    a: bool = false,
    b: bool = false,
    c: bool = false,
    d: bool = false,
    e: bool = false,
    l: bool = false,
    n: bool = false,
    r: bool = false,
    x: bool = false,
    y: bool = false,
    attr_ops: bool = false,
};

pub const ParsedCmdArgs = struct {
    positional: [2][]const u8 = .{ "", "" },
    count: usize = 0,
    flags: OptionFlags = .{},
};

pub const ParseError = error{
    TooManyArgs,
    InvalidOption,
    ConflictingOptions,
};

fn setAttrOp(slot: *?bool, val: bool) ParseError!void {
    if (slot.* != null and slot.*.? != val) return error.ConflictingOptions;
    slot.* = val;
}

fn applyOptionStr(opt_str: []const u8, allowed: AllowedOptions, flags: *OptionFlags) ParseError!void {
    if (opt_str.len == 0) return error.InvalidOption;
    var parts = std.mem.splitScalar(u8, opt_str, ';');
    while (parts.next()) |part| {
        if (part.len == 0) return error.InvalidOption;
        var i: usize = 0;
        while (i < part.len) {
            const raw_c = part[i];
            if (raw_c == '+' or raw_c == '-') {
                if (!allowed.attr_ops) return error.InvalidOption;
                const val = (raw_c == '+');
                i += 1;
                if (i >= part.len or part[i] == '+' or part[i] == '-') return error.InvalidOption;
                while (i < part.len and part[i] != '+' and part[i] != '-') : (i += 1) {
                    switch (std.ascii.toUpper(part[i])) {
                        'A' => try setAttrOp(&flags.set_a, val),
                        'F' => try setAttrOp(&flags.set_f, val),
                        'G' => try setAttrOp(&flags.set_g, val),
                        'R' => try setAttrOp(&flags.set_r, val),
                        'D' => try setAttrOp(&flags.set_d, val),
                        else => return error.InvalidOption,
                    }
                }
                continue;
            }

            switch (std.ascii.toUpper(raw_c)) {
                'A' => {
                    if (!allowed.a) return error.InvalidOption;
                    flags.opt_a = true;
                },
                'B' => {
                    if (!allowed.b) return error.InvalidOption;
                    flags.opt_b = true;
                },
                'C' => {
                    if (!allowed.c) return error.InvalidOption;
                    flags.opt_c = true;
                },
                'D' => {
                    if (!allowed.d) return error.InvalidOption;
                    flags.opt_d = true;
                },
                'E' => {
                    if (!allowed.e) return error.InvalidOption;
                    flags.opt_e = true;
                },
                'L' => {
                    if (!allowed.l) return error.InvalidOption;
                    flags.opt_l = true;
                },
                'N' => {
                    if (!allowed.n) return error.InvalidOption;
                    flags.opt_n = true;
                },
                'R' => {
                    if (!allowed.r) return error.InvalidOption;
                    flags.opt_r = true;
                },
                'X' => {
                    if (!allowed.x) return error.InvalidOption;
                    flags.opt_x = true;
                },
                'Y' => {
                    if (!allowed.y) return error.InvalidOption;
                    flags.opt_y = true;
                },
                else => return error.InvalidOption,
            }
            i += 1;
        }
    }
    if (flags.opt_n and flags.opt_y) return error.ConflictingOptions;
    if (flags.opt_r and flags.opt_x) return error.ConflictingOptions;
}

/// Arguments with quotes around a part of them, such as `B:"My file"`, until the next call.
var unquoted: [2]args.TailBuffer = undefined;

/// Parses up to `max_positional` (0..2) positional arguments and UG5 `;options`
/// (both attached like `*.TMP;N` and spaced like `*.TMP ;N`, plus follow-up
/// `+RG`/`-A` tokens after `;` when `allowed.attr_ops` is enabled).
pub fn parseArgs(
    line: []const u8,
    max_positional: usize,
    allowed: AllowedOptions,
) ParseError!ParsedCmdArgs {
    var out: ParsedCmdArgs = .{};
    var rest = line;
    var saw_semi = false;
    while (args.nextToken(&rest)) |tok| {
        const split = args.splitOption(tok);
        if (split.opt) |opt_str| {
            saw_semi = true;
            try applyOptionStr(opt_str, allowed, &out.flags);
        } else if (allowed.attr_ops and saw_semi and tok.len > 0 and (tok[0] == '+' or tok[0] == '-')) {
            try applyOptionStr(tok, allowed, &out.flags);
            continue;
        }
        if (split.main.len > 0) {
            if (out.count >= max_positional) return error.TooManyArgs;
            // What stays quoted is an invalid name for the commands that use this.
            const name = args.unquote(split.main, &unquoted[out.count]) catch split.main;
            out.positional[out.count] = if (name.len > 0) name else split.main;
            out.count += 1;
        }
    }
    return out;
}

/// Merges command-line default options with an interactive directive's options
/// (directive options take precedence, per UG5).
pub fn mergeOptions(base: OptionFlags, override: OptionFlags) OptionFlags {
    var out = base;
    if (override.opt_a) out.opt_a = true;
    if (override.opt_b) out.opt_b = true;
    if (override.opt_c) out.opt_c = true;
    if (override.opt_d) out.opt_d = true;
    if (override.opt_e) out.opt_e = true;
    if (override.opt_l) out.opt_l = true;
    if (override.opt_n) {
        out.opt_n = true;
        out.opt_y = false;
    } else if (override.opt_y) {
        out.opt_y = true;
        out.opt_n = false;
    }
    if (override.opt_r) {
        out.opt_r = true;
        out.opt_x = false;
    } else if (override.opt_x) {
        out.opt_x = true;
        out.opt_r = false;
    }
    if (override.set_a) |v| out.set_a = v;
    if (override.set_f) |v| out.set_f = v;
    if (override.set_g) |v| out.set_g = v;
    if (override.set_r) |v| out.set_r = v;
    if (override.set_d) |v| out.set_d = v;
    return out;
}

pub fn parseConfirmArgs(line: []const u8, max_positional: usize) ParseError!ParsedCmdArgs {
    return parseArgs(line, max_positional, .{ .n = true, .y = true });
}

/// Determines wildcard confirmation mode using an injected prompt callback.
pub fn confirmWildcardModeWith(
    has_wild: bool,
    opt_n: bool,
    opt_y: bool,
    prompt_fn: *const fn ([]const u8) bool,
) ConfirmMode {
    if (opt_n) return .all;
    if (opt_y) return .ask_each;
    if (has_wild) {
        return if (prompt_fn("Ambiguous filename: confirm individual files (y/n)? "))
            .ask_each
        else
            .all;
    }
    return .all;
}

/// Prompts `"Ambiguous filename: confirm individual files (y/n)? "` when `has_wild`
/// and neither `;N` nor `;Y` was specified (`N` -> `.all`, `Y` -> `.ask_each`).
pub fn confirmWildcardMode(has_wild: bool, opt_n: bool, opt_y: bool) ConfirmMode {
    return confirmWildcardModeWith(has_wild, opt_n, opt_y, io.promptYesNo);
}

/// Extracts a trimmed line from a `C-10` (`cReadStr`) buffer, returning `null` if blank.
pub fn parseReadStrBuf(buf: *const [130]u8) ?[]const u8 {
    const n: usize = @min(@as(usize, buf[1]), 127);
    const trimmed = std.mem.trim(u8, buf[2 .. 2 + n], " \t\r\n");
    if (trimmed.len == 0) return null;
    return trimmed;
}

/// Prints `"*"` and reads an interactive line via `C-10` (`cReadStr`),
/// returning `null` on a blank line.
pub fn readInteractiveSpec(buf: *[130]u8) ?[]const u8 {
    buf.* = @splat(0);
    buf[0] = 127;
    io.writeScreen("*");
    _ = sys.cReadStr(buf);
    return parseReadStrBuf(buf);
}

/// Reads an arbitrary interactive prompt line via `C-10` (`cReadStr`).
pub fn readPromptLine(prompt_str: []const u8, buf: *[130]u8) ?[]const u8 {
    buf.* = @splat(0);
    buf[0] = 127;
    io.writeScreen(prompt_str);
    _ = sys.cReadStr(buf);
    return parseReadStrBuf(buf);
}

fn mockPromptTrue(p: []const u8) bool {
    _ = p;
    return true;
}

fn mockPromptFalse(p: []const u8) bool {
    _ = p;
    return false;
}

fn mockPromptPanic(p: []const u8) bool {
    _ = p;
    @panic("prompt should not have been called");
}

test "parseArgs handles attached and spaced options and rejects invalid/conflicting" {
    const p1 = try parseConfirmArgs("*.TMP;N", 1);
    try std.testing.expectEqual(@as(usize, 1), p1.count);
    try std.testing.expectEqualStrings("*.TMP", p1.positional[0]);
    try std.testing.expect(p1.flags.opt_n and !p1.flags.opt_y);

    const p2 = try parseConfirmArgs("*.TMP ;y", 1);
    try std.testing.expectEqual(@as(usize, 1), p2.count);
    try std.testing.expectEqualStrings("*.TMP", p2.positional[0]);
    try std.testing.expect(!p2.flags.opt_n and p2.flags.opt_y);

    const p3 = try parseConfirmArgs("OLD.TXT NEW.TXT ;N", 2);
    try std.testing.expectEqual(@as(usize, 2), p3.count);
    try std.testing.expectEqualStrings("OLD.TXT", p3.positional[0]);
    try std.testing.expectEqualStrings("NEW.TXT", p3.positional[1]);
    try std.testing.expect(p3.flags.opt_n);

    const p4 = try parseArgs("A:/SUB/*.TXT ;D ;L", 1, .{ .d = true, .l = true });
    try std.testing.expectEqual(@as(usize, 1), p4.count);
    try std.testing.expectEqualStrings("A:/SUB/*.TXT", p4.positional[0]);
    try std.testing.expect(p4.flags.opt_d and p4.flags.opt_l);

    const p5 = try parseArgs("A:/SUB;DL", 1, .{ .d = true, .l = true });
    try std.testing.expectEqualStrings("A:/SUB", p5.positional[0]);
    try std.testing.expect(p5.flags.opt_d and p5.flags.opt_l);

    const p6 = try parseArgs("\"OLD.TXT\";N \"\"", 2, .{ .n = true });
    try std.testing.expectEqualStrings("OLD.TXT", p6.positional[0]);
    try std.testing.expectEqualStrings("\"\"", p6.positional[1]);
    try std.testing.expect(p6.flags.opt_n);

    try std.testing.expectError(error.InvalidOption, parseConfirmArgs("FOO.TXT;P", 1));
    try std.testing.expectError(error.InvalidOption, parseConfirmArgs("FOO.TXT;", 1));
    try std.testing.expectError(error.ConflictingOptions, parseConfirmArgs("*.TMP;N ;Y", 1));
    try std.testing.expectError(error.TooManyArgs, parseConfirmArgs("A B", 1));

    const copy_opts = try parseArgs("*.DAT B: ;NE;C;A", 2, .{
        .a = true,
        .b = true,
        .c = true,
        .e = true,
        .n = true,
        .r = true,
        .x = true,
        .y = true,
    });
    try std.testing.expectEqual(@as(usize, 2), copy_opts.count);
    try std.testing.expect(copy_opts.flags.opt_a and copy_opts.flags.opt_c and copy_opts.flags.opt_e and copy_opts.flags.opt_n);
    try std.testing.expect(!copy_opts.flags.opt_b and !copy_opts.flags.opt_r and !copy_opts.flags.opt_x);

    try std.testing.expectError(error.ConflictingOptions, parseArgs("A B ;R ;X", 2, .{ .r = true, .x = true }));

    const set_opts = try parseArgs("*.COM ;N +RG -A ;+D ;-F", 1, .{
        .n = true,
        .y = true,
        .attr_ops = true,
    });
    try std.testing.expectEqual(@as(usize, 1), set_opts.count);
    try std.testing.expect(set_opts.flags.opt_n);
    try std.testing.expectEqual(@as(?bool, true), set_opts.flags.set_r);
    try std.testing.expectEqual(@as(?bool, true), set_opts.flags.set_g);
    try std.testing.expectEqual(@as(?bool, false), set_opts.flags.set_a);
    try std.testing.expectEqual(@as(?bool, true), set_opts.flags.set_d);
    try std.testing.expectEqual(@as(?bool, false), set_opts.flags.set_f);

    try std.testing.expectError(error.ConflictingOptions, parseArgs("A ;+R ;-R", 1, .{ .attr_ops = true }));
    try std.testing.expectError(error.InvalidOption, parseArgs("A ;+", 1, .{ .attr_ops = true }));
    try std.testing.expectError(error.InvalidOption, parseArgs("A ;+Q", 1, .{ .attr_ops = true }));

    const merged = mergeOptions(
        .{ .opt_n = true, .opt_r = true, .set_r = true },
        .{ .opt_y = true, .opt_x = true, .set_r = false, .opt_e = true },
    );
    try std.testing.expect(!merged.opt_n and merged.opt_y);
    try std.testing.expect(!merged.opt_r and merged.opt_x);
    try std.testing.expect(merged.opt_e);
    try std.testing.expectEqual(@as(?bool, false), merged.set_r);
}

test "confirmWildcardModeWith handles wildcard, ;N, ;Y, and user response" {
    try std.testing.expectEqual(ConfirmMode.all, confirmWildcardModeWith(false, false, false, mockPromptPanic));
    try std.testing.expectEqual(ConfirmMode.all, confirmWildcardModeWith(true, true, false, mockPromptPanic));
    try std.testing.expectEqual(ConfirmMode.ask_each, confirmWildcardModeWith(true, false, true, mockPromptPanic));
    try std.testing.expectEqual(ConfirmMode.ask_each, confirmWildcardModeWith(true, false, false, mockPromptTrue));
    try std.testing.expectEqual(ConfirmMode.all, confirmWildcardModeWith(true, false, false, mockPromptFalse));
}

test "parseReadStrBuf trims input and returns null on blank" {
    var buf: [130]u8 = @splat(0);
    buf[0] = 127;
    buf[1] = 3;
    @memcpy(buf[2..5], "   ");
    try std.testing.expect(parseReadStrBuf(&buf) == null);

    const line = "  *.TMP ;N ";
    buf[1] = @intCast(line.len);
    @memcpy(buf[2 .. 2 + line.len], line);
    try std.testing.expectEqualStrings("*.TMP ;N", parseReadStrBuf(&buf).?);
}
