//! TurboDOS Network Message Header & Format Code Tables (`MSGFMT`)
//!
//! Verbatim tables `CP1FMT` (60 bytes) and `TDXFMT` (50 bytes) from
//! `TurboDOS86/MSGFMT.A`, plus the 11-byte `MsgHeader`, 8-byte `MsgRegs`,
//! `MSGFCD` format flags, and `user_flags` bit definitions.

const std = @import("std");

pub const MSG_HDR_LEN: usize = 11;
pub const MSG_REGS_LEN: usize = 8;
pub const MSG_BASE_LEN: usize = MSG_HDR_LEN + MSG_REGS_LEN; // 19
pub const MSG_FCB_LEN: usize = 37; // 1 drive + 35 FCB bytes + 1 compat byte
pub const MSG_REC_LEN: usize = 128;
pub const MSG_MAX_LEN: usize = MSG_BASE_LEN + MSG_FCB_LEN + MSG_REC_LEN; // 184

/// `MSGFCD` format code bits (Implementor's Guide p5-10, `MSGFMT.A`, `NETREQ.A`).
pub const FCD_FIRST: u8 = 0x01; // first message of session
pub const FCD_LAST: u8 = 0x02; // last message of session
pub const FCD_CONT: u8 = 0x04; // continuation message follows
pub const FCD_REQ_FCB: u8 = 0x08; // request includes 37-byte FCB data
pub const FCD_REQ_REC: u8 = 0x10; // request includes 128-byte record data
pub const FCD_REP_FCB: u8 = 0x20; // reply includes 37-byte FCB data
pub const FCD_REP_REC: u8 = 0x40; // reply includes 128-byte record data
pub const FCD_REPLY: u8 = 0x80; // this message is a reply

/// `user_flags` byte (`MsgRegs.user_flags`, wire offset 18 / buffer +0x16).
pub const USR_NUM_MASK: u8 = 0x1F; // user number 0..31
pub const USR_TFN: u8 = 0x20; // 1 = T-function, 0 = C-function
pub const USR_PRIV: u8 = 0x40; // requester 0x89 bit 7 (privileged log-on)
pub const USR_LOGGED_ON: u8 = 0x80; // requester 0x89 bit 5 (logged on)

/// Exact 11-byte TurboDOS network message header (without 4-byte linkage).
pub const MsgHeader = extern struct {
    len: u8,
    did: u16 align(1),
    pid: u8,
    sid: u16 align(1),
    oid: u16 align(1),
    opr: u8,
    lvl: u8,
    fcd: u8,
};

/// Exact 8-byte register & user-flags block immediately following `MsgHeader`.
pub const MsgRegs = extern struct {
    al: u8,
    cl: u8,
    ch: u8,
    dl: u8,
    dh: u8,
    bl: u8,
    bh: u8,
    user_flags: u8,
};

comptime {
    if (@sizeOf(MsgHeader) != MSG_HDR_LEN) @compileError("MsgHeader must be 11 bytes");
    if (@offsetOf(MsgHeader, "len") != 0) @compileError("MsgHeader.len offset != 0");
    if (@offsetOf(MsgHeader, "did") != 1) @compileError("MsgHeader.did offset != 1");
    if (@offsetOf(MsgHeader, "pid") != 3) @compileError("MsgHeader.pid offset != 3");
    if (@offsetOf(MsgHeader, "sid") != 4) @compileError("MsgHeader.sid offset != 4");
    if (@offsetOf(MsgHeader, "oid") != 6) @compileError("MsgHeader.oid offset != 6");
    if (@offsetOf(MsgHeader, "opr") != 8) @compileError("MsgHeader.opr offset != 8");
    if (@offsetOf(MsgHeader, "lvl") != 9) @compileError("MsgHeader.lvl offset != 9");
    if (@offsetOf(MsgHeader, "fcd") != 10) @compileError("MsgHeader.fcd offset != 10");

    if (@sizeOf(MsgRegs) != MSG_REGS_LEN) @compileError("MsgRegs must be 8 bytes");
    if (@offsetOf(MsgRegs, "al") != 0) @compileError("MsgRegs.al offset != 0");
    if (@offsetOf(MsgRegs, "cl") != 1) @compileError("MsgRegs.cl offset != 1");
    if (@offsetOf(MsgRegs, "ch") != 2) @compileError("MsgRegs.ch offset != 2");
    if (@offsetOf(MsgRegs, "dl") != 3) @compileError("MsgRegs.dl offset != 3");
    if (@offsetOf(MsgRegs, "dh") != 4) @compileError("MsgRegs.dh offset != 4");
    if (@offsetOf(MsgRegs, "bl") != 5) @compileError("MsgRegs.bl offset != 5");
    if (@offsetOf(MsgRegs, "bh") != 6) @compileError("MsgRegs.bh offset != 6");
    if (@offsetOf(MsgRegs, "user_flags") != 7) @compileError("MsgRegs.user_flags offset != 7");
}

/// `CP1FMT` — MSGFCD table for C-functions 0..59 (copied verbatim from `MSGFMT.A`).
pub const CP1FMT: [60]u8 = .{
    // 0..7
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    // 8..12
    0x00, 0x00, 0x00, 0x00, 0x00,
    // 13..46: "\0\0((hh\bh8(\b\0\0\0\0\0\0\b\0\0h8((\0\0\0\070\0((\0\0",0
    0x00, 0x00, 0x28, 0x28, 0x68, 0x68, 0x08, 0x68,
    0x38, 0x28, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x08, 0x00, 0x00, 0x68, 0x38, 0x28, 0x28,
    0x00, 0x00, 0x00, 0x38, 0x00, 0x28, 0x28, 0x00,
    0x00, 0x00,
    // 47..54
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    // 55..59
    0x00, 0x00, 0x00, 0x00, 0x00,
};

/// `TDXFMT` — MSGFCD table for T-functions 0..49 (copied verbatim from `MSGFMT.A`).
pub const TDXFMT: [50]u8 = .{
    // 0..7
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    // 8..15 (15 = Load File: 0x68)
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x68,
    // 16..23
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    // 24..31 (30 = Queue Print File: 0x08)
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00,
    // 32..49: 32:0x10 33:0x40 41:0x50 44,45:0x28 46..48:0x18 49:0x68
    0x10, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x50, 0x00, 0x00, 0x28, 0x28, 0x18, 0x18,
    0x18, 0x68,
};

pub fn cFnFmt(fn_num: u8) u8 {
    if (fn_num >= CP1FMT.len) return 0;
    return CP1FMT[fn_num];
}

pub fn tFnFmt(fn_num: u8) u8 {
    if (fn_num >= TDXFMT.len) return 0;
    return TDXFMT[fn_num];
}

// --- Host unit tests ---

test "MsgHeader and MsgRegs wire sizes and field offsets" {
    try std.testing.expectEqual(@as(usize, 11), @sizeOf(MsgHeader));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(MsgRegs));
    try std.testing.expectEqual(@as(usize, 19), MSG_BASE_LEN);
    try std.testing.expectEqual(@as(usize, 184), MSG_MAX_LEN);

    const hdr: MsgHeader = .{
        .len = 56,
        .did = 0x0101,
        .pid = 7,
        .sid = 0x0120,
        .oid = 0x0120,
        .opr = 7,
        .lvl = 0,
        .fcd = FCD_FIRST | FCD_REQ_FCB | FCD_REP_FCB,
    };
    const bytes = std.mem.asBytes(&hdr);
    try std.testing.expectEqual(@as(u8, 56), bytes[0]);
    try std.testing.expectEqual(@as(u8, 0x01), bytes[1]);
    try std.testing.expectEqual(@as(u8, 0x01), bytes[2]);
    try std.testing.expectEqual(@as(u8, 7), bytes[3]);
    try std.testing.expectEqual(@as(u8, 0x20), bytes[4]);
    try std.testing.expectEqual(@as(u8, 0x01), bytes[5]);
    try std.testing.expectEqual(@as(u8, 0x20), bytes[6]);
    try std.testing.expectEqual(@as(u8, 0x01), bytes[7]);
    try std.testing.expectEqual(@as(u8, 7), bytes[8]);
    try std.testing.expectEqual(@as(u8, 0), bytes[9]);
    try std.testing.expectEqual(@as(u8, 0x29), bytes[10]);
}

test "CP1FMT and TDXFMT match TurboDOS86 MSGFMT.A verbatim" {
    // Non-zero C-functions
    try std.testing.expectEqual(@as(u8, 0x28), cFnFmt(15)); // Open File
    try std.testing.expectEqual(@as(u8, 0x28), cFnFmt(16)); // Close File
    try std.testing.expectEqual(@as(u8, 0x68), cFnFmt(17)); // Search First
    try std.testing.expectEqual(@as(u8, 0x68), cFnFmt(18)); // Search Next
    try std.testing.expectEqual(@as(u8, 0x08), cFnFmt(19)); // Delete File
    try std.testing.expectEqual(@as(u8, 0x68), cFnFmt(20)); // Read Sequential
    try std.testing.expectEqual(@as(u8, 0x38), cFnFmt(21)); // Write Sequential
    try std.testing.expectEqual(@as(u8, 0x28), cFnFmt(22)); // Make File
    try std.testing.expectEqual(@as(u8, 0x08), cFnFmt(23)); // Rename File
    try std.testing.expectEqual(@as(u8, 0x08), cFnFmt(30)); // Set File Attributes
    try std.testing.expectEqual(@as(u8, 0x68), cFnFmt(33)); // Read Random
    try std.testing.expectEqual(@as(u8, 0x38), cFnFmt(34)); // Write Random
    try std.testing.expectEqual(@as(u8, 0x28), cFnFmt(35)); // Compute File Size
    try std.testing.expectEqual(@as(u8, 0x28), cFnFmt(36)); // Set Random Record
    try std.testing.expectEqual(@as(u8, 0x38), cFnFmt(40)); // Write Random Zero Fill
    try std.testing.expectEqual(@as(u8, 0x28), cFnFmt(42)); // Lock Record
    try std.testing.expectEqual(@as(u8, 0x28), cFnFmt(43)); // Unlock Record

    // Verify all other C-functions 0..59 are 0
    for (0..60) |i| {
        const expected_nonzero = switch (i) {
            15, 16, 17, 18, 19, 20, 21, 22, 23, 30, 33, 34, 35, 36, 40, 42, 43 => true,
            else => false,
        };
        if (!expected_nonzero) {
            try std.testing.expectEqual(@as(u8, 0), CP1FMT[i]);
        }
    }

    // Non-zero T-functions
    try std.testing.expectEqual(@as(u8, 0x68), tFnFmt(15)); // Load File
    try std.testing.expectEqual(@as(u8, 0x08), tFnFmt(30)); // Queue Print File
    try std.testing.expectEqual(@as(u8, 0x10), tFnFmt(32)); // Network List Out
    try std.testing.expectEqual(@as(u8, 0x40), tFnFmt(33)); // Remote Console I/O
    try std.testing.expectEqual(@as(u8, 0x50), tFnFmt(41)); // User-Defined Function
    try std.testing.expectEqual(@as(u8, 0x28), tFnFmt(44));
    try std.testing.expectEqual(@as(u8, 0x28), tFnFmt(45));
    try std.testing.expectEqual(@as(u8, 0x18), tFnFmt(46));
    try std.testing.expectEqual(@as(u8, 0x18), tFnFmt(47));
    try std.testing.expectEqual(@as(u8, 0x18), tFnFmt(48));
    try std.testing.expectEqual(@as(u8, 0x68), tFnFmt(49));

    for (0..50) |i| {
        const expected_nonzero = switch (i) {
            15, 30, 32, 33, 41, 44, 45, 46, 47, 48, 49 => true,
            else => false,
        };
        if (!expected_nonzero) {
            try std.testing.expectEqual(@as(u8, 0), TDXFMT[i]);
        }
    }

    try std.testing.expectEqual(@as(u8, 0), cFnFmt(60));
    try std.testing.expectEqual(@as(u8, 0), tFnFmt(50));
}
