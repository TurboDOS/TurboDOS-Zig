//! T386.386: checks the `.386` loader and the `INT 0x30` calls (run_386.py).
//!
//! The first word of the command tail picks the test. Every check prints
//! "FAIL <name>" when it goes wrong, and each test ends with "<test> DONE" and
//! the number of failures.

const std = @import("std");

pub const panic = std.debug.no_panic;

const BASE = 0; // offset of the base page

fn call(func: u32, arg: u32) u32 {
    return asm volatile ("int $0x30"
        : [ret] "={eax}" (-> u32),
        : [func] "{eax}" (func),
          [arg] "{edx}" (arg),
        : .{ .memory = true, .cc = true });
}

fn addr(p: anytype) u32 {
    return @intFromPtr(p);
}

/// Reads through an address the compiler can't reason about (0 is valid here).
fn peek(off: u32) u8 {
    return asm volatile ("movb (%[off]), %[ret]"
        : [ret] "=q" (-> u8),
        : [off] "r" (off),
        : .{ .memory = true });
}

fn print(s: []const u8) void {
    for (s) |c| _ = call(2, c);
}

fn printHex(v: u32) void {
    var i: u5 = 28;
    while (true) : (i -= 4) {
        _ = call(2, "0123456789ABCDEF"[(v >> i) & 15]);
        if (i == 0) break;
    }
}

var failures: u32 = 0;

fn expect(name: []const u8, got: u32, want: u32) void {
    if (got == want) return;
    failures += 1;
    print("FAIL ");
    print(name);
    print(" got ");
    printHex(got);
    print(" want ");
    printHex(want);
    print("\r\n");
}

var bss: [70000]u8 = undefined;
var initialized: u32 = 0x12345678;
var fcb: [36]u8 = undefined;
var fcb2: [36]u8 = undefined;
var rec: [128]u8 = undefined;

fn makeFcb(f: *[36]u8, drive: u8, name: *const [11]u8) void {
    f.* = @splat(0);
    f[0] = drive;
    @memcpy(f[1..12], name);
}

fn tail() []const u8 {
    const S = struct {
        var buf: [128]u8 = undefined;
    };
    const len = peek(0x80);
    var i: u32 = 0;
    while (i < len and i < 127) : (i += 1) S.buf[i] = peek(0x81 + i);
    return S.buf[0..i];
}

fn testBasic() void {
    var dirty: u32 = 0;
    for (&bss) |*b| dirty |= @as(*volatile u8, b).*;
    expect("bss", dirty, 0);
    expect("data", initialized, 0x12345678);
    // Selectors have the privilege level of a program, and the stack is on top
    expect("cs rpl", asm volatile ("mov %%cs, %[r]"
        : [r] "=r" (-> u32),
    ) & 3, 3);
    expect("sp page", asm volatile ("mov %%esp, %[r]"
        : [r] "=r" (-> u32),
    ) >> 12, 0x1FF);
    // Base page: tail with leading blank in capitals, and FCBs from the words
    expect("tail blank", peek(0x81), ' ');
    expect("fcb1", peek(0x5D), 'B');
    expect("fcb2", peek(0x6D), 'M');
    expect("tail end", peek(0x81 + @as(u32, peek(0x80))), 0);
    print("TAIL[");
    print(tail());
    print("]\r\n");
    expect("version", call(12, 0), 0x2022);
    expect("cpm 3 version", call(163, 0), 0x2001);
    expect("eax high ignored", call(0xABCD_000C, 0), 0x2022);
    expect("unknown 249", call(249, 0), 0xFFFF);
    expect("unknown 0x1234", call(0x1234, 0), 0xFFFF);
    // The drive number, in registers that must all survive the call
    const Regs = extern struct { ebx: u32, ecx: u32, edx: u32, esi: u32, edi: u32, ebp: u32, ds: u32, es: u32, fs: u32, gs: u32 };
    var r: Regs = std.mem.zeroes(Regs);
    asm volatile (
        \\ pushal
        \\ pushl %%edi
        \\ movl $0x11111111, %%ebx
        \\ movl $0x22222222, %%ecx
        \\ movl $0x33333333, %%edx
        \\ movl $0x44444444, %%esi
        \\ movl $0x55555555, %%edi
        \\ movl $0x66666666, %%ebp
        \\ movl $25, %%eax
        \\ int $0x30
        \\ xchgl %%edi, (%%esp)
        \\ movl %%ebx, 0(%%edi)
        \\ movl %%ecx, 4(%%edi)
        \\ movl %%edx, 8(%%edi)
        \\ movl %%esi, 12(%%edi)
        \\ popl 16(%%edi)
        \\ movl %%ebp, 20(%%edi)
        \\ movw %%ds, 24(%%edi)
        \\ movw %%es, 28(%%edi)
        \\ movw %%fs, 32(%%edi)
        \\ movw %%gs, 36(%%edi)
        \\ popal
        :
        : [r] "{edi}" (&r),
        : .{ .memory = true, .cc = true });
    expect("ebx", r.ebx, 0x11111111);
    expect("ecx", r.ecx, 0x22222222);
    expect("edx", r.edx, 0x33333333);
    expect("esi", r.esi, 0x44444444);
    expect("edi", r.edi, 0x55555555);
    expect("ebp", r.ebp, 0x66666666);
    expect("ds rpl", r.ds & 3, 3);
    expect("es", r.es, r.ds);
    expect("fs", r.fs, r.ds);
    expect("gs", r.gs, r.ds);
    // Memory layout
    var layout: [9]u32 = undefined;
    expect("228", call(228, addr(&layout)), 0);
    expect("tpa start", layout[5], 0x400000);
    expect("stack start", layout[6], 0x5F0000);
    expect("tpa end", layout[7], 0x600000);
    // No network interface and no channels
    expect("242", call(242, 0), 0xFFFFFFFF);
    expect("247", call(247, 0), 0xFFFFFFFF);
    expect("248 rate", call(248, 38 << 16), 0xFF);
    expect("248 other", call(248, 1 << 16), 0xFFFF);
}

fn testPointers() void {
    // Each must fail, not stop the program or the system
    for ([_]u32{ 0x1FFFFF, 0x200000, 0x3FFFFF, 0x400000, 0x8000_0000, 0xFFFF_FFFF }) |p| {
        expect("open", call(15, p) & 0xFF, 0xFF);
        expect("228", call(228, p), 0xFFFF);
        expect("240", call(240, p) & 0xFF, 0xFF);
        expect("241", call(241, p), 0xFFFF);
        expect("31", call(31, p), 0xFFFF);
    }
    // A DMA address half outside is refused, and the old one stays
    expect("bad DMA", call(26, 0x1FFFFF), 0xFFFF);
    expect("top DMA", call(26, 0x1FFF80), 0);
    _ = call(26, 0x80);
    makeFcb(&fcb, 0, "ONE     TXT");
    expect("open ONE", call(15, addr(&fcb)), 0);
    _ = call(26, 0x200000);
    expect("read", call(20, addr(&fcb)), 0);
    expect("old DMA", peek(0x80), 'P');
    _ = call(16, addr(&fcb));
    // A string that runs out of the 2 MB without its "$"
    @as(*volatile u8, @ptrFromInt(0x1FFFFF)).* = '.';
    expect("9", call(9, 0x1FFFFF), 0xFFFF);
}

/// `T386 FILES` with a drive number: 1 = A: (tdfsd), 2 = B: (local FAT).
fn testFiles(drive: u8) void {
    // Default DMA address is 0x80, until function 26
    makeFcb(&fcb, 1, "ONE     TXT");
    fcb[32] = 0xFF; // counts as 0
    expect("open ONE", call(15, addr(&fcb)), 0);
    expect("cr", fcb[32], 0);
    expect("read ONE", call(20, addr(&fcb)), 0);
    expect("default DMA", peek(0x80), 'P');
    expect("default DMA end", peek(0xFF), 'X');
    // 13 keeps the DMA address
    _ = call(26, addr(&rec));
    rec[0] = 0;
    expect("reset", call(13, 0), 0);
    fcb[32] = 0;
    expect("read again", call(20, addr(&fcb)), 0);
    expect("DMA after 13", rec[0], 'P');
    _ = call(16, addr(&fcb));

    // Write 300 records, read them back in random order
    makeFcb(&fcb, drive, "T386    TMP");
    _ = call(19, addr(&fcb));
    makeFcb(&fcb, drive, "T386    TMP");
    expect("make", call(22, addr(&fcb)), 0);
    var i: u32 = 0;
    while (i < 300) : (i += 1) {
        rec = @splat(@truncate(i));
        rec[1] = @truncate(i >> 8);
        expect("write", call(21, addr(&fcb)), 0);
    }
    expect("close", call(16, addr(&fcb)), 0);
    makeFcb(&fcb, drive, "T386    TMP");
    expect("reopen", call(15, addr(&fcb)), 0);
    i = 0;
    while (i < 300) : (i += 1) {
        const n = (i * 77) % 300;
        fcb[33] = @truncate(n);
        fcb[34] = @truncate(n >> 8);
        fcb[35] = 0;
        rec = @splat(0xEE);
        expect("random read", call(33, addr(&fcb)), 0);
        expect("record", rec[0], n & 0xFF);
        expect("record hi", rec[1], n >> 8);
        expect("record end", rec[127], n & 0xFF);
    }
    _ = call(35, addr(&fcb));
    expect("size", @as(u32, fcb[33]) | (@as(u32, fcb[34]) << 8), 300);

    // T-46 and T-47; the range has to be the same for the unlock
    var lock: [4]u32 = .{ addr(&fcb), 0, 128, 0 };
    expect("lock", call(240, addr(&lock)), 0);
    lock = .{ addr(&fcb), 0, 127, 1 };
    expect("unlock other range", call(240, addr(&lock)), 0xFF);
    lock = .{ addr(&fcb), 0, 128, 1 };
    expect("unlock", call(240, addr(&lock)), 0);
    expect("unlock again", call(240, addr(&lock)), 0xFF);
    _ = call(16, addr(&fcb));

    // Search: F_SNEXT with EDX = 0, and the search FCB isn't changed
    makeFcb(&fcb2, drive, "SRCH????TMP");
    i = 0;
    while (i < 3) : (i += 1) {
        makeFcb(&fcb, drive, "SRCH0   TMP");
        fcb[5] = '0' + @as(u8, @intCast(i));
        _ = call(19, addr(&fcb));
        fcb[12] = 0;
        expect("make SRCH", call(22, addr(&fcb)), 0);
        _ = call(16, addr(&fcb));
    }
    const before = fcb2;
    var found: u32 = 0;
    var rc = call(17, addr(&fcb2));
    while (rc != 0xFF and found < 10) {
        if (rc > 3) {
            expect("search code", rc, 0);
            break;
        }
        expect("found name", rec[rc * 32 + 4], 'H');
        found += 1;
        rc = call(18, 0);
    }
    expect("found", found, 3);
    expect("search FCB", @intFromBool(std.mem.eql(u8, &before, &fcb2)), 1);
    i = 0;
    while (i < 3) : (i += 1) {
        makeFcb(&fcb, drive, "SRCH0   TMP");
        fcb[5] = '0' + @as(u8, @intCast(i));
        expect("delete", call(19, addr(&fcb)), 0);
    }
    makeFcb(&fcb, drive, "T386    TMP");
    expect("delete T386", call(19, addr(&fcb)), 0);

    // Disk parameter block of the current drive
    const old = call(25, 0);
    _ = call(14, drive - 1);
    var dpb: [17]u8 = @splat(0xEE);
    expect("dpb", call(31, addr(&dpb)), 0);
    expect("dpb end", dpb[16], 0xEE);
    expect("dpb blm", dpb[3], (@as(u32, 1) << @intCast(dpb[2])) - 1);
    if (dpb[2] < 3 or dpb[2] > 7) expect("dpb bsh", dpb[2], 5);
    print("DPB");
    for (dpb[0..16]) |b| {
        _ = call(2, ' ');
        _ = call(2, "0123456789ABCDEF"[b >> 4]);
        _ = call(2, "0123456789ABCDEF"[b & 15]);
    }
    print("\r\n");
    _ = call(14, old);
}

/// Function 241 with its 32-bit block: finds the CONCTL module by name.
fn testUser() void {
    rec = @splat(0);
    @memcpy(rec[0..8], "CONCTL  ");
    var req: [6]u32 = .{ 0, 0, 0, 0, addr(&rec), 0xEEEEEEEE };
    expect("241 find", call(241, addr(&req)), 16);
    expect("241 ax", req[1] >> 16, 16);
    expect("241 end", req[5], 0xEEEEEEEE);
    req[4] = 0x1FFFF0; // the buffer has to be in the 2 MB too
    expect("241 bad buffer", call(241, addr(&req)), 0xFFFF);
}

/// Keeps its own values in memory, GS, x87 and SSE while another session runs.
/// `HOLD 1` and `HOLD 2` use different ones.
fn testHold(which: u32, rounds: u32) void {
    const own_gs: u32 = if (which == 1) 0 else asm volatile ("movl %%ds, %[r]"
        : [r] "=r" (-> u32),
    );
    var i: u32 = 0;
    while (i < 5000) : (i += 1) bss[i] = @truncate(i *% (6 + which));
    asm volatile ("fninit; fldpi; fildl (%[p])"
        :
        : [p] "r" (&which),
        : .{ .memory = true });
    const v: @Vector(4, u32) = .{ 1, 2, which + 100, 4 };
    asm volatile ("movups (%[p]), %%xmm3"
        :
        : [p] "r" (&v),
        : .{ .memory = true });
    asm volatile ("movl %[z], %%gs"
        :
        : [z] "r" (own_gs),
    );
    i = 0;
    while (i < rounds) : (i += 1) {
        var spin: u32 = 3_000_000;
        asm volatile ("1: decl %[n]; jnz 1b"
            : [n] "+r" (spin),
        );
        spin = 0;
        _ = call(25, 0);
        const gs = asm volatile ("movl %%gs, %[r]"
            : [r] "=r" (-> u32),
        );
        expect("gs", gs, own_gs);
    }
    var st: f64 = 0;
    asm volatile ("fstpl (%[p])"
        :
        : [p] "r" (&st),
        : .{ .memory = true });
    expect("st0", @intFromBool(st == @as(f64, @floatFromInt(which))), 1);
    asm volatile ("fstpl (%[p])"
        :
        : [p] "r" (&st),
        : .{ .memory = true });
    expect("st1", @intFromBool(st == std.math.pi), 1);
    var out: @Vector(4, u32) = @splat(0);
    asm volatile ("movups %%xmm3, (%[p])"
        :
        : [p] "r" (&out),
        : .{ .memory = true });
    expect("xmm3", out[2], which + 100);
    i = 0;
    while (i < 5000) : (i += 1) expect("memory", bss[i], @as(u8, @truncate(i *% (6 + which))));
}

export fn main386() callconv(.c) noreturn {
    const t = tail();
    var name = t;
    while (name.len > 0 and name[0] == ' ') name = name[1..];
    if (std.mem.indexOfScalar(u8, name, ' ')) |i| name = name[0..i];

    if (std.mem.eql(u8, name, "BASIC")) testBasic();
    if (std.mem.eql(u8, name, "POINTERS")) testPointers();
    if (std.mem.eql(u8, name, "FILESA")) testFiles(1);
    if (std.mem.eql(u8, name, "FILESB")) testFiles(2);
    if (std.mem.eql(u8, name, "USER")) testUser();
    if (std.mem.eql(u8, name, "HOLD")) testHold(t[t.len - 1] - '0', 150);
    if (std.mem.eql(u8, name, "LOCK")) {
        // "LOCK A": tries a range on A:; "LOCK A WAIT": then waits for a key
        const drive = t[6] - 'A' + 1;
        makeFcb(&fcb, drive, "LOCK386 DAT");
        if (call(15, addr(&fcb)) == 0xFF) {
            makeFcb(&fcb, drive, "LOCK386 DAT");
            _ = call(22, addr(&fcb));
        }
        var lock: [4]u32 = .{ addr(&fcb), if (t.len > 7) 100 else 149, 50, 0 };
        print(if (call(240, addr(&lock)) == 0) "RANGE LOCKED\r\n" else "RANGE BUSY\r\n");
        if (t.len > 7) _ = call(1, 0);
    }
    if (std.mem.eql(u8, name, "OUTSIDE")) _ = peek(0x20_0000);
    if (std.mem.eql(u8, name, "KERNEL")) _ = peek(0xC000_0000);
    if (std.mem.eql(u8, name, "DIVIDE")) asm volatile ("xorl %%ecx, %%ecx; divl %%ecx" ::: .{ .eax = true, .ecx = true, .edx = true });
    if (std.mem.eql(u8, name, "CLI")) asm volatile ("cli");
    if (std.mem.eql(u8, name, "PORT")) asm volatile ("outb %%al, $0x80");
    if (std.mem.eql(u8, name, "INT80")) asm volatile ("int $0x80");
    if (std.mem.eql(u8, name, "SPIN")) {
        print("SPINNING\r\n");
        while (true) asm volatile ("pause");
    }
    print(name);
    print(" DONE ");
    printHex(failures);
    print("\r\n");
    _ = call(0, 0);
    unreachable;
}

export fn _start() linksection(".text._start") callconv(.naked) noreturn {
    asm volatile ("call main386");
}
