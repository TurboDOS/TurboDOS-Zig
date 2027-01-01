//! x86-64 CPU state: GDT, TSS, IDT, control registers, interrupt flag.

pub const RFLAGS_IF: usize = 1 << 9;

pub const VEC_DOUBLE_FAULT: usize = 8;
pub const VEC_PAGE_FAULT: usize = 14;
pub const VEC_IRQ0: usize = 32;
pub const VEC_SYSCALL: usize = 0x30; // INT 0x30, as in .386 programs
/// All the vectors that nothing here uses, should the firmware have left an
/// interrupt on its way.
pub const VEC_STRAY: usize = 49;

const SEL_KCODE: u16 = 0x08;
const SEL_TSS: u16 = 0x28;
// Selectors of programs, with their privilege level 3
pub const SEL_UDATA: u16 = 0x1B;
pub const SEL_UCODE: u16 = 0x23;
pub const SEL_UCODE32: u16 = 0x3B; // .386 programs; also in trap.S
pub const SEL_UDATA32: u16 = 0x43;

/// Layout matching `trap.S`.
pub const TrapFrame = extern struct {
    /// Data segments, saved and restored for `.386` programs only.
    ds: u16,
    es: u16,
    fs: u16,
    gs: u16,
    pad: usize,
    r15: usize,
    r14: usize,
    r13: usize,
    r12: usize,
    r11: usize,
    r10: usize,
    r9: usize,
    r8: usize,
    rbp: usize,
    rdi: usize,
    rsi: usize,
    rdx: usize,
    rcx: usize,
    rbx: usize,
    rax: usize,
    vector: usize,
    err: usize,
    rip: usize,
    cs: usize,
    rflags: usize,
    rsp: usize,
    ss: usize,
};

const Tss = extern struct {
    reserved0: u32 align(4) = 0,
    rsp0: u64 align(4) = 0,
    rsp1: u64 align(4) = 0,
    rsp2: u64 align(4) = 0,
    reserved1: u64 align(4) = 0,
    ist: [7]u64 align(4) = @splat(0),
    reserved2: u64 align(4) = 0,
    reserved3: u16 = 0,
    iomap_base: u16 = 104, // no I/O bitmap: port I/O in a program faults
};

const Gate = extern struct {
    offset_lo: u16 = 0,
    selector: u16 = 0,
    ist: u8 = 0,
    attr: u8 = 0,
    offset_mid: u16 = 0,
    offset_hi: u32 = 0,
    reserved: u32 = 0,
};

const TablePtr = extern struct {
    limit: u16,
    base: u64 align(2),
};

comptime {
    if (@sizeOf(TrapFrame) != 24 * 8) @compileError("TrapFrame size mismatch with trap.S");
    if (@sizeOf(Tss) != 104) @compileError("TSS must be 104 bytes");
    if (@sizeOf(Gate) != 16) @compileError("IDT gate must be 16 bytes");
    if (@sizeOf(TablePtr) != 10) @compileError("GDTR/IDTR image must be 10 bytes");
}

extern const trap_stubs: u8;

/// The selectors are fixed in boot.S, trap.S and here.
var gdt: [9]u64 = .{
    0,
    0x00AF9A000000FFFF, // 0x08 kernel code
    0x00CF92000000FFFF, // 0x10 kernel data
    0x00CFF2000000FFFF, // 0x18 user data
    0x00AFFA000000FFFF, // 0x20 user code
    0, 0, // 0x28 TSS
    // As in MON32: base 0x400000 (the program area), limit 2 MB
    0x00C0FA40000001FF, // 0x38 .386 code
    0x00C0F240000001FF, // 0x40 .386 data
};
var tss: Tss = .{};
var idt: [256]Gate = @splat(.{});
var fault_stack: [4096]u8 align(16) = undefined;
var smap_on: bool = false;

/// Where traps from a program store their frame (set by `enter_user_asm`).
pub fn rsp0Ptr() usize {
    return @intFromPtr(&tss) + @offsetOf(Tss, "rsp0");
}

pub fn getRsp0() usize {
    return @intCast(tss.rsp0);
}

pub fn setRsp0(val: usize) void {
    tss.rsp0 = val;
}

pub fn init() void {
    // A kernel stack overrun must reach the panic message, so double faults
    // get a stack of their own.
    tss.ist[0] = @intFromPtr(&fault_stack) + fault_stack.len;

    const base: u64 = @intFromPtr(&tss);
    gdt[5] = (@sizeOf(Tss) - 1) | ((base & 0xFF_FFFF) << 16) | (@as(u64, 0x89) << 40) | (((base >> 24) & 0xFF) << 56);
    gdt[6] = base >> 32;
    const gdtr: TablePtr = .{ .limit = @sizeOf(@TypeOf(gdt)) - 1, .base = @intFromPtr(&gdt) };
    asm volatile ("lgdt (%[p])"
        :
        : [p] "r" (&gdtr),
        : .{ .memory = true }
    );
    asm volatile ("ltr %[sel]"
        :
        : [sel] "{ax}" (SEL_TSS),
        : .{ .memory = true }
    );

    for (&idt, 0..) |*g, n| {
        const vec: usize = @min(n, VEC_STRAY);
        const addr = @intFromPtr(&trap_stubs) + vec * 16;
        g.* = .{
            .offset_lo = @truncate(addr),
            .selector = SEL_KCODE,
            .ist = if (vec == VEC_DOUBLE_FAULT) 1 else 0,
            .attr = if (vec == VEC_SYSCALL) 0xEE else 0x8E, // interrupt gate, DPL 3 or 0
            .offset_mid = @truncate(addr >> 16),
            .offset_hi = @truncate(addr >> 32),
        };
    }
    const idtr: TablePtr = .{ .limit = @sizeOf(@TypeOf(idt)) - 1, .base = @intFromPtr(&idt) };
    asm volatile ("lidt (%[p])"
        :
        : [p] "r" (&idtr),
        : .{ .memory = true }
    );

    // SMEP and SMAP, where the CPU has them: the kernel cannot run program
    // memory, and reads or writes it only between stac and clac.
    if (cpuidEax(0) >= 7) {
        const ebx = cpuid7Ebx();
        var cr4 = asm volatile ("movq %%cr4, %[ret]"
            : [ret] "=r" (-> usize),
        );
        if ((ebx & (1 << 7)) != 0) cr4 |= 1 << 20;
        if ((ebx & (1 << 20)) != 0) {
            cr4 |= 1 << 21;
            smap_on = true;
        }
        asm volatile ("movq %[val], %%cr4"
            :
            : [val] "r" (cr4),
            : .{ .memory = true }
        );
    }
}

fn cpuidEax(leaf: u32) u32 {
    return asm volatile ("cpuid"
        : [a] "={eax}" (-> u32),
        : [l] "{eax}" (leaf),
          [c] "{ecx}" (@as(u32, 0)),
        : .{ .ebx = true, .ecx = true, .edx = true }
    );
}

fn cpuid7Ebx() u32 {
    return asm volatile ("cpuid"
        : [b] "={ebx}" (-> u32),
        : [l] "{eax}" (@as(u32, 7)),
          [c] "{ecx}" (@as(u32, 0)),
        : .{ .eax = true, .ecx = true, .edx = true }
    );
}

fn cpuid1Ecx() u32 {
    return asm volatile ("cpuid"
        : [c] "={ecx}" (-> u32),
        : [l] "{eax}" (@as(u32, 1)),
          [s] "{ecx}" (@as(u32, 0)),
        : .{ .eax = true, .ebx = true, .edx = true }
    );
}

fn cpuid1Edx() u32 {
    return asm volatile ("cpuid"
        : [d] "={edx}" (-> u32),
        : [l] "{eax}" (@as(u32, 1)),
          [s] "{ecx}" (@as(u32, 0)),
        : .{ .eax = true, .ebx = true, .ecx = true }
    );
}

pub fn hasApic() bool {
    return cpuid1Edx() & (1 << 9) != 0;
}

pub fn readMsr(number: u32) u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdmsr"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
        : [n] "{ecx}" (number),
    );
    return (@as(u64, hi) << 32) | lo;
}

pub fn writeMsr(number: u32, val: u64) void {
    asm volatile ("wrmsr"
        :
        : [n] "{ecx}" (number),
          [lo] "{eax}" (@as(u32, @truncate(val))),
          [hi] "{edx}" (@as(u32, @truncate(val >> 32))),
        : .{ .memory = true }
    );
}

/// Under QEMU or another hypervisor.
pub fn isVirtual() bool {
    return cpuid1Ecx() & (1 << 31) != 0;
}

/// RDSEED, or RDRAND where the CPU has only that. False: neither, or it doesn't work.
pub fn hardwareRandom(out: *[4]u64) bool {
    const seed = cpuidEax(0) >= 7 and cpuid7Ebx() & (1 << 18) != 0;
    if (!seed and cpuid1Ecx() & (1 << 30) == 0) return false;
    for (out, 0..) |*v, i| {
        // Both may fail for a moment, RDSEED more often.
        for (0..100) |_| {
            var ok: u8 = undefined;
            v.* = if (seed) asm volatile ("rdseedq %[ret]; setc %[ok]"
                : [ret] "=r" (-> u64),
                  [ok] "=q" (ok),
                :
                : .{ .cc = true }
            ) else asm volatile ("rdrandq %[ret]; setc %[ok]"
                : [ret] "=r" (-> u64),
                  [ok] "=q" (ok),
                :
                : .{ .cc = true }
            );
            if (ok != 0) break;
            asm volatile ("pause");
        } else return false;
        // Some CPUs give the same number for ever, all ones.
        if (v.* == ~@as(u64, 0) or (i > 0 and v.* == out[i - 1])) return false;
    }
    return true;
}

pub inline fn allowUserAccess() void {
    if (smap_on) asm volatile ("stac" ::: .{ .memory = true });
}

/// Also on every trap: a program can set the AC flag itself, and an interrupt
/// in the middle of a user copy arrives with it set.
pub inline fn denyUserAccess() void {
    if (smap_on) asm volatile ("clac" ::: .{ .memory = true });
}

pub inline fn enableInterrupts() void {
    asm volatile ("sti" ::: .{ .memory = true });
}

/// Returns the previous flags, for `restoreInterrupts`.
pub inline fn disableInterrupts() usize {
    return asm volatile (
        \\pushfq
        \\popq %[ret]
        \\cli
        : [ret] "=r" (-> usize),
        :
        : .{ .memory = true }
    );
}

pub inline fn restoreInterrupts(prev: usize) void {
    if ((prev & RFLAGS_IF) != 0) enableInterrupts();
}

pub inline fn interruptsEnabled() bool {
    const flags = asm volatile (
        \\pushfq
        \\popq %[ret]
        : [ret] "=r" (-> usize),
    );
    return (flags & RFLAGS_IF) != 0;
}

/// Sleeps until an interrupt has been served; leaves the interrupt flag as it
/// was. `sti` takes effect after `hlt` starts, so no wake-up can be lost.
/// Stops the CPU for good: only an NMI ends `hlt` with interrupts off.
pub fn haltForever() noreturn {
    while (true) asm volatile ("cli; hlt");
}

pub inline fn waitInterrupt() void {
    const was_on = interruptsEnabled();
    asm volatile (
        \\sti
        \\hlt
        ::: .{ .memory = true });
    if (!was_on) _ = disableInterrupts();
}

pub inline fn fence() void {
    asm volatile ("mfence" ::: .{ .memory = true });
}

pub inline fn readCr2() usize {
    return asm volatile ("movq %%cr2, %[ret]"
        : [ret] "=r" (-> usize),
    );
}

pub inline fn writeCr3(phys: usize) void {
    asm volatile ("movq %[val], %%cr3"
        :
        : [val] "r" (phys),
        : .{ .memory = true }
    );
}

pub inline fn readTsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return (@as(u64, hi) << 32) | lo;
}
