//! Virtual Terminal (`VTerm`) & Console Mode state.
//!
//! Pure Zig, zero HAL or architecture imports. Separates per-session terminal
//! mode (`session_mode`), temporary program override (`program_mode`, cleared
//! on program exit/fault/abort), and transport metadata (`TransportKind`)
//! from physical UART drivers.

const std = @import("std");

pub const TransportKind = enum(u8) {
    uart = 0,
    pty = 1,
    detached = 2,
};

pub const ConsoleMode = packed struct(u32) {
    atn_enable: bool = true,
    raw_8bit: bool = false,
    ff_translate: bool = false,
    echo_ctl: bool = true,
    _reserved: u28 = 0,

    pub fn fromFlags(flags: u32) ConsoleMode {
        return @bitCast(flags & 0x0F);
    }

    pub fn toFlags(self: ConsoleMode) u32 {
        return @as(u32, @bitCast(self)) & 0x0F;
    }
};

pub const ConCtlStatus = extern struct {
    effective_mode: u32 align(1) = 0,
    session_mode: u32 align(1) = 0,
    has_program_override: u8 = 0,
    atn_char: u8 = 0x13,
    transport_kind: u8 = 0,
    rsvd0: u8 = 0,
    session_id: u16 align(1) = 1,
    cols: u16 align(1) = 80,
    rows: u16 align(1) = 24,
    rsvd: [110]u8 = @splat(0),
};

comptime {
    if (@sizeOf(ConCtlStatus) != 128) @compileError("ConCtlStatus must be 128 bytes");
}

pub const VTerm = struct {
    session_id: u16 = 1,
    transport_kind: TransportKind = .uart,
    cols: u16 = 80,
    rows: u16 = 24,
    atn_char: u8 = 0x13,
    session_mode: ConsoleMode = .{},
    program_mode: ?ConsoleMode = null,

    pub fn effectiveMode(self: *const VTerm) ConsoleMode {
        return self.program_mode orelse self.session_mode;
    }

    pub fn effectiveAttentionChar(self: *const VTerm) ?u8 {
        if (!self.effectiveMode().atn_enable or self.atn_char == 0) return null;
        return self.atn_char;
    }

    pub fn isRawPassthrough(self: *const VTerm) bool {
        const mode = self.effectiveMode();
        return mode.raw_8bit or !mode.atn_enable;
    }

    /// True only when the currently running program explicitly enabled `raw_8bit`
    /// via `program_mode` (NOT when a human ran `SETATTN OFF`/`RAW` at session scope).
    pub fn hasProgramRaw8Bit(self: *const VTerm) bool {
        if (self.program_mode) |pm| return pm.raw_8bit;
        return false;
    }

    pub fn setProgramMode(self: *VTerm, mode: ConsoleMode) void {
        self.program_mode = mode;
    }

    pub fn clearProgramMode(self: *VTerm) void {
        self.program_mode = null;
    }

    pub fn setSessionMode(self: *VTerm, mode: ConsoleMode) void {
        self.session_mode = mode;
    }

    pub fn setAttentionChar(self: *VTerm, ch: u8) void {
        self.atn_char = ch;
    }

    pub fn fillStatus(self: *const VTerm) ConCtlStatus {
        return .{
            .effective_mode = self.effectiveMode().toFlags(),
            .session_mode = self.session_mode.toFlags(),
            .has_program_override = if (self.program_mode != null) 1 else 0,
            .atn_char = self.atn_char,
            .transport_kind = @intFromEnum(self.transport_kind),
            .rsvd0 = 0,
            .session_id = self.session_id,
            .cols = self.cols,
            .rows = self.rows,
        };
    }
};

test "ConsoleMode bit layout and masking" {
    const def: ConsoleMode = .{};
    try std.testing.expect(def.atn_enable);
    try std.testing.expect(!def.raw_8bit);
    try std.testing.expect(!def.ff_translate);
    try std.testing.expect(def.echo_ctl);
    try std.testing.expectEqual(@as(u32, 0x09), def.toFlags());

    const raw = ConsoleMode.fromFlags(0xFFFF_FF02);
    try std.testing.expect(!raw.atn_enable);
    try std.testing.expect(raw.raw_8bit);
    try std.testing.expect(!raw.ff_translate);
    try std.testing.expect(!raw.echo_ctl);
    try std.testing.expectEqual(@as(u32, 0x02), raw.toFlags());

    const all = ConsoleMode.fromFlags(0xFF);
    try std.testing.expectEqual(@as(u32, 0x0F), all.toFlags());
    try std.testing.expect(all.atn_enable);
    try std.testing.expect(all.raw_8bit);
    try std.testing.expect(all.ff_translate);
    try std.testing.expect(all.echo_ctl);
}

test "VTerm effective mode, program override, attention char, and fillStatus" {
    var vt: VTerm = .{};
    try std.testing.expectEqual(@as(?u8, 0x13), vt.effectiveAttentionChar());
    try std.testing.expect(!vt.isRawPassthrough());

    const st0 = vt.fillStatus();
    try std.testing.expectEqual(@as(u32, 0x09), st0.effective_mode);
    try std.testing.expectEqual(@as(u32, 0x09), st0.session_mode);
    try std.testing.expectEqual(@as(u8, 0), st0.has_program_override);
    try std.testing.expectEqual(@as(u8, 0x13), st0.atn_char);
    try std.testing.expectEqual(@as(u8, 0), st0.transport_kind);
    try std.testing.expectEqual(@as(u16, 1), st0.session_id);
    try std.testing.expectEqual(@as(u16, 80), st0.cols);
    try std.testing.expectEqual(@as(u16, 24), st0.rows);

    // Program override supersedes session_mode without overwriting it.
    try std.testing.expect(!vt.hasProgramRaw8Bit());
    vt.setProgramMode(ConsoleMode.fromFlags(0x02));
    try std.testing.expectEqual(@as(?u8, null), vt.effectiveAttentionChar());
    try std.testing.expect(vt.isRawPassthrough());
    try std.testing.expect(vt.hasProgramRaw8Bit());

    const st1 = vt.fillStatus();
    try std.testing.expectEqual(@as(u32, 0x02), st1.effective_mode);
    try std.testing.expectEqual(@as(u32, 0x09), st1.session_mode);
    try std.testing.expectEqual(@as(u8, 1), st1.has_program_override);

    // Clearing program override restores session_mode.
    vt.clearProgramMode();
    try std.testing.expectEqual(@as(?u8, 0x13), vt.effectiveAttentionChar());
    try std.testing.expect(!vt.isRawPassthrough());
    try std.testing.expect(!vt.hasProgramRaw8Bit());
    try std.testing.expectEqual(@as(u8, 0), vt.fillStatus().has_program_override);

    // Session mode with raw_8bit = true (e.g. SETATTN RAW) does NOT count as program raw_8bit.
    vt.setSessionMode(.{ .atn_enable = false, .raw_8bit = true, .echo_ctl = true });
    try std.testing.expect(!vt.hasProgramRaw8Bit());

    // Session mode with atn_enable = false sets passthrough even when raw_8bit = false.
    vt.setSessionMode(.{ .atn_enable = false, .raw_8bit = false, .echo_ctl = true });
    try std.testing.expectEqual(@as(?u8, null), vt.effectiveAttentionChar());
    try std.testing.expect(vt.isRawPassthrough());

    // Restoring atn_enable = true, but atn_char = 0 still yields effectiveAttentionChar() == null.
    vt.setSessionMode(.{ .atn_enable = true, .raw_8bit = false });
    try std.testing.expectEqual(@as(?u8, 0x13), vt.effectiveAttentionChar());
    vt.setAttentionChar(0);
    try std.testing.expectEqual(@as(?u8, null), vt.effectiveAttentionChar());
    try std.testing.expect(!vt.isRawPassthrough());

    vt.setAttentionChar(0x1B);
    try std.testing.expectEqual(@as(?u8, 0x1B), vt.effectiveAttentionChar());
}
