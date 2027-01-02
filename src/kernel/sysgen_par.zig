//! TurboDOS `.PAR` parser and `.tdos_par` binary configuration block.
//!
//! Usable both at build time (`build.zig`) and at runtime (kernel / `par` tool)
//! with zero heap allocation.

const std = @import("std");
const builtin = @import("builtin");

pub const MAGIC: [4]u8 = .{ 'T', 'D', 'P', 'R' };
pub const VERSION: u16 = 1;

/// The largest `TPAMB`: a program area of this many MB still fits into the
/// memory layout of the CPU (`mmuMaxTpaSize` in the HAL).
pub const MAX_TPAMB_RV32: u16 = 188; // devices start at 192 MB
pub const MAX_TPAMB_RV64: u16 = 2044; // RAM starts at 2 GB
pub const MAX_TPAMB_X64: u16 = 65535;

/// Circuit driver bound to a `.GEN` circuit slot (`CKTDRA`..`CKTDRD`).
pub const CircuitDriver = enum(u8) {
    none = 0,
    cktvio = 1,
    cktpan = 2,
    ckte1k = 3,
    cktusb = 4,
    /// A driver that is loaded from a file.
    loddrv = 5,
};

/// Symbolic circuit driver slot referenced in `.PAR` (`CKTDRA`..`CKTDRD`).
pub const CircuitSlot = enum(u8) {
    none = 0,
    cktdra = 1,
    cktdrb = 2,
    cktdrc = 3,
    cktdrd = 4,
};

/// Comm channel driver bound to a `.GEN` slot (`COMDRA`, `COMDRB`).
pub const ComDriver = enum(u4) {
    none = 0,
    comuart = 1,
    comusb = 2,
};

/// Channels 0 to 15 of T-functions 34 to 40.
pub const COM_CHANNELS = 16;
/// Units that each driver gets without a `COMAST`.
const COM_UNITS = COM_CHANNELS / 2;

/// An entry of `COMAST`, as the HAL gets it: the driver in the upper half, and which of
/// its ports in the lower.
fn comEntry(driver: ComDriver, unit: u4) u8 {
    return @as(u8, @backingInt(driver)) << 4 | unit;
}

/// Selected drivers from `.GEN` used to resolve symbolic driver names in `.PAR`.
pub const GenDriverBindings = struct {
    cktdra: CircuitDriver = .none,
    cktdrb: CircuitDriver = .none,
    cktdrc: CircuitDriver = .none,
    cktdrd: CircuitDriver = .none,
    /// In the order of the `.GEN` file.
    comdr: [2]ComDriver = @splat(.none),
    /// Not a driver, but also set by the `.GEN` file: the limit of its CPU.
    max_tpamb: u16 = MAX_TPAMB_RV32,
};

/// Circuit assignment entry (`NMBCKT` entries active out of 4).
pub const CktAstEntry = extern struct {
    addr: u16,
    driver: CircuitDriver,
    slot: CircuitSlot,

    pub const empty: CktAstEntry = .{
        .addr = 0,
        .driver = .none,
        .slot = .none,
    };
};

/// Drive / printer / queue assignment entry (16 entries for A:..P:).
/// `flag`: 0x00..0x0F local unit, 0x80..0x8F remote unit, 0xFF invalid/unassigned.
pub const DevAstEntry = extern struct {
    flag: u8,
    reserved: u8 = 0,
    target: u16,

    pub const invalid: DevAstEntry = .{
        .flag = 0xFF,
        .reserved = 0,
        .target = 0,
    };
};

/// Fixed-layout configuration block stored in `.tdos_par`.
pub const SysConfig = extern struct {
    magic: [4]u8,
    version: u16,
    struct_size: u16,
    autusr: u8,
    compat: u8,
    srhdrv: u8,
    atnchr: u8,
    defdid: u16,
    /// 0: a system without a network (`STDSINGL`).
    nmbckt: u8,
    /// What the pictures of one screen may take, in MB (`CONPIC`). 0: no pictures.
    picmb: u8,
    cktast: [4]CktAstEntry,
    dskast: [16]DevAstEntry,
    ptrast: [16]DevAstEntry,
    queast: [16]DevAstEntry,
    /// Drive and name of the services file, in FCB format as `COLDFN` of
    /// TurboDOS. All zero: this system starts no services.
    svcfn: [12]u8,
    /// The most memory a program can use, in MB.
    tpamb: u16,
    /// Automatic loading, as in TurboDOS: 0 turns off the file for the cold start
    /// or the warm start.
    ldcold: u8,
    ldwarm: u8,
    /// Drive and name of these files, in FCB format.
    coldfn: [12]u8,
    warmfn: [12]u8,
    /// Which port each comm channel is (`comEntry`), or 0.
    comast: [COM_CHANNELS]u8,
    /// Where the adapters of `COMUSB` are, one for each of its ports: the ports of
    /// the hubs that lead there, a hexadecimal digit each. 0: in any other place.
    usbcom: [2]u16,
    /// Where driver files are (`LODDRV`): the drive, 1 is A and 0 the system disk, and
    /// the path of the directory with zeros after it. No path: no driver is loaded.
    drvdir: [24]u8,
    /// What the pipes of one command line may take, in MB (`CONRDR`). 0: by the CPU, see `pipeMb`.
    pipemb: u8,
    reserved: u8 = 0,

    pub fn defaultConfig() SysConfig {
        return .{
            .magic = MAGIC,
            .version = VERSION,
            .struct_size = @sizeOf(SysConfig),
            .autusr = 0xFF,
            .compat = 0x00,
            .srhdrv = 0x00,
            .atnchr = 0x13,
            .defdid = 0x0000,
            .nmbckt = 1,
            .picmb = 32,
            .tpamb = 16,
            .cktast = @splat(.empty),
            .dskast = @splat(.invalid),
            .ptrast = @splat(.invalid),
            .queast = @splat(.invalid),
            .svcfn = @splat(0),
            .ldcold = 0xFF,
            .ldwarm = 0xFF,
            .coldfn = "\x00COLDSTRTAUT".*,
            .warmfn = "\x00WARMSTRTAUT".*,
            .comast = @splat(0),
            .usbcom = @splat(0),
            .drvdir = ("\x00DRIVERS" ++ @as([16]u8, @splat(0))).*,
            .pipemb = 0,
        };
    }

    pub fn pipeMb(self: *const SysConfig) usize {
        if (self.pipemb != 0) return self.pipemb;
        return if (@sizeOf(usize) == 4) 4 else 64;
    }

    pub fn isValid(self: *const SysConfig) bool {
        if (!std.mem.eql(u8, &self.magic, &MAGIC) or
            self.version != VERSION or
            self.struct_size != @sizeOf(SysConfig) or
            self.tpamb < 1 or
            self.nmbckt > 4)
        {
            return false;
        }
        for ([_]u8{ self.svcfn[0], self.coldfn[0], self.warmfn[0], self.drvdir[0] }) |drive| if (drive > 16) return false;
        for (0..self.nmbckt) |i| {
            if (self.cktast[i].driver == .none) return false;
        }
        return true;
    }
};

comptime {
    if (@sizeOf(CktAstEntry) != 4) @compileError("CktAstEntry size mismatch");
    if (@offsetOf(CktAstEntry, "addr") != 0) @compileError("CktAstEntry.addr offset");
    if (@offsetOf(CktAstEntry, "driver") != 2) @compileError("CktAstEntry.driver offset");
    if (@offsetOf(CktAstEntry, "slot") != 3) @compileError("CktAstEntry.slot offset");

    if (@sizeOf(DevAstEntry) != 4) @compileError("DevAstEntry size mismatch");
    if (@offsetOf(DevAstEntry, "flag") != 0) @compileError("DevAstEntry.flag offset");
    if (@offsetOf(DevAstEntry, "reserved") != 1) @compileError("DevAstEntry.reserved offset");
    if (@offsetOf(DevAstEntry, "target") != 2) @compileError("DevAstEntry.target offset");

    if (@sizeOf(SysConfig) != 310) @compileError("SysConfig size mismatch");
    if (@offsetOf(SysConfig, "magic") != 0) @compileError("SysConfig.magic offset");
    if (@offsetOf(SysConfig, "version") != 4) @compileError("SysConfig.version offset");
    if (@offsetOf(SysConfig, "struct_size") != 6) @compileError("SysConfig.struct_size offset");
    if (@offsetOf(SysConfig, "autusr") != 8) @compileError("SysConfig.autusr offset");
    if (@offsetOf(SysConfig, "compat") != 9) @compileError("SysConfig.compat offset");
    if (@offsetOf(SysConfig, "srhdrv") != 10) @compileError("SysConfig.srhdrv offset");
    if (@offsetOf(SysConfig, "atnchr") != 11) @compileError("SysConfig.atnchr offset");
    if (@offsetOf(SysConfig, "defdid") != 12) @compileError("SysConfig.defdid offset");
    if (@offsetOf(SysConfig, "nmbckt") != 14) @compileError("SysConfig.nmbckt offset");
    if (@offsetOf(SysConfig, "picmb") != 15) @compileError("SysConfig.picmb offset");
    if (@offsetOf(SysConfig, "cktast") != 16) @compileError("SysConfig.cktast offset");
    if (@offsetOf(SysConfig, "dskast") != 32) @compileError("SysConfig.dskast offset");
    if (@offsetOf(SysConfig, "ptrast") != 96) @compileError("SysConfig.ptrast offset");
    if (@offsetOf(SysConfig, "queast") != 160) @compileError("SysConfig.queast offset");
    if (@offsetOf(SysConfig, "svcfn") != 224) @compileError("SysConfig.svcfn offset");
    if (@offsetOf(SysConfig, "tpamb") != 236) @compileError("SysConfig.tpamb offset");
    if (@offsetOf(SysConfig, "ldcold") != 238) @compileError("SysConfig.ldcold offset");
    if (@offsetOf(SysConfig, "coldfn") != 240) @compileError("SysConfig.coldfn offset");
    if (@offsetOf(SysConfig, "comast") != 264) @compileError("SysConfig.comast offset");
    if (@offsetOf(SysConfig, "usbcom") != 280) @compileError("SysConfig.usbcom offset");
    if (@offsetOf(SysConfig, "drvdir") != 284) @compileError("SysConfig.drvdir offset");
}

/// Live `.tdos_par` configuration embedded in the kernel ELF.
/// Read via `readConfig()` so volatile semantics prevent constant-folding across
/// post-link `.tdos_par` patching.
pub var sys_config: SysConfig linksection(".tdos_par") = if (builtin.os.tag == .freestanding) blk: {
    const build_options = @import("build_options");
    break :blk std.mem.bytesToValue(SysConfig, &build_options.sys_config_bytes);
} else SysConfig.defaultConfig();

/// Returns a stack copy of `sys_config` read via volatile loads.
pub fn readConfig() SysConfig {
    const ptr: *const volatile SysConfig = &sys_config;
    var out: SysConfig = undefined;
    const src: [*]const volatile u8 = @ptrCast(ptr);
    const dst: [*]u8 = @ptrCast(&out);
    for (0..@sizeOf(SysConfig)) |i| {
        dst[i] = src[i];
    }
    return out;
}

pub const ParKey = enum {
    AUTUSR,
    COMPAT,
    SRHDRV,
    ATNCHR,
    DEFDID,
    NMBCKT,
    CKTAST,
    DSKAST,
    PTRAST,
    QUEAST,
    COMAST,
    TPAMB,
    SVCFN,
    LDCOLD,
    LDWARM,
    COLDFN,
    WARMFN,
    USBCOM,
    DRVDIR,
    PICMB,
    PIPEMB,
};

pub const ParseError = error{
    UnknownParKey,
    SyntaxError,
    InvalidNumber,
    ValueOutOfRange,
    InvalidTpamb,
    InvalidNmbckt,
    TooManyEntries,
    UnexpectedDriverName,
    UnboundDriver,
    MissingCircuitDriver,
    MissingKeyBeforeContinuation,
};

pub const ParseDiagnostic = struct {
    line: usize = 0,
    token: []const u8 = "",
    detail: []const u8 = "",
};

const ParsedValue = union(enum) {
    number: u32,
    driver: CircuitSlot,
    /// `COMDRA` is 0.
    com_driver: u1,
    /// A quoted string.
    text: []const u8,
};

fn setDiag(diag: ?*ParseDiagnostic, line: usize, token: []const u8, detail: []const u8) void {
    if (diag) |d| {
        d.* = .{ .line = line, .token = token, .detail = detail };
    }
}

fn trimWs(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r");
}

fn stripComment(line: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, line, ';')) |idx| {
        return line[0..idx];
    }
    return line;
}

fn parseParKey(name: []const u8) ?ParKey {
    const info = @typeInfo(ParKey).@"enum";
    inline for (info.field_names, info.field_values) |field_name, field_value| {
        if (std.ascii.eqlIgnoreCase(name, field_name)) {
            return @enumFromInt(field_value);
        }
    }
    return null;
}

fn parseIntLiteral(raw: []const u8) ParseError!u32 {
    if (raw.len == 0) return error.InvalidNumber;
    if (raw.len >= 3 and raw[0] == '0' and (raw[1] == 'x' or raw[1] == 'X')) {
        return std.fmt.parseInt(u32, raw[2..], 16) catch return error.InvalidNumber;
    }
    if (raw.len >= 2 and raw[0] == '0') {
        return std.fmt.parseInt(u32, raw, 8) catch return error.InvalidNumber;
    }
    return std.fmt.parseInt(u32, raw, 10) catch return error.InvalidNumber;
}

fn parseValueToken(raw_in: []const u8) ParseError!ParsedValue {
    var s = trimWs(raw_in);
    if (s.len == 0) return error.SyntaxError;

    if (s[0] == '"') {
        if (s.len < 2 or s[s.len - 1] != '"') return error.SyntaxError;
        return .{ .text = s[1 .. s.len - 1] };
    }

    if (s[0] == '(' or s[s.len - 1] == ')') {
        if (s.len < 2 or s[0] != '(' or s[s.len - 1] != ')') {
            return error.SyntaxError;
        }
        s = trimWs(s[1 .. s.len - 1]);
        if (s.len == 0) return error.SyntaxError;
    }

    if (std.ascii.eqlIgnoreCase(s, "CKTDRA")) return .{ .driver = .cktdra };
    if (std.ascii.eqlIgnoreCase(s, "CKTDRB")) return .{ .driver = .cktdrb };
    if (std.ascii.eqlIgnoreCase(s, "CKTDRC")) return .{ .driver = .cktdrc };
    if (std.ascii.eqlIgnoreCase(s, "CKTDRD")) return .{ .driver = .cktdrd };

    if (std.ascii.eqlIgnoreCase(s, "COMDRA")) return .{ .com_driver = 0 };
    if (std.ascii.eqlIgnoreCase(s, "COMDRB")) return .{ .com_driver = 1 };

    if (s[0] >= '0' and s[0] <= '9') {
        return .{ .number = try parseIntLiteral(s) };
    }
    return error.InvalidNumber;
}

fn resolveDriver(slot: CircuitSlot, bindings: GenDriverBindings) ParseError!CircuitDriver {
    const drv = switch (slot) {
        .none => return error.UnexpectedDriverName,
        .cktdra => bindings.cktdra,
        .cktdrb => bindings.cktdrb,
        .cktdrc => bindings.cktdrc,
        .cktdrd => bindings.cktdrd,
    };
    if (drv == .none) return error.UnboundDriver;
    return drv;
}

fn expectU8(val: ParsedValue) ParseError!u8 {
    switch (val) {
        .number => |n| {
            if (n > 0xFF) return error.ValueOutOfRange;
            return @intCast(n);
        },
        .driver, .com_driver => return error.UnexpectedDriverName,
        .text => return error.InvalidNumber,
    }
}

fn expectU16(val: ParsedValue) ParseError!u16 {
    switch (val) {
        .number => |n| {
            if (n > 0xFFFF) return error.ValueOutOfRange;
            return @intCast(n);
        },
        .driver, .com_driver => return error.UnexpectedDriverName,
        .text => return error.InvalidNumber,
    }
}

/// Parses a TurboDOS `.PAR` file into a `SysConfig`.
/// Rejects any unknown `.PAR` key and a `TPAMB` of 0 or over `bindings.max_tpamb`.
pub fn parsePar(
    source: []const u8,
    bindings: GenDriverBindings,
    diag: ?*ParseDiagnostic,
) ParseError!SysConfig {
    var cfg = SysConfig.defaultConfig();

    var current_key: ?ParKey = null;
    var scalar_count: usize = 0;
    var ckt_tokens: usize = 0;
    var dsk_tokens: usize = 0;
    var ptr_tokens: usize = 0;
    var que_tokens: usize = 0;
    var com_tokens: usize = 0;

    var lines = std.mem.splitScalar(u8, source, '\n');
    var line_no: usize = 0;
    while (lines.next()) |raw_line| {
        line_no += 1;
        const clean = trimWs(stripComment(raw_line));
        if (clean.len == 0) continue;

        var rhs: []const u8 = clean;
        if (std.mem.indexOfScalar(u8, clean, '=')) |eq_idx| {
            if (ckt_tokens % 2 != 0 or dsk_tokens % 2 != 0 or ptr_tokens % 2 != 0 or que_tokens % 2 != 0 or com_tokens % 2 != 0) {
                setDiag(diag, line_no, clean, "incomplete table entry pair before new key");
                return error.SyntaxError;
            }
            const key_str = trimWs(clean[0..eq_idx]);
            if (key_str.len == 0) {
                setDiag(diag, line_no, clean, "missing key before '='");
                return error.SyntaxError;
            }
            const parsed_key = parseParKey(key_str) orelse {
                setDiag(diag, line_no, key_str, "unknown .PAR key");
                return error.UnknownParKey;
            };
            current_key = parsed_key;
            scalar_count = 0;
            switch (parsed_key) {
                .USBCOM => cfg.usbcom = @splat(0),
                .CKTAST => ckt_tokens = 0,
                .DSKAST => dsk_tokens = 0,
                .PTRAST => ptr_tokens = 0,
                .QUEAST => que_tokens = 0,
                .COMAST => com_tokens = 0,
                else => {},
            }
            rhs = trimWs(clean[eq_idx + 1 ..]);
            if (rhs.len == 0) {
                setDiag(diag, line_no, key_str, "missing value after '='");
                return error.SyntaxError;
            }
        } else if (current_key == null) {
            setDiag(diag, line_no, clean, "expected 'KEY = value'");
            return error.MissingKeyBeforeContinuation;
        }

        const key = current_key.?;
        if (rhs.len > 0 and rhs[rhs.len - 1] == ',') {
            rhs = trimWs(rhs[0 .. rhs.len - 1]);
            if (rhs.len == 0) {
                setDiag(diag, line_no, clean, "trailing comma with no value");
                return error.SyntaxError;
            }
        }
        var toks = std.mem.splitScalar(u8, rhs, ',');
        while (toks.next()) |raw_tok| {
            const tok = trimWs(raw_tok);
            if (tok.len == 0) {
                setDiag(diag, line_no, clean, "empty comma-separated value");
                return error.SyntaxError;
            }
            const val = parseValueToken(tok) catch |err| {
                setDiag(diag, line_no, tok, "invalid .PAR value");
                return err;
            };

            switch (key) {
                .AUTUSR => {
                    if (scalar_count > 0) {
                        setDiag(diag, line_no, tok, "AUTUSR takes a single byte");
                        return error.TooManyEntries;
                    }
                    cfg.autusr = expectU8(val) catch |err| {
                        setDiag(diag, line_no, tok, "AUTUSR out of 0..255 range");
                        return err;
                    };
                    scalar_count += 1;
                },
                .COMPAT => {
                    if (scalar_count > 0) {
                        setDiag(diag, line_no, tok, "COMPAT takes a single byte");
                        return error.TooManyEntries;
                    }
                    cfg.compat = expectU8(val) catch |err| {
                        setDiag(diag, line_no, tok, "COMPAT out of 0..255 range");
                        return err;
                    };
                    scalar_count += 1;
                },
                .SRHDRV => {
                    if (scalar_count > 0) {
                        setDiag(diag, line_no, tok, "SRHDRV takes a single byte");
                        return error.TooManyEntries;
                    }
                    cfg.srhdrv = expectU8(val) catch |err| {
                        setDiag(diag, line_no, tok, "SRHDRV out of 0..255 range");
                        return err;
                    };
                    scalar_count += 1;
                },
                .ATNCHR => {
                    if (scalar_count > 0) {
                        setDiag(diag, line_no, tok, "ATNCHR takes a single byte");
                        return error.TooManyEntries;
                    }
                    cfg.atnchr = expectU8(val) catch |err| {
                        setDiag(diag, line_no, tok, "ATNCHR out of 0..255 range");
                        return err;
                    };
                    scalar_count += 1;
                },
                .DEFDID => {
                    if (scalar_count > 0) {
                        setDiag(diag, line_no, tok, "DEFDID takes a single word");
                        return error.TooManyEntries;
                    }
                    cfg.defdid = expectU16(val) catch |err| {
                        setDiag(diag, line_no, tok, "DEFDID out of 0..65535 range");
                        return err;
                    };
                    scalar_count += 1;
                },
                .NMBCKT => {
                    if (scalar_count > 0) {
                        setDiag(diag, line_no, tok, "NMBCKT takes a single byte");
                        return error.TooManyEntries;
                    }
                    const n = expectU8(val) catch |err| {
                        setDiag(diag, line_no, tok, "NMBCKT out of range");
                        return err;
                    };
                    if (n > 4) {
                        setDiag(diag, line_no, tok, "NMBCKT must be in 0..4");
                        return error.InvalidNmbckt;
                    }
                    cfg.nmbckt = n;
                    scalar_count += 1;
                },
                .TPAMB => {
                    if (scalar_count > 0) {
                        setDiag(diag, line_no, tok, "TPAMB takes a single integer");
                        return error.TooManyEntries;
                    }
                    const mb = switch (val) {
                        .number => |n| n,
                        .driver, .com_driver => {
                            setDiag(diag, line_no, tok, "unexpected driver name for TPAMB");
                            return error.UnexpectedDriverName;
                        },
                        .text => {
                            setDiag(diag, line_no, tok, "TPAMB takes a number");
                            return error.InvalidNumber;
                        },
                    };
                    if (mb == 0 or mb > bindings.max_tpamb) {
                        setDiag(diag, line_no, tok, "TPAMB is 0 or too large (at most 188 on RV32, 2044 on RV64, 65535 on X64)");
                        return error.InvalidTpamb;
                    }
                    cfg.tpamb = @intCast(mb);
                    scalar_count += 1;
                },
                .PICMB, .PIPEMB => {
                    if (scalar_count > 0) {
                        setDiag(diag, line_no, tok, "PICMB and PIPEMB take a single integer");
                        return error.TooManyEntries;
                    }
                    const mb = switch (val) {
                        .number => |n| n,
                        else => {
                            setDiag(diag, line_no, tok, "PICMB and PIPEMB take a number");
                            return error.InvalidNumber;
                        },
                    };
                    const value = std.math.cast(u8, mb) orelse 0;
                    if (value != mb or (mb == 0 and key == .PIPEMB)) {
                        setDiag(diag, line_no, tok, "PICMB is 0 to 255, and PIPEMB 1 to 255");
                        return error.ValueOutOfRange;
                    }
                    (if (key == .PICMB) &cfg.picmb else &cfg.pipemb).* = value;
                    scalar_count += 1;
                },
                .LDCOLD, .LDWARM => {
                    if (scalar_count > 0) {
                        setDiag(diag, line_no, tok, "LDCOLD and LDWARM take a single byte");
                        return error.TooManyEntries;
                    }
                    (if (key == .LDCOLD) &cfg.ldcold else &cfg.ldwarm).* = expectU8(val) catch |err| {
                        setDiag(diag, line_no, tok, "LDCOLD and LDWARM take 0 or 0xFF");
                        return err;
                    };
                    scalar_count += 1;
                },
                .USBCOM => {
                    if (scalar_count >= cfg.usbcom.len) {
                        setDiag(diag, line_no, tok, "USBCOM takes two places at most");
                        return error.TooManyEntries;
                    }
                    const place = expectU16(val) catch |err| {
                        setDiag(diag, line_no, tok, "USBCOM takes the ports of the hubs, such as 0x12");
                        return err;
                    };
                    if (place != 0 and std.mem.indexOfScalar(u16, cfg.usbcom[0..scalar_count], place) != null) {
                        setDiag(diag, line_no, tok, "USBCOM has the same place twice");
                        return error.SyntaxError;
                    }
                    cfg.usbcom[scalar_count] = place;
                    scalar_count += 1;
                },
                .SVCFN, .COLDFN, .WARMFN => {
                    const name = switch (key) {
                        .COLDFN => &cfg.coldfn,
                        .WARMFN => &cfg.warmfn,
                        else => &cfg.svcfn,
                    };
                    setFileNamePart(name, scalar_count, val) catch |err| {
                        setDiag(diag, line_no, tok, "a file name is drive,\"NAME    \",\"TYP\"");
                        return err;
                    };
                    scalar_count += 1;
                },
                .DRVDIR => {
                    setDirectoryPart(&cfg.drvdir, scalar_count, val) catch |err| {
                        setDiag(diag, line_no, tok, "the directory of the drivers is drive,\"PATH\"");
                        return err;
                    };
                    scalar_count += 1;
                },
                .CKTAST => {
                    const idx = ckt_tokens / 2;
                    if (idx >= cfg.cktast.len) {
                        setDiag(diag, line_no, tok, "CKTAST supports at most 4 circuits");
                        return error.TooManyEntries;
                    }
                    if (ckt_tokens % 2 == 0) {
                        cfg.cktast[idx].addr = expectU16(val) catch |err| {
                            setDiag(diag, line_no, tok, "CKTAST address out of range");
                            return err;
                        };
                    } else {
                        switch (val) {
                            .driver => |slot| {
                                cfg.cktast[idx].slot = slot;
                                cfg.cktast[idx].driver = resolveDriver(slot, bindings) catch |err| {
                                    setDiag(diag, line_no, tok, "circuit driver not enabled in .GEN");
                                    return err;
                                };
                            },
                            .number, .text, .com_driver => {
                                setDiag(diag, line_no, tok, "CKTAST driver must be CKTDRA..CKTDRD");
                                return error.SyntaxError;
                            },
                        }
                    }
                    ckt_tokens += 1;
                },
                .DSKAST => try parseDevEntry(&cfg.dskast, &dsk_tokens, val, line_no, tok, diag),
                .PTRAST => try parseDevEntry(&cfg.ptrast, &ptr_tokens, val, line_no, tok, diag),
                .QUEAST => try parseDevEntry(&cfg.queast, &que_tokens, val, line_no, tok, diag),
                .COMAST => {
                    parseComEntry(&cfg.comast, com_tokens, val, bindings) catch |err| {
                        setDiag(diag, line_no, tok, "COMAST is unit,(COMDRA) or unit,(COMDRB), for up to 16 channels, with a driver of the .GEN file");
                        return err;
                    };
                    com_tokens += 1;
                },
            }
        }
    }

    if (ckt_tokens % 2 != 0 or dsk_tokens % 2 != 0 or ptr_tokens % 2 != 0 or que_tokens % 2 != 0 or com_tokens % 2 != 0) {
        setDiag(diag, line_no, "", "incomplete table entry pair");
        return error.SyntaxError;
    }

    if (com_tokens == 0) {
        var channel: usize = 0;
        for (bindings.comdr) |driver| if (driver != .none) {
            for (0..COM_UNITS) |unit| cfg.comast[channel + unit] = comEntry(driver, @intCast(unit));
            channel += COM_UNITS;
        };
    }

    for (0..cfg.nmbckt) |i| {
        if (cfg.cktast[i].driver == .none) {
            setDiag(diag, line_no, "CKTAST", "missing circuit driver entry for NMBCKT");
            return error.MissingCircuitDriver;
        }
    }

    return cfg;
}

fn parseComEntry(table: *[COM_CHANNELS]u8, token: usize, val: ParsedValue, bindings: GenDriverBindings) ParseError!void {
    if (token / 2 >= table.len) return error.TooManyEntries;
    const entry = &table[token / 2];
    if (token % 2 == 0) {
        entry.* = std.math.cast(u4, try expectU8(val)) orelse return error.ValueOutOfRange;
        return;
    }
    const driver = switch (val) {
        .com_driver => |i| bindings.comdr[i],
        else => return error.SyntaxError,
    };
    if (driver == .none) return error.UnboundDriver;
    entry.* = comEntry(driver, @truncate(entry.*));
}

/// One of the three parts of a file name in FCB format: drive (0 for the
/// current one), name and type.
fn setFileNamePart(out: *[12]u8, part: usize, val: ParsedValue) ParseError!void {
    if (part == 0) {
        out[0] = try expectU8(val);
        if (out[0] > 16) return error.ValueOutOfRange;
        return;
    }
    if (part > 2) return error.TooManyEntries;
    const field = if (part == 1) out[1..9] else out[9..12];
    const text = switch (val) {
        .text => |t| std.mem.trimEnd(u8, t, " "),
        else => return error.SyntaxError,
    };
    if (text.len > field.len or (part == 1 and text.len == 0)) return error.ValueOutOfRange;
    @memset(field, ' ');
    for (field[0..text.len], text) |*f, c| {
        if (!std.ascii.isAlphanumeric(c)) return error.SyntaxError;
        f.* = std.ascii.toUpper(c);
    }
    if (part == 1) @memset(out[9..12], ' ');
}

fn setDirectoryPart(out: *[24]u8, part: usize, val: ParsedValue) ParseError!void {
    switch (part) {
        0 => {
            out[0] = try expectU8(val);
            if (out[0] > 16) return error.ValueOutOfRange;
        },
        1 => {
            const text = switch (val) {
                .text => |t| std.mem.trim(u8, t, "/"),
                else => return error.SyntaxError,
            };
            if (text.len >= out.len - 1) return error.ValueOutOfRange;
            for (text) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_-./", c) == null) return error.SyntaxError;
            @memset(out[1..], 0);
            _ = std.ascii.upperString(out[1..], text);
        },
        else => return error.TooManyEntries,
    }
}

fn parseDevEntry(
    table: *[16]DevAstEntry,
    token_count: *usize,
    val: ParsedValue,
    line_no: usize,
    tok: []const u8,
    diag: ?*ParseDiagnostic,
) ParseError!void {
    const idx = token_count.* / 2;
    if (idx >= table.len) {
        setDiag(diag, line_no, tok, "device table supports at most 16 entries (A:..P:)");
        return error.TooManyEntries;
    }
    if (token_count.* % 2 == 0) {
        table[idx].flag = expectU8(val) catch |err| {
            setDiag(diag, line_no, tok, "device flag byte out of 0..255 range");
            return err;
        };
    } else {
        table[idx].target = expectU16(val) catch |err| {
            setDiag(diag, line_no, tok, "device target word out of 0..65535 range");
            return err;
        };
    }
    token_count.* += 1;
}

test "parse valid RV64SLV.PAR" {
    const par =
        \\; comment
        \\AUTUSR = 0x80
        \\COMPAT = 0x80
        \\SRHDRV = 0xFF
        \\ATNCHR = 0x13
        \\DEFDID = (0x0101)
        \\NMBCKT = 1
        \\CKTAST = (0x0100),(CKTDRA)
        \\DSKAST = 0x80,(0x0101)
        \\         0x81,(0x0101)
        \\PTRAST = 0x80,(0x0101)
        \\QUEAST = 0x80,(0x0101)
        \\TPAMB = 16
    ;
    const cfg = try parsePar(par, .{ .cktdra = .cktvio }, null);
    try std.testing.expect(cfg.isValid());
    try std.testing.expectEqual(@as(u8, 0x80), cfg.autusr);
    try std.testing.expectEqual(@as(u8, 0x13), cfg.atnchr);
    try std.testing.expectEqual(@as(u16, 0x0101), cfg.defdid);
    try std.testing.expectEqual(@as(u16, 0x0100), cfg.cktast[0].addr);
    try std.testing.expectEqual(CircuitDriver.cktvio, cfg.cktast[0].driver);
    try std.testing.expectEqual(@as(u8, 0x81), cfg.dskast[1].flag);
    try std.testing.expectEqual(@as(u8, 0xFF), cfg.dskast[2].flag);
    try std.testing.expectEqual(@as(u16, 16), cfg.tpamb);
}

test "COMAST, and the channels without it" {
    const base = "CKTAST = (0x0100),(CKTDRA)\n";
    const both: GenDriverBindings = .{ .cktdra = .cktvio, .comdr = .{ .comuart, .comusb } };
    const cfg = try parsePar(base ++ "COMAST = 1,(COMDRA)\n 0,(COMDRB)\n", both, null);
    try std.testing.expectEqual([4]u8{ 0x11, 0x20, 0, 0 }, cfg.comast[0..4].*);
    const all = try parsePar(base, both, null);
    try std.testing.expectEqual(0x10, all.comast[0]);
    try std.testing.expectEqual(0x17, all.comast[7]);
    try std.testing.expectEqual(0x20, all.comast[8]);
    const usb = try parsePar(base, .{ .cktdra = .cktvio, .comdr = .{ .comusb, .none } }, null);
    try std.testing.expectEqual(0x21, usb.comast[1]);
    try std.testing.expectEqual(0, usb.comast[8]);
    const none = try parsePar(base, .{ .cktdra = .cktvio }, null);
    try std.testing.expectEqual(@as([COM_CHANNELS]u8, @splat(0)), none.comast);

    const Bad = struct { []const u8, ParseError };
    for ([_]Bad{
        .{ "COMAST = 16,(COMDRA)", error.ValueOutOfRange },
        .{ "COMAST = 0,(CKTDRA)", error.SyntaxError },
        .{ "COMAST = 0", error.SyntaxError },
        .{ "COMAST = (COMDRA),0", error.UnexpectedDriverName },
        .{ "DSKAST = 0x80,(COMDRA)", error.UnexpectedDriverName },
    }) |bad| {
        var buf: [100]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{s}{s}\n", .{ base, bad[0] });
        try std.testing.expectError(bad[1], parsePar(text, both, null));
    }
    try std.testing.expectError(error.UnboundDriver, parsePar(base ++ "COMAST = 0,(COMDRB)", .{ .cktdra = .cktvio, .comdr = .{ .comuart, .none } }, null));
}

test "DRVDIR names the directory of the drivers" {
    const binds: GenDriverBindings = .{ .cktdra = .loddrv };
    const base = "CKTAST = (0x0100),(CKTDRA)\n";
    const none = try parsePar(base, binds, null);
    try std.testing.expectEqualStrings("\x00DRIVERS\x00", none.drvdir[0..9]);
    const other = try parsePar(base ++ "DRVDIR = 11,\"/test/net_1\"\n", binds, null);
    try std.testing.expectEqualStrings("\x0BTEST/NET_1\x00", other.drvdir[0..12]);
    const off = try parsePar(base ++ "DRVDIR = 0,\"\"\n", binds, null);
    try std.testing.expectEqual(@as(u8, 0), off.drvdir[1]);
    try std.testing.expectError(error.ValueOutOfRange, parsePar("DRVDIR = 17,\"A\"\n", binds, null));
    try std.testing.expectError(error.ValueOutOfRange, parsePar("DRVDIR = 0,\"ABCDEFGH/ABCDEFGH/ABCDEFGH\"\n", binds, null));
    try std.testing.expectError(error.SyntaxError, parsePar("DRVDIR = 0,\"K:/A\"\n", binds, null));
    try std.testing.expectError(error.TooManyEntries, parsePar("DRVDIR = 0,\"A\",\"B\"\n", binds, null));
}

test "SVCFN names the services file in FCB format" {
    const base = "CKTAST = (0x0100),(CKTDRA)\n";
    const binds: GenDriverBindings = .{ .cktdra = .cktvio };
    const none = try parsePar(base, binds, null);
    try std.testing.expectEqual(@as([12]u8, @splat(0)), none.svcfn);
    const cfg = try parsePar(base ++ "SVCFN = 0,\"SERVICES\",\"SYS\"\n", binds, null);
    try std.testing.expect(cfg.isValid());
    try std.testing.expectEqualStrings("\x00SERVICESSYS", &cfg.svcfn);
    const short = try parsePar(base ++ "SVCFN = 2,\"rv\",\"sv\"\n", binds, null);
    try std.testing.expectEqualStrings("\x02RV      SV ", &short.svcfn);

    try std.testing.expectError(error.ValueOutOfRange, parsePar("SVCFN = 17,\"A\",\"B\"\n", binds, null));
    try std.testing.expectError(error.ValueOutOfRange, parsePar("SVCFN = 0,\"TOOLONGNAME\"\n", binds, null));
    try std.testing.expectError(error.SyntaxError, parsePar("SVCFN = 0,\"A.B\"\n", binds, null));
    try std.testing.expectError(error.SyntaxError, parsePar("SVCFN = 0,\"A\n", binds, null));
    try std.testing.expectError(error.InvalidNumber, parsePar("SVCFN = \"SERVICES\",\"SYS\"\n", binds, null));
    try std.testing.expectError(error.TooManyEntries, parsePar("SVCFN = 0,\"A\",\"B\",\"C\"\n", binds, null));
    try std.testing.expectError(error.InvalidNumber, parsePar("TPAMB = \"16\"\n", binds, null));
}

test "the files for automatic loading" {
    const base = "CKTAST = (0x0100),(CKTDRA)\n";
    const binds: GenDriverBindings = .{ .cktdra = .cktvio };
    const normal = try parsePar(base, binds, null);
    try std.testing.expect(normal.ldcold != 0 and normal.ldwarm != 0);
    try std.testing.expectEqualStrings("\x00COLDSTRTAUT", &normal.coldfn);
    try std.testing.expectEqualStrings("\x00WARMSTRTAUT", &normal.warmfn);
    const cfg = try parsePar(base ++ "LDCOLD = 0\nWARMFN = 2,\"rv64\",\"aut\"\n", binds, null);
    try std.testing.expect(cfg.isValid() and cfg.ldcold == 0 and cfg.ldwarm != 0);
    try std.testing.expectEqualStrings("\x02RV64    AUT", &cfg.warmfn);
    try std.testing.expectError(error.ValueOutOfRange, parsePar("COLDFN = 17,\"A\",\"B\"\n", binds, null));
    try std.testing.expectError(error.TooManyEntries, parsePar("LDWARM = 0,1\n", binds, null));
}

test "USBCOM has the places of the USB serial adapters" {
    const base = "CKTAST = (0x0100),(CKTDRA)\n";
    const binds: GenDriverBindings = .{ .cktdra = .cktvio };
    try std.testing.expectEqual([2]u16{ 0, 0 }, (try parsePar(base, binds, null)).usbcom);
    try std.testing.expectEqual([2]u16{ 0x12, 0x131 }, (try parsePar(base ++ "USBCOM = 0x12,0x131\n", binds, null)).usbcom);
    try std.testing.expectEqual([2]u16{ 0, 0x11 }, (try parsePar(base ++ "USBCOM = 0,0x11\n", binds, null)).usbcom);
    try std.testing.expectError(error.TooManyEntries, parsePar(base ++ "USBCOM = 1,2,3\n", binds, null));
    try std.testing.expectError(error.SyntaxError, parsePar(base ++ "USBCOM = 0x12,0x12\n", binds, null));
    try std.testing.expectError(error.ValueOutOfRange, parsePar(base ++ "USBCOM = 0x12345\n", binds, null));
}

test "reject unknown .PAR key" {
    var diag: ParseDiagnostic = .{};
    const res = parsePar("BOGUSKEY = 1\n", .{ .cktdra = .cktvio }, &diag);
    try std.testing.expectError(error.UnknownParKey, res);
    try std.testing.expectEqualStrings("BOGUSKEY", diag.token);
}

test "PICMB is a number of MB up to 255" {
    const ckt = "CKTAST = (0x0100),(CKTDRA)\n";
    const binds: GenDriverBindings = .{ .cktdra = .cktvio };
    try std.testing.expectEqual(@as(u8, 32), (try parsePar(ckt, binds, null)).picmb);
    try std.testing.expectEqual(@as(u8, 255), (try parsePar(ckt ++ "PICMB = 255\n", binds, null)).picmb);
    try std.testing.expectEqual(@as(u8, 0), (try parsePar(ckt ++ "PICMB = 0\n", binds, null)).picmb);
    try std.testing.expectError(error.ValueOutOfRange, parsePar(ckt ++ "PICMB = 256\n", binds, null));
    try std.testing.expectError(error.TooManyEntries, parsePar(ckt ++ "PICMB = 1,2\n", binds, null));
}

test "PIPEMB is a number of MB from 1 to 255" {
    const ckt = "CKTAST = (0x0100),(CKTDRA)\n";
    const binds: GenDriverBindings = .{ .cktdra = .cktvio };
    const plain = try parsePar(ckt, binds, null);
    try std.testing.expectEqual(@as(usize, if (@sizeOf(usize) == 4) 4 else 64), plain.pipeMb());
    const set = try parsePar(ckt ++ "PIPEMB = 7\n", binds, null);
    try std.testing.expectEqual(@as(usize, 7), set.pipeMb());
    try std.testing.expectEqual(plain.picmb, set.picmb);
    for ([_][]const u8{ "PIPEMB = 0\n", "PIPEMB = 256\n" }) |line| {
        var buf: [100]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{s}{s}", .{ ckt, line });
        try std.testing.expectError(error.ValueOutOfRange, parsePar(text, binds, null));
    }
}

test "TPAMB is limited by the CPU" {
    var binds: GenDriverBindings = .{ .cktdra = .cktvio };
    const ckt = "CKTAST = (0x0100),(CKTDRA)\n";
    try std.testing.expectError(error.InvalidTpamb, parsePar(ckt ++ "TPAMB = 189\n", binds, null));
    try std.testing.expectError(error.InvalidTpamb, parsePar(ckt ++ "TPAMB = 0\n", binds, null));
    binds.max_tpamb = MAX_TPAMB_RV64;
    try std.testing.expectEqual(@as(u16, 2044), (try parsePar(ckt ++ "TPAMB = 2044\n", binds, null)).tpamb);
    try std.testing.expectError(error.InvalidTpamb, parsePar(ckt ++ "TPAMB = 2045\n", binds, null));
    binds.max_tpamb = MAX_TPAMB_X64;
    try std.testing.expectEqual(@as(u16, 65535), (try parsePar(ckt ++ "TPAMB = 65535\n", binds, null)).tpamb);
    try std.testing.expectError(error.InvalidTpamb, parsePar(ckt ++ "TPAMB = 65536\n", binds, null));
}

test "multi-line CKTAST with trailing comma" {
    const par =
        \\NMBCKT = 2
        \\CKTAST = (0x0100),(CKTDRA),
        \\         (0x0200),(CKTDRA)
        \\TPAMB = 16
    ;
    const cfg = try parsePar(par, .{ .cktdra = .cktvio }, null);
    try std.testing.expect(cfg.isValid());
    try std.testing.expectEqual(@as(u8, 2), cfg.nmbckt);
    try std.testing.expectEqual(@as(u16, 0x0100), cfg.cktast[0].addr);
    try std.testing.expectEqual(@as(u16, 0x0200), cfg.cktast[1].addr);
}

test "reject incomplete .PAR files and invalid patched SysConfig" {
    // Empty file
    try std.testing.expectError(error.MissingCircuitDriver, parsePar("", .{ .cktdra = .cktvio }, null));
    // File without CKTAST
    try std.testing.expectError(error.MissingCircuitDriver, parsePar("TPAMB = 16\n", .{ .cktdra = .cktvio }, null));
    // NMBCKT = 2 with only one CKTAST pair
    const par =
        \\NMBCKT = 2
        \\CKTAST = (0x0100),(CKTDRA)
        \\TPAMB = 16
    ;
    try std.testing.expectError(error.MissingCircuitDriver, parsePar(par, .{ .cktdra = .cktvio }, null));

    // isValid() also rejects missing driver (e.g. post-link patched block)
    var cfg = SysConfig.defaultConfig();
    try std.testing.expect(!cfg.isValid());
    cfg.cktast[0] = .{ .addr = 0x0100, .driver = .cktvio, .slot = .cktdra };
    try std.testing.expect(cfg.isValid());
    cfg.nmbckt = 2;
    try std.testing.expect(!cfg.isValid());
}

test "repeated table key replaces from index 0 and rejects unfinished pair" {
    const par =
        \\NMBCKT = 1
        \\CKTAST = (0x0100),(CKTDRA)
        \\CKTAST = (0x0201),(CKTDRA)
        \\DSKAST = 0x80,(0x0101)
        \\DSKAST = 0x85,(0x0201)
        \\PTRAST = 0x80,(0x0101)
        \\PTRAST = 0x81,(0x0201)
        \\QUEAST = 0x80,(0x0101)
        \\QUEAST = 0x82,(0x0201)
        \\TPAMB = 16
    ;
    const cfg = try parsePar(par, .{ .cktdra = .cktvio }, null);
    try std.testing.expect(cfg.isValid());
    try std.testing.expectEqual(@as(u16, 0x0201), cfg.cktast[0].addr);
    try std.testing.expectEqual(CircuitDriver.none, cfg.cktast[1].driver);
    try std.testing.expectEqual(@as(u8, 0x85), cfg.dskast[0].flag);
    try std.testing.expectEqual(@as(u16, 0x0201), cfg.dskast[0].target);
    try std.testing.expectEqual(@as(u8, 0xFF), cfg.dskast[1].flag);
    try std.testing.expectEqual(@as(u8, 0x81), cfg.ptrast[0].flag);
    try std.testing.expectEqual(@as(u8, 0xFF), cfg.ptrast[1].flag);
    try std.testing.expectEqual(@as(u8, 0x82), cfg.queast[0].flag);
    try std.testing.expectEqual(@as(u8, 0xFF), cfg.queast[1].flag);

    // Unfinished pair before a new key must still error
    const bad =
        \\CKTAST = (0x0100),(CKTDRA)
        \\DSKAST = 0x80
        \\TPAMB = 16
    ;
    try std.testing.expectError(error.SyntaxError, parsePar(bad, .{ .cktdra = .cktvio }, null));
}
