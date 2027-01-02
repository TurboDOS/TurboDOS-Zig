//! Test program for program memory (`tests/run_memory.py`): `MEMTST mode {MB}`.

const std = @import("std");
const tdos = @import("libtdos");
const sys = tdos.sys;
const io = tdos.io;

const PAGE = 4096;
const MB = 1024 * 1024;

/// Memory that is in the program, but not in its file.
var big: [32 * MB]u8 = undefined;

fn wordAt(addr: usize) *volatile usize {
    return @ptrFromInt(addr);
}

/// The free memory between the program and its stack, in whole pages.
fn area() struct { start: usize, len: usize } {
    const heap = tdos.tdos.tpaHeapSlice();
    const start = std.mem.alignForward(usize, @intFromPtr(heap.ptr), PAGE);
    const end = std.mem.alignBackward(usize, @intFromPtr(heap.ptr) + heap.len, PAGE);
    return .{ .start = start, .len = end - start };
}

/// Writes one word to each page of `len` bytes from `start` and reads them back.
fn fill(start: usize, len: usize) bool {
    var off: usize = 0;
    while (off < len) : (off += PAGE) {
        const p = wordAt(start + off + (off / PAGE % 512) * @sizeOf(usize));
        if (p.* != 0) return false; // memory of another program, or two pages in one
        p.* = off + 1;
    }
    return check(start, len);
}

fn check(start: usize, len: usize) bool {
    var off: usize = 0;
    while (off < len) : (off += PAGE) {
        if (wordAt(start + off + (off / PAGE % 512) * @sizeOf(usize)).* != off + 1) return false;
    }
    return true;
}

/// Every word gets a value of its own, another one in each pass. Returns how many came back wrong.
fn words(start: usize, len: usize, pass: usize) usize {
    const flip: usize = if (pass & 1 == 0) 0 else std.math.maxInt(usize);
    const all = @as([*]volatile usize, @ptrFromInt(start))[0 .. len / @sizeOf(usize)];
    for (all, 0..) |*p, i| p.* = value(i, pass) ^ flip;
    var wrong: usize = 0;
    for (all, 0..) |*p, i| wrong += @intFromBool(p.* != value(i, pass) ^ flip);
    return wrong;
}

fn value(i: usize, pass: usize) usize {
    return (i +% pass *% 977) *% 0x9E3779B1;
}

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);
    const mode = tdos.args.nextToken(&rest) orelse return 99;
    const mb: usize = if (tdos.args.nextToken(&rest)) |t| std.fmt.parseInt(usize, t, 10) catch 0 else 0;
    const a = area();
    io.writeFmt("MEMTST {s} {d}: {d} MB FREE\r\n", .{ mode, mb, a.len / MB });

    // Uses `mb` MB and checks every page.
    if (std.mem.eql(u8, mode, "FILL")) {
        if (!fill(a.start, mb * MB)) return 1;
        io.writeFmt("FILLED {d} MB\r\n", .{mb});
    }
    // Writes every word of `mb` MB and reads it back, as often as the third number says.
    if (std.mem.eql(u8, mode, "WORDS")) {
        const passes: usize = if (tdos.args.nextToken(&rest)) |t| std.fmt.parseInt(usize, t, 10) catch 1 else 1;
        if (mb * MB > a.len) return 1;
        var wrong: usize = 0;
        for (0..passes) |pass| wrong += words(a.start, mb * MB, pass);
        io.writeFmt("{d} PASSES, {d} WRONG WORDS\r\n", .{ passes, wrong });
        if (wrong != 0) return 1;
    }
    // The same, then waits for a key and checks again.
    if (std.mem.eql(u8, mode, "HOLD")) {
        if (!fill(a.start, mb * MB)) return 1;
        io.writeLine("HOLDING");
        _ = sys.cRawRead();
        if (!check(a.start, mb * MB)) return 2;
        io.writeLine("HELD");
    }
    // 1000 pages all over the area, the first and the last one among them.
    if (std.mem.eql(u8, mode, "SPARSE")) {
        const pages = a.len / PAGE;
        for (0..1000) |i| wordAt(a.start + @as(usize, @intCast(@as(u64, i) * (pages - 1) / 999)) * PAGE).* += i + 1;
        for (0..1000) |i| {
            if (wordAt(a.start + @as(usize, @intCast(@as(u64, i) * (pages - 1) / 999)) * PAGE).* != i + 1) return 1;
        }
        io.writeFmt("SPARSE OK UP TO {d} MB\r\n", .{(a.start + a.len) / MB});
    }
    // Memory in the program that is not in its file: zero, and usable.
    if (std.mem.eql(u8, mode, "BSS")) {
        for (0..big.len / PAGE) |i| if (@as(*volatile u8, &big[i * PAGE + i % PAGE]).* != 0) return 1;
        @as(*volatile u8, &big[big.len - 1]).* = 7;
        io.writeLine("BSS OK");
    }
    // The system writes to pages that the program has not touched, over a page end.
    if (std.mem.eql(u8, mode, "CALL")) {
        const dma = a.start + a.len / 2 + PAGE - 64;
        var fcb: [36]u8 = @splat(0);
        fcb[1..12].* = "MEMTST  TXT".*;
        if (sys.fOpen(&fcb) > 3) return 1;
        _ = sys.fDmaOffAddr(dma);
        if (sys.fReadSeq(&fcb) != 0) return 2;
        const got: *const [128]u8 = @ptrFromInt(dma);
        for (got, 0..) |ch, i| if (ch != 'A' + i % 26) return 3;
        _ = sys.fClose(&fcb);
        // And reads them: an empty name in memory that was never written.
        if (sys.fOpenAddr(a.start + a.len / 4 + PAGE - 10) == 0) return 4;
        io.writeLine("CALL OK");
    }
    // Takes memory only through system calls, without end.
    if (std.mem.eql(u8, mode, "CALLS")) {
        var off: usize = PAGE - 2;
        while (off + PAGE < a.len) : (off += PAGE) {
            if (sys.tGet(@ptrFromInt(a.start + off)) == 0xFFFF) io.writeLine("CALL FAILED");
        }
        io.writeLine("NO END");
    }
    // Recursion without end.
    if (std.mem.eql(u8, mode, "STACK")) io.writeFmt("{d}\r\n", .{deep(1)});
    return 0;
}

noinline fn deep(n: usize) usize {
    var buf: [2000]u8 = undefined;
    @memset(&buf, @truncate(n));
    std.mem.doNotOptimizeAway(&buf);
    return deep(n + 1) + buf[n % buf.len];
}
