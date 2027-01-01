//! Test of the T-41 module `DRVTBL` (tests/run_drives.py). Every call prints its answer.
//! As `A:LOGON`, without an argument, it logs on user 0 with privileges (`P`) or user 5
//! without, whose drive C is offline and who may also use user area 3.
const std = @import("std");
const tdos = @import("libtdos");
const sys = tdos.sys;
const io = tdos.io;

const OFFLINE = 0xFF;
var record: [128]u8 = @splat(0);
var base: u8 = 0;

fn call(route: u8, function: u8, what: u8) u8 {
    var req: sys.TdosUserFunc = .{
        .route_ch = route,
        .func_bl = function,
        .arg_bh = what,
        .buf_ptr = @intFromPtr(&record),
    };
    const rc = sys.tdosUserFunc(&req);
    return if (rc >= 0xFFFF) 0xEE else @truncate(req.ax_out);
}

fn step(name: []const u8, function: u8, what: u8) void {
    answer(name, call(0, base + function, what));
}

fn answer(name: []const u8, code: u8) void {
    io.writeFmt("{s} {X}, ", .{ name, code });
}

/// Changes one drive in the record.
fn entry(drive: u8, flag: u8, target: u16) void {
    record[drive * 3] = flag;
    std.mem.writeInt(u16, record[drive * 3 + 1 ..][0..2], target, .little);
}

fn setDrive(name: []const u8, drive: u8, flag: u8, target: u16) void {
    _ = call(0, base, 0);
    entry(drive, flag, target);
    step(name, 0, 1);
}

fn setAreas(areas: []const u8) void {
    @memset(record[0..32], 0xFF);
    for (areas) |a| record[a & 31] = a;
    step("AREAS", 1, 1);
}

fn setSearch(drive: u8) void {
    record[0] = drive;
    step("SEARCH", 2, 1);
}

/// What a normal user may not do.
fn tryAll() void {
    setDrive("SET", 2, 0x81, 0x0101);
    step("OWN", 0, 2);
    setAreas(&.{0});
    setSearch(0xFF);
    _ = call(0, base, 3);
    step("MACHINE", 0, 4);
    step("START", 0, 5);
}

fn show() void {
    _ = call(0, base, 0);
    for (0..4) |i| io.writeFmt("{c}={X:0>2}:{X:0>4} ", .{
        @as(u8, @intCast('A' + i)), record[i * 3], std.mem.readInt(u16, record[i * 3 + 1 ..][0..2], .little),
    });
    _ = call(0, base + 1, 0);
    io.writeFmt("AREAS", .{});
    for (record[0..32]) |a| if (a != 0xFF) io.writeFmt(" {d}", .{a});
    _ = call(0, base + 2, 0);
    io.writeFmt(" SEARCH {X}", .{record[0]});
}

fn logOn(privileged: bool) void {
    if (!privileged) {
        setDrive("SET", 2, OFFLINE, 0);
        setAreas(&.{3});
        setSearch(1);
    }
    const ok = tdos.logon.logOn(.{
        .name = "DRVTST  ".*,
        .number = if (privileged) 0 else 5,
        .privileged = privileged,
        .drive = 0,
    });
    io.writeFmt("LOGON {}, ", .{ok});
    if (!privileged) tryAll();
}

/// Writes a file, and takes its drive offline while the data may still be in the buffers.
fn keep(name: []const u8) usize {
    const parsed = tdos.path.parseFcb(name) catch return 1;
    var fcb = parsed.fcb;
    if (sys.fMake(&fcb) > 3) return 1;
    var data: [128]u8 = @splat('W');
    _ = sys.fDmaOff(&data);
    for (0..8) |_| if (sys.fWriteSeq(&fcb) != 0) return 1;
    if (sys.fClose(&fcb) > 3) return 1;
    _ = call(0, base, 0);
    const target = std.mem.readInt(u16, record[(parsed.fcb[0] - 1) * 3 + 1 ..][0..2], .little);
    setDrive("KEPT", parsed.fcb[0] - 1, OFFLINE, target);
    return 0;
}

fn number(comptime T: type, rest: *[]const u8) T {
    return std.fmt.parseInt(T, tdos.args.nextToken(rest) orelse "", 16) catch 0;
}

export fn main() callconv(.c) usize {
    @memcpy(record[0..8], "DRVTBL  ");
    base = call(0, 0, 0);
    if (base == 0 or base == 0xFF) {
        io.writeLine("NO DRVTBL");
        return 1;
    }
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    const op = tdos.args.nextToken(&rest) orelse {
        io.writeFmt("USER? ", .{});
        const key = sys.cRead();
        io.writeLine("");
        logOn(key == 'P');
        io.writeLine("");
        return 0;
    };
    const is = std.ascii.eqlIgnoreCase;
    if (is(op, "SHOW")) {
        show();
    } else if (is(op, "SET") or is(op, "MACHINE")) {
        const drive = (tdos.args.nextToken(&rest) orelse return 1)[0] - 'A';
        const own = is(op, "SET");
        _ = call(0, base, if (own) 0 else 3);
        const flag = number(u8, &rest);
        entry(drive & 15, flag, number(u16, &rest));
        step(op, 0, if (own) 1 else 4);
    } else if (is(op, "OWN")) {
        step(op, 0, 2);
    } else if (is(op, "START")) {
        step(op, 0, 5);
    } else if (is(op, "SEARCH")) {
        setSearch(number(u8, &rest));
    } else if (is(op, "TRY")) {
        tryAll();
    } else if (is(op, "OFF")) {
        io.writeFmt("LOGOFF {}, ", .{tdos.logon.logOff()});
        tryAll();
    } else if (is(op, "KEEP")) {
        if (keep(tdos.args.nextToken(&rest) orelse return 1) != 0) io.writeFmt("KEEP FAIL", .{});
    } else return 1;
    io.writeLine("");
    return 0;
}
