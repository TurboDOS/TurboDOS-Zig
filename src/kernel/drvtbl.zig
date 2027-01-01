//! T-41 module `"DRVTBL  "`: the drives, user areas and search drive of a session.
//! The calls are those of the System Manager (Lodden Technology, 1985; functions 2, 7 and 5),
//! with the checks in the module instead of in the programs, and with a table per session.
//! `DSKAST` stays the table of the machine: the disks use it, and a new session begins with it.
//!
//! Base + 0, drives. `BH` = 0 reads and 1 sets those of this session, 2 makes them the
//! machine's again. 3 reads, 4 sets and 5 restores (as the system started) the machine's, for
//! sessions that begin after it. Record: 16 drives of 3 bytes: 0x80 + drive on the other
//! machine, 0xFF = offline, else a local drive; then node and circuit.
//! Base + 1, user areas for a normal user. `BH` = 0 reads, 1 sets. Record: 32 bytes, the
//! number of the area or 0xFF.
//! Base + 2, search drive. `BH` = 0 reads, 1 sets. Record: 1 byte as `SRHDRV`.
const std = @import("std");
const domgr = @import("domgr.zig");
const netreq = @import("netreq.zig");
const sysgen_par = @import("sysgen_par.zig");
const vfs = @import("vfs.zig");

pub const NAME = "DRVTBL  ";
pub const MODULE_BASE: u8 = 72;
const LEN = 16 * 3;

pub const DONE: u8 = 0;
pub const NORMAL_USER: u8 = 1;
pub const BAD_ENTRY: u8 = 3;
/// A do-file that is running is on that drive.
pub const BUSY: u8 = 4;
const NO_FUNCTION: u8 = 0xFF;

const Table = [16]sysgen_par.DevAstEntry;
/// `DSKAST` as the system started.
var saved: ?Table = null;

pub fn call(function: u8, what: u8, record: *[128]u8) netreq.Error!u8 {
    const s = try netreq.currentSession();
    switch (function) {
        0 => {},
        1 => {
            if (what > 1) return NO_FUNCTION;
            if (what == 0) putAreas(record, s.areas) else {
                if (!mayChange(s)) return NORMAL_USER;
                s.areas = getAreas(record) orelse return BAD_ENTRY;
            }
            return DONE;
        },
        else => {
            if (what > 1) return NO_FUNCTION;
            if (what == 0) record[0] = s.srhdrv else {
                if (!mayChange(s)) return NORMAL_USER;
                if (record[0] > 16 and record[0] != 0xFF) return BAD_ENTRY;
                s.srhdrv = record[0];
            }
            return DONE;
        },
    }
    const machine = sysgen_par.readConfig().dskast;
    if (saved == null) saved = machine;
    switch (what) {
        0, 3 => {
            for (if (what == 0) s.drives else machine, 0..) |e, i| put(record, i, e);
            return DONE;
        },
        1, 2 => {
            if (!mayChange(s)) return NORMAL_USER;
            const t = if (what == 2) machine else check(record[0..LEN], machine, true) orelse return BAD_ENTRY;
            for (s.drives, t, 0..) |old, new, i| {
                if (std.meta.eql(old, new)) continue;
                // `LOGON` can come from a do-file, and sets the drives before the log-on
                if (s.logged_on and domgr.usesDrive(@intCast(i))) return BUSY;
            }
            vfs.setSessionDrives(s, t);
            return DONE;
        },
        4, 5 => {
            if (!s.privileged) return NORMAL_USER;
            setMachine(if (what == 5) saved.? else check(record[0..LEN], machine, false) orelse return BAD_ENTRY);
            return DONE;
        },
        else => return NO_FUNCTION,
    }
}

/// Privileged users, and `LOGON` while nobody is logged on.
fn mayChange(s: *const netreq.Session) bool {
    return s.privileged or !(s.logged_on or s.logged_off);
}

fn putAreas(record: *[128]u8, areas: u32) void {
    for (record[0..32], 0..) |*r, i| r.* = if (areas >> @intCast(i) & 1 != 0) @intCast(i) else 0xFF;
}

fn getAreas(record: *const [128]u8) ?u32 {
    var areas: u32 = 0;
    for (record[0..32], 0..) |r, i| {
        if (r == 0xFF) continue;
        if (r != i) return null;
        areas |= @as(u32, 1) << @intCast(i);
    }
    return areas;
}

fn put(record: *[128]u8, i: usize, e: sysgen_par.DevAstEntry) void {
    record[i * 3] = e.flag;
    std.mem.writeInt(u16, record[i * 3 + 1 ..][0..2], e.target, .little);
}

/// The table in a record, null if one entry is no valid drive or would put another drive in
/// the place of a local one. Only a session can take a local drive offline: in the machine's
/// table that would keep the buffers of it from being written.
fn check(record: *const [LEN]u8, machine: Table, session: bool) ?Table {
    var t = machine;
    for (&t, 0..) |*e, i| {
        const flag = record[i * 3];
        const target = std.mem.readInt(u16, record[i * 3 + 1 ..][0..2], .little);
        const same = flag == e.flag and target == e.target;
        const local = e.flag < 0x80;
        const ok = if (flag == 0xFF) session or !local else flag >= 0x80 and flag <= 0x8F and !local;
        if (!same and !ok) return null;
        e.flag = flag;
        e.target = target;
    }
    return t;
}

fn setMachine(t: Table) void {
    const dskast: *volatile Table = &sysgen_par.sys_config.dskast;
    dskast.* = t;
    vfs.assignDrives(t);
}

test "DRVTBL: which tables are accepted" {
    const E = sysgen_par.DevAstEntry;
    const t = std.testing;
    var machine: Table = @splat(E.invalid);
    machine[0] = .{ .flag = 0x80, .target = 0x0101 };
    machine[1] = .{ .flag = 0x00, .target = 0x0001 };
    var rec: [128]u8 = @splat(0);
    for (machine, 0..) |e, i| put(&rec, i, e);
    try t.expect(check(rec[0..LEN], machine, false) != null);
    put(&rec, 0, .{ .flag = 0x8F, .target = 0x0102 });
    try t.expectEqual(@as(u8, 0x8F), check(rec[0..LEN], machine, false).?[0].flag);
    put(&rec, 1, .{ .flag = 0xFF, .target = 0x0001 }); // a local drive offline
    try t.expect(check(rec[0..LEN], machine, false) == null);
    try t.expectEqual(@as(u8, 0xFF), check(rec[0..LEN], machine, true).?[1].flag);
    for ([_]E{ .{ .flag = 0x80, .target = 0x0101 }, .{ .flag = 0x01, .target = 0x0001 }, .{ .flag = 0x00, .target = 0x0002 } }) |bad| {
        put(&rec, 1, bad);
        try t.expect(check(rec[0..LEN], machine, true) == null);
    }
    put(&rec, 1, machine[1]);
    for ([_]u8{ 0x00, 0x7F, 0x90, 0xFE }) |bad| {
        put(&rec, 2, .{ .flag = bad, .target = 0x0101 });
        try t.expect(check(rec[0..LEN], machine, true) == null);
    }
}

test "DRVTBL: who may change what" {
    const t = std.testing;
    var s: netreq.Session = .{ .privileged = false, .logged_on = false };
    try t.expect(mayChange(&s)); // LOGON
    s.logged_on = true;
    try t.expect(!mayChange(&s));
    s.privileged = true;
    try t.expect(mayChange(&s));
    s = .{ .privileged = false, .logged_on = false, .logged_off = true };
    try t.expect(!mayChange(&s));

    s.areas = 0x8000_0021;
    try t.expect(s.mayUseArea(0) and s.mayUseArea(5) and s.mayUseArea(31) and !s.mayUseArea(1) and !s.mayUseArea(0x85));
    var rec: [128]u8 = @splat(0);
    putAreas(&rec, s.areas);
    try t.expectEqual(@as(?u32, s.areas), getAreas(&rec));
    rec[1] = 7;
    try t.expectEqual(@as(?u32, null), getAreas(&rec));
}
