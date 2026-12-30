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
    opt_d: bool = false,
    opt_l: bool = false,
    opt_n: bool = false,
    opt_y: bool = false,
};

pub const AllowedOptions = struct {
    d: bool = false,
    l: bool = false,
    n: bool = false,
    y: bool = false,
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

fn applyOptionStr(opt_str: []const u8, allowed: AllowedOptions, flags: *OptionFlags) ParseError!void {
    if (opt_str.len == 0) return error.InvalidOption;
    var parts = std.mem.splitScalar(u8, opt_str, ';');
    while (parts.next()) |part| {
        if (part.len == 0) return error.InvalidOption;
        for (part) |raw_c| {
            switch (std.ascii.toUpper(raw_c)) {
                'D' => {
                    if (!allowed.d) return error.InvalidOption;
                    flags.opt_d = true;
                },
                'L' => {
                    if (!allowed.l) return error.InvalidOption;
                    flags.opt_l = true;
                },
                'N' => {
                    if (!allowed.n) return error.InvalidOption;
                    flags.opt_n = true;
                },
                'Y' => {
                    if (!allowed.y) return error.InvalidOption;
                    flags.opt_y = true;
                },
                else => return error.InvalidOption,
            }
        }
    }
    if (flags.opt_n and flags.opt_y) return error.ConflictingOptions;
}

/// Parses up to `max_positional` (0..2) positional arguments and UG5 `;options`
/// (both attached like `*.TMP;N` and spaced like `*.TMP ;N`).
pub fn parseArgs(
    line: []const u8,
    max_positional: usize,
    allowed: AllowedOptions,
) ParseError!ParsedCmdArgs {
    var out: ParsedCmdArgs = .{};
    var rest = line;
    while (args.nextToken(&rest)) |tok| {
        const split = args.splitOption(tok);
        if (split.opt) |opt_str| {
            try applyOptionStr(opt_str, allowed, &out.flags);
        }
        if (split.main.len > 0) {
            if (out.count >= max_positional) return error.TooManyArgs;
            out.positional[out.count] = split.main;
            out.count += 1;
        }
    }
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
    io.writeStr("*");
    _ = sys.cReadStr(buf);
    return parseReadStrBuf(buf);
}

/// Reads an arbitrary interactive prompt line via `C-10` (`cReadStr`).
pub fn readPromptLine(prompt_str: []const u8, buf: *[130]u8) ?[]const u8 {
    buf.* = @splat(0);
    buf[0] = 127;
    io.writeStr(prompt_str);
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

    try std.testing.expectError(error.InvalidOption, parseConfirmArgs("FOO.TXT;P", 1));
    try std.testing.expectError(error.InvalidOption, parseConfirmArgs("FOO.TXT;", 1));
    try std.testing.expectError(error.ConflictingOptions, parseConfirmArgs("*.TMP;N ;Y", 1));
    try std.testing.expectError(error.TooManyArgs, parseConfirmArgs("A B", 1));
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
