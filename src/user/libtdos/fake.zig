//! A small kernel for the host tests of the commands: drives with FCBs, those of a CP/M
//! machine, of `tdfsd` and of a FAT disk without the calls of `files.zig`. What it
//! shows is in `out`, and `printed` has what goes to the printer. The long names are tested on real disks (`tests/run_files.py`).

const std = @import("std");
const Folder = @import("folder.zig");
const path = @import("path.zig");
const sys = @import("sys.zig");
const tdos = @import("tdos.zig");

const Fake = @This();

const gpa = std.testing.allocator;
const FATDIR = 8;
const CONCTL = 16;

pub const File = struct {
    drive: u8,
    user: u8,
    dir: []const u8,
    /// Without attributes: those are in `high` as bits 7 of an FCB, and in `dos`.
    name11: [11]u8,
    high: [11]u8 = @splat(0),
    dos: u8 = 0,
    data: std.ArrayList(u8) = .empty,
    extents: u8 = 1,
    fail_open: bool = false,
    /// The record that can't be read.
    bad_record: ?usize = null,
};

const Opened = struct { file: [11]u8, drive: u8, user: u8, dir: []const u8, pos: usize = 0 };

kinds: [16]enum { flat, tdfsd, fat } = @splat(.flat),
/// The drives that know the length of a file in bytes.
lengths: u16 = 0xFFFF,
login: u16 = 0b11,
/// This drive is drive A under a second letter.
alias: ?u8 = null,
read_only: u16 = 0,
drive: u8 = 0,
user: u8 = 0,
dirs: [16][]const u8 = @splat("/"),
files: std.ArrayList(File) = .empty,
opened: [16]?Opened = @splat(null),
found: std.ArrayList(usize) = .empty,
next_found: usize = 0,
dma: *[128]u8 = undefined,
/// What the user answers to all questions.
answer: u8 = 'Y',
/// As with `<` in the command line; and the keys for `io.readKey`, or the lines that are typed.
input: ?[]const u8 = null,
keys: []const u8 = "",
rows: u16 = 24,
cols: u16 = 80,
out: std.ArrayList(u8) = .empty,
/// As with `>` in the command line: `out` is the file, and `screen` has what goes to the screen.
redirected: bool = false,
screen: std.ArrayList(u8) = .empty,
printed: std.ArrayList(u8) = .empty,

var now: *Fake = undefined;

pub fn start(self: *Fake) void {
    now = self;
    sys.test_kernel = call;
    Folder.forget();
}

pub fn deinit(self: *Fake) void {
    for (self.files.items) |*f| f.data.deinit(gpa);
    self.files.deinit(gpa);
    self.found.deinit(gpa);
    self.out.deinit(gpa);
    self.screen.deinit(gpa);
    self.printed.deinit(gpa);
}

pub fn add(self: *Fake, drive: u8, user: u8, dir: []const u8, name: []const u8, text: []const u8) !*File {
    const parsed = try path.parseFcb(name);
    try self.files.append(gpa, .{ .drive = drive, .user = user, .dir = dir, .name11 = parsed.fcb[1..12].* });
    const f = &self.files.items[self.files.items.len - 1];
    try f.data.appendSlice(gpa, text);
    return f;
}

pub fn get(self: *Fake, drive: u8, user: u8, dir: []const u8, name: []const u8) ?*File {
    const parsed = path.parseFcb(name) catch return null;
    return &self.files.items[self.index(drive, user, dir, parsed.fcb[1..12]) orelse return null];
}

/// Takes what was printed.
pub fn expectOut(self: *Fake, text: []const u8) !void {
    try std.testing.expectEqualStrings(text, self.out.items);
    self.out.clearRetainingCapacity();
}

fn index(self: *Fake, drive: u8, user: u8, dir: []const u8, name: *const [11]u8) ?usize {
    for (self.files.items, 0..) |*f, i| {
        if (f.drive == drive and f.user == user and std.mem.eql(u8, f.dir, dir) and path.matchName11(&f.name11, name)) return i;
    }
    return null;
}

fn indexFcb(self: *Fake, fcb: *const [36]u8) ?usize {
    const drive = self.real(if (fcb[0] == 0) self.drive else fcb[0] - 1);
    var name = fcb[1..12].*;
    for (&name) |*c| c.* &= 0x7F;
    return self.index(drive, self.user, self.dirs[drive], &name);
}

fn call(func: usize, a0: usize, a1: usize, _: usize) usize {
    return now.handle(func, a0, a1) catch @panic("out of memory");
}

fn handle(self: *Fake, func: usize, a0: usize, a1: usize) !usize {
    switch (func) {
        0 => @panic("Ctrl-C"),
        2 => try self.out.append(gpa, @truncate(a0)),
        5 => try self.printed.append(gpa, @truncate(a0)),
        6 => {
            const input = self.input orelse return self.answer;
            if (input.len == 0) return 0x1A;
            self.input = input[1..];
            return input[0];
        },
        10 => {
            const buf: [*]u8 = @ptrFromInt(a0);
            const line = std.mem.sliceTo(self.keys, '\r');
            self.keys = self.keys[@min(line.len + 1, self.keys.len)..];
            buf[1] = @intCast(line.len);
            @memcpy(buf[2..][0..line.len], line);
        },
        14 => self.drive = @truncate(a0),
        24 => return self.login,
        25 => return self.drive,
        26 => self.dma = @ptrFromInt(a0),
        28 => self.read_only |= @as(u16, 1) << @intCast(self.drive),
        29 => return self.read_only,
        32 => {
            if (a0 != 0xFF) self.user = @truncate(a0);
            return self.user;
        },
        37 => self.read_only &= ~@as(u16, @truncate(a0)),
        241 => {
            const req: *sys.TdosUserFunc = @ptrFromInt(a0);
            if (req.route_ch == 0) try self.console(req) else self.userFunction(req);
            return req.ax_out;
        },
        261 => return @bitCast(@as(isize, -95)),
        15, 16, 19...23, 30, 236...238 => return self.withFcb(func, @ptrFromInt(a0)),
        17, 18 => {
            if (func == 17) {
                const fcb: *const [36]u8 = @ptrFromInt(a0);
                const drive = self.real(fcb[0] - 1);
                self.found.clearRetainingCapacity();
                self.next_found = 0;
                for (self.files.items, 0..) |*f, i| {
                    if (f.dos & 0x10 != 0 or f.drive != drive or f.user != self.user or !std.mem.eql(u8, f.dir, self.dirs[drive])) continue;
                    if (path.matchName11(&f.name11, fcb[1..12])) try self.found.appendNTimes(gpa, i, f.extents);
                }
            }
            if (self.next_found == self.found.items.len) return 0xFF;
            const f = &self.files.items[self.found.items[self.next_found]];
            self.next_found += 1;
            self.dma.* = @splat(0xE5);
            self.dma[0] = self.user;
            for (self.dma[1..12], f.name11, f.high) |*to, c, h| to.* = c | h;
            return 0;
        },
        else => std.debug.panic("call {d} {x} {x}", .{ func, a0, a1 }),
    }
    return 0;
}

fn real(self: *const Fake, drive: u8) u8 {
    return if (self.alias == drive) 0 else drive;
}

fn withFcb(self: *Fake, func: usize, fcb: *[36]u8) !usize {
    const there = self.indexFcb(fcb);
    const drive = self.real(fcb[0] - 1);
    if (func >= 236 and self.lengths >> @intCast(drive) & 1 == 0) return 0xFFFF;
    switch (func) {
        15, 236 => {
            const f = &self.files.items[there orelse return 0xFF];
            if (f.fail_open) return 0xFF;
            if (func == 236) std.mem.writeInt(u32, fcb[32..36], @intCast(f.data.items.len), .little);
            return self.openIt(fcb, drive);
        },
        22, 237 => {
            if (there != null) return 0xFF;
            try self.files.append(gpa, .{ .drive = drive, .user = self.user, .dir = self.dirs[drive], .name11 = fcb[1..12].* });
            return self.openIt(fcb, drive);
        },
        19 => {
            const f = &self.files.items[there orelse return 0xFF];
            if (f.high[8] != 0) return 0xFF;
            f.data.deinit(gpa);
            _ = self.files.orderedRemove(there.?);
        },
        23 => self.files.items[there orelse return 0xFF].name11 = fcb[17..28].*,
        30 => for (&self.files.items[there orelse return 0xFF].high, fcb[1..12]) |*h, c| {
            h.* = c & 0x80;
        },
        else => {
            const o = if (self.opened[fcb[16]]) |*o| o else return 0xFF;
            const f = &self.files.items[self.index(o.drive, o.user, o.dir, &o.file).?];
            switch (func) {
                16 => self.opened[fcb[16]] = null,
                20 => {
                    if (f.bad_record) |n| if (o.pos == n * 128) return 0xFF;
                    if (o.pos >= f.data.items.len) return 1;
                    const text = f.data.items[o.pos..];
                    self.dma.* = @splat(0x1A);
                    @memcpy(self.dma[0..@min(text.len, 128)], text[0..@min(text.len, 128)]);
                    o.pos += 128;
                },
                21 => try f.data.appendSlice(gpa, self.dma),
                else => f.data.shrinkRetainingCapacity(std.mem.readInt(u32, fcb[32..36], .little)),
            }
        },
    }
    return 0;
}

fn openIt(self: *Fake, fcb: *[36]u8, drive: u8) usize {
    for (&self.opened, 0..) |*o, i| if (o.* == null) {
        o.* = .{ .file = fcb[1..12].*, .drive = drive, .user = self.user, .dir = self.dirs[drive] };
        for (&o.*.?.file) |*c| c.* &= 0x7F;
        fcb[16] = @intCast(i);
        return 0;
    };
    return 0xFF;
}

pub fn allClosed(self: *const Fake) bool {
    for (self.opened) |o| if (o != null) return false;
    return true;
}

/// T-function 41: the module `CONCTL`.
fn console(self: *Fake, req: *sys.TdosUserFunc) !void {
    var none: [128]u8 = @splat(0);
    const record: *[128]u8 = if (req.buf_ptr == 0) &none else @ptrFromInt(req.buf_ptr);
    req.ax_out = 0;
    switch (req.func_bl) {
        0 => req.ax_out = if (std.mem.eql(u8, record[0..8], "CONCTL  ")) CONCTL else 0,
        CONCTL => @memcpy(record, std.mem.asBytes(&tdos.ConCtlStatus{
            .redirected = (if (self.redirected) @as(u8, tdos.REDIRECTED_OUTPUT) else 0) | (if (self.input != null) @as(u8, tdos.REDIRECTED_INPUT) else 0),
            .rows = self.rows,
            .cols = self.cols,
        })),
        CONCTL + 4 => try self.screen.appendSlice(gpa, record[0..req.dx]),
        CONCTL + 5 => {
            req.ax_out = self.keys[0];
            self.keys = self.keys[1..];
        },
        else => req.ax_out = 0xFF,
    }
}

/// T-function 41: the module `FATDIR` with the directories `/` and `/SUB`, and
/// `/DEEP`, whose path has more than 63 characters and comes back without its end.
fn userFunction(self: *Fake, req: *sys.TdosUserFunc) void {
    const drive = self.real(@truncate(req.route_ch & 0x0F));
    const record: *[128]u8 = @ptrFromInt(req.buf_ptr);
    req.ax_out = 0;
    switch (req.func_bl) {
        0 => req.ax_out = FATDIR,
        FATDIR => {
            const to = path.trimNul(record);
            const dir: ?[]const u8 = for ([_][]const u8{ "/", "/SUB", "/DEEP" }) |d| {
                if (std.mem.eql(u8, to, d) or std.mem.eql(u8, to, d[1..])) break d;
            } else null;
            self.dirs[drive] = dir orelse {
                req.ax_out = 0xFF;
                return;
            };
        },
        FATDIR + 1 => {
            if (self.kinds[drive] == .flat) req.ax_out = 0xFF;
            record.* = @splat(0);
            @memcpy(record[0..self.dirs[drive].len], self.dirs[drive]);
            record[0] = '\\';
            if (std.mem.eql(u8, self.dirs[drive], "/DEEP")) @memset(record[1..63], 'D');
            req.dx_out = if (self.kinds[drive] == .fat) 0xFA00 else 0;
        },
        FATDIR + 3 => {
            const name = path.trimNul(record);
            const f = self.add(drive, self.user, self.dirs[drive], name, "") catch @panic("out of memory");
            f.dos = 0x10;
        },
        FATDIR + 4 => {
            const name = path.trimNul(record);
            const name11 = (path.parseFcb(name) catch unreachable).fcb[1..12].*;
            req.ax_out = 0xFF;
            const at = self.index(drive, self.user, self.dirs[drive], &name11) orelse return;
            for (self.files.items) |*f| if (f.drive == drive and std.mem.eql(u8, f.dir[1..], name)) return;
            var gone = self.files.orderedRemove(at);
            gone.data.deinit(gpa);
            req.ax_out = 0;
        },
        FATDIR + 5 => {
            const from = @min(std.mem.readInt(u16, record[0..2], .little), self.files.items.len);
            for (self.files.items[from..], from..) |*f, i| {
                if (f.drive != drive or f.user != self.user or !std.mem.eql(u8, f.dir, self.dirs[drive])) continue;
                if (f.dos & 0x10 & ~record[2] != 0 or !path.matchName11(&f.name11, record[3..14])) continue;
                const e: *align(1) tdos.FatDirEntry = @ptrCast(record);
                e.* = .{ .pos = @intCast(i + 1), .name11 = f.name11, .attr = f.dos, .size = @intCast(f.data.items.len) };
                if (f.high[8] != 0) e.attr |= 1;
                return;
            }
            req.ax_out = 0xFF;
        },
        FATDIR + 6 => {
            const i = self.index(drive, self.user, self.dirs[drive], record[0..11]) orelse {
                req.ax_out = 0xFF;
                return;
            };
            self.files.items[i].dos = record[11];
        },
        FATDIR + 7 => {
            const old = path.splitDirAndLeaf(path.trimNul(record[0..64])) catch unreachable;
            const new = path.splitDirAndLeaf(path.trimNul(record[64..])) catch unreachable;
            const old11 = (path.parseFcb(old.leaf) catch unreachable).fcb[1..12].*;
            const i = self.index(drive, self.user, full(self.dirs[drive], old.dir_path), &old11) orelse {
                req.ax_out = 3;
                return;
            };
            self.files.items[i].name11 = (path.parseFcb(new.leaf) catch unreachable).fcb[1..12].*;
            self.files.items[i].dir = full(self.dirs[drive], new.dir_path);
        },
        else => unreachable,
    }
}

fn full(now_in: []const u8, dir: []const u8) []const u8 {
    if (dir.len == 0) return now_in;
    return if (std.mem.endsWith(u8, dir, "SUB")) "/SUB" else "/";
}
