//! Kernel Memory Manager (`MEMMGR`)
//!
//! Strictly CPU- and board-independent: relies only on `hal` for RAM bounds,
//! kernel image range, DTB range, and interrupt masking.
//!
//! Provides:
//! - 4 KB physically contiguous page allocator (`allocPages` / `freePages`)
//!   carving out OpenSBI, kernel image, and DTB.
//! - Generic `Pool(T)` fixed-size slab allocator backed by 4 KB pages.
//! - 256-byte TurboDOS message buffer pool (`allocMsgBuf` / `freeMsgBuf`).
//! - 16 KB canary-guarded kernel stack allocator (`allocStack` / `freeStack` /
//!   `checkStackCanary`).

const std = @import("std");
const builtin = @import("builtin");

const hal = if (builtin.is_test) TestHal else @import("hal");

pub const PAGE_SIZE: usize = 4096;
pub const MSG_BUF_SIZE: usize = 256;
pub const STACK_PAGES: usize = 4;
pub const STACK_SIZE: usize = STACK_PAGES * PAGE_SIZE;
pub const STACK_CANARY: usize = if (@bitSizeOf(usize) == 64) 0xDEAD_BEEF_CAFE_BABE else 0xDEAD_CAFE;
pub const STACK_FILL_BYTE: u8 = 0xA5;
pub const STACK_MIN_HEADROOM: usize = 2048;

/// Pages that programs can't have, so that the kernel can still start and end
/// sessions and send messages when programs have taken all other memory.
pub const KERNEL_RESERVE_PAGES: usize = 256;

pub const MsgBuf = [MSG_BUF_SIZE]u8;

pub const KernelStack = struct {
    base: usize,
    top: usize,
};

pub const Stats = struct {
    managed_start: usize,
    ram_end: usize,
    total_pages: usize,
    free_pages: usize,
    bitmap_start: usize,
    bitmap_pages: usize,
};

var initialized: bool = false;
var managed_start: usize = 0;
var ram_end: usize = 0;
var total_pages: usize = 0;
var free_pages: usize = 0;
var bitmap_start: usize = 0;
var bitmap_pages: usize = 0;
var bitmap: []u8 = &.{};
/// All pages below this one are in use.
var first_free: usize = 0;

var msg_pool: Pool(MsgBuf) = .{};

inline fn alignDown(val: usize, alignment: usize) usize {
    return val & ~(alignment - 1);
}

inline fn alignUp(val: usize, alignment: usize) usize {
    return (val + alignment - 1) & ~(alignment - 1);
}

inline fn alignDownU64(val: u64, alignment: u64) u64 {
    return val & ~(alignment - 1);
}

inline fn alignUpU64(val: u64, alignment: u64) u64 {
    return (val +| (alignment - 1)) & ~(alignment - 1);
}

fn rangesOverlap(a_start: usize, a_end: usize, b_start: usize, b_end: usize) bool {
    return a_start < b_end and b_start < a_end;
}

fn rangesOverlapU64(a_start: u64, a_end: u64, b_start: u64, b_end: u64) bool {
    return a_start < b_end and b_start < a_end;
}

fn computeInitBounds(
    comptime Addr: type,
    ram_start_u64: u64,
    ram_size_u64: u64,
    kern_start_u64: u64,
    kern_size_u64: u64,
) ?struct { managed_start: Addr, ram_end: Addr } {
    const max_addr_u64: u64 = std.math.maxInt(Addr);
    const kern_end_u64 = kern_start_u64 +| kern_size_u64;
    const raw_start_u64 = @max(ram_start_u64, kern_end_u64);
    const aligned_start_u64 = alignUpU64(raw_start_u64, PAGE_SIZE);
    const raw_end_u64 = @min(ram_start_u64 +| ram_size_u64, max_addr_u64);
    const aligned_end_u64 = alignDownU64(raw_end_u64, PAGE_SIZE);
    if (aligned_end_u64 <= aligned_start_u64) return null;
    return .{
        .managed_start = @intCast(aligned_start_u64),
        .ram_end = @intCast(aligned_end_u64),
    };
}

inline fn isPageUsed(idx: usize) bool {
    return (bitmap[idx >> 3] & (@as(u8, 1) << @as(u3, @truncate(idx & 7)))) != 0;
}

inline fn setPageUsed(idx: usize) void {
    bitmap[idx >> 3] |= @as(u8, 1) << @as(u3, @truncate(idx & 7));
}

inline fn setPageFree(idx: usize) void {
    bitmap[idx >> 3] &= ~(@as(u8, 1) << @as(u3, @truncate(idx & 7)));
}

fn markRangeUsed(range_start: u64, range_end: u64) void {
    if (range_end <= range_start) return;
    const clipped_start_u64 = @max(range_start, @as(u64, managed_start));
    const clipped_end_u64 = @min(range_end, @as(u64, ram_end));
    if (clipped_end_u64 <= clipped_start_u64) return;

    const clipped_start: usize = @intCast(clipped_start_u64);
    const clipped_end: usize = @intCast(clipped_end_u64);
    const first_page = (alignDown(clipped_start, PAGE_SIZE) - managed_start) / PAGE_SIZE;
    const end_page = (alignUp(clipped_end, PAGE_SIZE) - managed_start) / PAGE_SIZE;
    var idx = first_page;
    while (idx < end_page and idx < total_pages) : (idx += 1) {
        if (!isPageUsed(idx)) {
            setPageUsed(idx);
            free_pages -= 1;
        }
    }
}

/// Initializes the kernel page allocator and pools from HAL memory ranges.
/// Reserves OpenSBI (below kernel), the kernel image itself, DTB, and any
/// `/reserved-memory` ranges reported by firmware/DTB.
pub fn init() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    const kern = hal.kernelRange();
    const dtb = hal.dtbRange();
    const reserved = hal.reservedRanges();

    const bounds = computeInitBounds(usize, hal.ramStart(), hal.ramSize(), kern.start, kern.size) orelse
        @panic("memmgr: no usable RAM above kernel image");
    managed_start = bounds.managed_start;
    ram_end = bounds.ram_end;

    total_pages = (ram_end - managed_start) / PAGE_SIZE;
    const bitmap_bytes = (total_pages + 7) / 8;
    bitmap_pages = alignUp(bitmap_bytes, PAGE_SIZE) / PAGE_SIZE;

    const dtb_page_start: u64 = if (dtb.size > 0) alignDownU64(dtb.start, PAGE_SIZE) else 0;
    const dtb_page_end: u64 = if (dtb.size > 0) alignUpU64(@as(u64, dtb.start) +| dtb.size, PAGE_SIZE) else 0;

    var bm_addr_u64: u64 = managed_start;
    const bm_size_u64: u64 = @as(u64, bitmap_pages) * PAGE_SIZE;
    var adjusted = true;
    while (adjusted) {
        adjusted = false;
        if (dtb.size > 0 and rangesOverlapU64(bm_addr_u64, bm_addr_u64 +| bm_size_u64, dtb_page_start, dtb_page_end)) {
            bm_addr_u64 = dtb_page_end;
            adjusted = true;
            continue;
        }
        for (reserved) |r| {
            if (r.size == 0) continue;
            const r_start = alignDownU64(r.start, PAGE_SIZE);
            const r_end = alignUpU64(r.start +| r.size, PAGE_SIZE);
            if (rangesOverlapU64(bm_addr_u64, bm_addr_u64 +| bm_size_u64, r_start, r_end)) {
                bm_addr_u64 = r_end;
                adjusted = true;
                break;
            }
        }
    }
    if (bm_addr_u64 +| bm_size_u64 > ram_end) {
        @panic("memmgr: insufficient RAM for page bitmap");
    }

    const bm_addr: usize = @intCast(bm_addr_u64);
    bitmap_start = bm_addr;
    const bm_ptr: [*]u8 = @ptrFromInt(bm_addr);
    bitmap = bm_ptr[0 .. bitmap_pages * PAGE_SIZE];
    @memset(bitmap, 0);

    // Mark padding bits in the bitmap tail as used so scans never overrun.
    var tail_bit = total_pages;
    while (tail_bit < bitmap.len * 8) : (tail_bit += 1) {
        setPageUsed(tail_bit);
    }

    free_pages = total_pages;
    first_free = 0;

    // Carve out the bitmap pages, DTB range, and DTB /reserved-memory ranges.
    markRangeUsed(bm_addr, bm_addr + bitmap_pages * PAGE_SIZE);
    if (dtb.size > 0) {
        markRangeUsed(dtb_page_start, dtb_page_end);
    }
    for (reserved) |r| {
        if (r.size > 0) {
            markRangeUsed(r.start, r.start +| r.size);
        }
    }

    msg_pool = .{};
    initialized = true;
}

fn allocPagesNoZeroLocked(count: usize) ?[*]align(PAGE_SIZE) u8 {
    if (!initialized or count == 0 or count > free_pages) return null;

    var run_start: usize = 0;
    var run_len: usize = 0;
    var seen_free = false;
    var idx: usize = first_free;

    while (idx < total_pages) {
        // Fast-skip fully allocated bytes when searching for the start of a run.
        if (run_len == 0 and (idx & 7) == 0 and bitmap[idx >> 3] == 0xFF) {
            idx += 8;
            continue;
        }
        if (!isPageUsed(idx)) {
            if (run_len == 0) run_start = idx;
            if (run_len == 0 and !seen_free) {
                seen_free = true;
                first_free = idx;
            }
            run_len += 1;
            if (run_len == count) {
                var k: usize = 0;
                while (k < count) : (k += 1) {
                    setPageUsed(run_start + k);
                }
                free_pages -= count;
                if (run_start == first_free) first_free += count;
                const addr = managed_start + run_start * PAGE_SIZE;
                return @ptrFromInt(addr);
            }
        } else {
            run_len = 0;
        }
        idx += 1;
    }

    return null;
}

fn allocPagesLocked(count: usize) ?[*]align(PAGE_SIZE) u8 {
    const ptr = allocPagesNoZeroLocked(count) orelse return null;
    @memset(ptr[0 .. count * PAGE_SIZE], 0);
    return ptr;
}

/// Allocates `count` physically contiguous, 4 KB-aligned zeroed pages.
/// Interrupts are restored before zeroing so multi-MB allocations never drop 50 Hz ticks.
pub fn allocPages(count: usize) ?[*]align(PAGE_SIZE) u8 {
    const ptr = blk: {
        const irq = hal.disableInterrupts();
        defer hal.restoreInterrupts(irq);
        break :blk allocPagesNoZeroLocked(count);
    } orelse return null;

    @memset(ptr[0 .. count * PAGE_SIZE], 0);
    return ptr;
}

/// As `allocPages`, for programs: leaves the kernel its reserve.
pub fn allocUserPages(count: usize) ?[*]align(PAGE_SIZE) u8 {
    if (freePageCount() < KERNEL_RESERVE_PAGES + count) return null;
    return allocPages(count);
}

/// Frees `count` contiguous 4 KB pages previously returned by `allocPages`.
pub fn freePages(ptr: [*]align(PAGE_SIZE) u8, count: usize) void {
    if (count == 0) return;
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    const addr = @intFromPtr(ptr);
    if (addr < managed_start or (addr & (PAGE_SIZE - 1)) != 0) {
        @panic("memmgr: freePages address out of bounds or unaligned");
    }
    const start_idx = (addr - managed_start) / PAGE_SIZE;
    if (start_idx + count > total_pages) {
        @panic("memmgr: freePages range exceeds managed RAM");
    }

    var k: usize = 0;
    while (k < count) : (k += 1) {
        const idx = start_idx + k;
        if (!isPageUsed(idx)) {
            @panic("memmgr: double free in freePages");
        }
        setPageFree(idx);
        free_pages += 1;
    }
    first_free = @min(first_free, start_idx);
}

/// Generic fixed-size object pool backed by 4 KB pages.
pub fn Pool(comptime T: type) type {
    const slot_align = @max(@alignOf(T), @alignOf(usize));
    const slot_size = alignUp(@max(@sizeOf(T), @sizeOf(usize)), slot_align);
    if (slot_size > PAGE_SIZE) {
        @compileError("Pool element exceeds PAGE_SIZE");
    }
    const slots_per_page = PAGE_SIZE / slot_size;
    const FreeNode = struct {
        next: ?*@This(),
    };

    return struct {
        free_head: ?*FreeNode = null,
        in_use: usize = 0,

        pub fn alloc(self: *@This()) ?*T {
            const irq = hal.disableInterrupts();
            defer hal.restoreInterrupts(irq);

            if (self.free_head == null) {
                const page = allocPagesLocked(1) orelse return null;
                const base = @intFromPtr(page);
                var i: usize = slots_per_page;
                while (i > 0) {
                    i -= 1;
                    const node: *FreeNode = @ptrFromInt(base + i * slot_size);
                    node.next = self.free_head;
                    self.free_head = node;
                }
            }

            const node = self.free_head.?;
            self.free_head = node.next;
            self.in_use += 1;

            const bytes: [*]u8 = @ptrCast(node);
            @memset(bytes[0..@sizeOf(T)], 0);
            return @ptrCast(@alignCast(node));
        }

        pub fn free(self: *@This(), item: *T) void {
            const irq = hal.disableInterrupts();
            defer hal.restoreInterrupts(irq);

            const node: *FreeNode = @ptrCast(@alignCast(item));
            node.next = self.free_head;
            self.free_head = node;
            if (self.in_use > 0) {
                self.in_use -= 1;
            }
        }
    };
}

/// Allocates a 256-byte zeroed TurboDOS message buffer.
pub fn allocMsgBuf() ?*MsgBuf {
    return msg_pool.alloc();
}

/// Returns a 256-byte message buffer to the pool.
pub fn freeMsgBuf(buf: *MsgBuf) void {
    msg_pool.free(buf);
}

/// Allocates a 16 KB canary-guarded kernel stack painted with `STACK_FILL_BYTE`.
pub fn allocStack() ?KernelStack {
    const pages = allocPages(STACK_PAGES) orelse return null;
    const base = @intFromPtr(pages);
    @memset(pages[@sizeOf(usize)..STACK_SIZE], STACK_FILL_BYTE);
    const canary_ptr: *volatile usize = @ptrFromInt(base);
    canary_ptr.* = STACK_CANARY;
    return .{
        .base = base,
        .top = base + STACK_SIZE,
    };
}

/// Frees a kernel stack previously allocated with `allocStack`.
pub fn freeStack(stack_base: usize) void {
    if (stack_base == 0 or (stack_base & (PAGE_SIZE - 1)) != 0) {
        @panic("memmgr: invalid stack_base in freeStack");
    }
    freePages(@ptrFromInt(stack_base), STACK_PAGES);
}

/// Checks that the stack-bottom canary word has not been overwritten.
pub fn checkStackCanary(stack_base: usize) bool {
    if (stack_base == 0 or (stack_base & (PAGE_SIZE - 1)) != 0) return false;
    const canary_ptr: *const volatile usize = @ptrFromInt(stack_base);
    return canary_ptr.* == STACK_CANARY;
}

/// Returns how many bytes above the bottom canary remain untouched (`STACK_FILL_BYTE`).
pub fn stackFreeBytes(stack_base: usize) usize {
    if (!checkStackCanary(stack_base)) return 0;
    const ptr: [*]const u8 = @ptrFromInt(stack_base);
    var i: usize = @sizeOf(usize);
    while (i < STACK_SIZE) : (i += 1) {
        if (ptr[i] != STACK_FILL_BYTE) break;
    }
    return i - @sizeOf(usize);
}

/// Checks that the stack canary is intact and at least `min_free` bytes above
/// the canary remain untouched (detecting a nearly full stack before overflow).
pub fn checkStackHeadroom(stack_base: usize, min_free: usize) bool {
    if (!checkStackCanary(stack_base)) return false;
    // This runs at every context switch, so it compares whole words, eight at a
    // time: byte by byte it took most of the time of a 25 MHz CPU.
    const fill: usize = @bitCast(@as([@sizeOf(usize)]u8, @splat(STACK_FILL_BYTE)));
    const limit = @min(@sizeOf(usize) + min_free, STACK_SIZE);
    const words = @as([*]const usize, @ptrFromInt(stack_base))[1 .. limit / @sizeOf(usize)];
    var i: usize = 0;
    while (i + 8 <= words.len) : (i += 8) {
        var diff: usize = 0;
        inline for (0..8) |k| diff |= words[i + k] ^ fill;
        if (diff != 0) return false;
    }
    while (i < words.len) : (i += 1) {
        if (words[i] != fill) return false;
    }
    const bytes: [*]const u8 = @ptrFromInt(stack_base);
    for (bytes[limit - limit % @sizeOf(usize) .. limit]) |b| {
        if (b != STACK_FILL_BYTE) return false;
    }
    return true;
}

pub fn freePageCount() usize {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return free_pages;
}

pub fn totalManagedPages() usize {
    return total_pages;
}

pub fn stats() Stats {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return .{
        .managed_start = managed_start,
        .ram_end = ram_end,
        .total_pages = total_pages,
        .free_pages = free_pages,
        .bitmap_start = bitmap_start,
        .bitmap_pages = bitmap_pages,
    };
}

// --- Host unit tests ---

const TestHal = struct {
    pub const MemRange = struct {
        start: usize,
        size: usize,
    };

    pub const PhysRange = struct {
        start: u64,
        size: u64,
    };

    // 1 MiB simulated RAM (256 pages of 4 KB).
    var fake_ram: [256 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    var kernel_size: usize = 16 * PAGE_SIZE;
    var dtb_offset: usize = 20 * PAGE_SIZE;
    var dtb_len: usize = 3 * PAGE_SIZE;
    var reserved: []const PhysRange = &.{};

    pub fn disableInterrupts() usize {
        return 1;
    }

    pub fn restoreInterrupts(_: usize) void {}

    pub fn ramStart() usize {
        return @intFromPtr(&fake_ram[0]);
    }

    pub fn ramSize() usize {
        return fake_ram.len;
    }

    pub fn kernelRange() MemRange {
        // Simulate OpenSBI in first 8 pages, kernel in next `kernel_size` bytes.
        return .{
            .start = ramStart() + 8 * PAGE_SIZE,
            .size = kernel_size,
        };
    }

    pub fn dtbRange() MemRange {
        return .{
            .start = ramStart() + dtb_offset,
            .size = dtb_len,
        };
    }

    pub fn reservedRanges() []const PhysRange {
        return reserved;
    }
};

test "memmgr carves out OpenSBI, kernel, DTB, and allocates/frees pages" {
    // DTB sits near the top of RAM (pages 240..243).
    TestHal.kernel_size = 12 * PAGE_SIZE; // kernel ends at page 20
    TestHal.dtb_offset = 240 * PAGE_SIZE;
    TestHal.dtb_len = 3 * PAGE_SIZE;
    TestHal.reserved = &.{};

    init();
    const s = stats();
    try std.testing.expectEqual(@as(usize, 236), s.total_pages);
    try std.testing.expectEqual(@as(usize, 236 - 1 - 3), s.free_pages);

    const p1 = allocPages(4).?;
    try std.testing.expect(@intFromPtr(p1) % PAGE_SIZE == 0);
    try std.testing.expectEqual(s.free_pages - 4, freePageCount());

    const dtb_start = TestHal.dtbRange().start;
    const dtb_end = dtb_start + TestHal.dtbRange().size;
    try std.testing.expect(!rangesOverlap(
        @intFromPtr(p1),
        @intFromPtr(p1) + 4 * PAGE_SIZE,
        dtb_start,
        dtb_end,
    ));

    freePages(p1, 4);
    try std.testing.expectEqual(s.free_pages, freePageCount());
}

test "memmgr finds pages freed below and leaves the kernel its reserve" {
    TestHal.kernel_size = 12 * PAGE_SIZE;
    TestHal.dtb_offset = 240 * PAGE_SIZE;
    TestHal.dtb_len = 3 * PAGE_SIZE;
    TestHal.reserved = &.{};
    init();
    var got: [232][*]align(PAGE_SIZE) u8 = undefined;
    for (&got) |*p| p.* = allocPages(1).?;
    try std.testing.expect(allocPages(1) == null);
    // A gap of one page is too small for two, and must still be found later.
    freePages(got[7], 1);
    freePages(got[100], 1);
    freePages(got[101], 1);
    try std.testing.expectEqual(got[100], allocPages(2).?);
    try std.testing.expectEqual(got[7], allocPages(1).?);
    try std.testing.expect(allocPages(1) == null);
    for (got) |p| freePages(p, 1);
    try std.testing.expect(allocUserPages(1) == null); // the test RAM is smaller than the reserve
    try std.testing.expectEqual(got[0], allocPages(3).?);
}

test "memmgr handles DTB directly after kernel without overwriting DTB" {
    TestHal.kernel_size = 12 * PAGE_SIZE; // kernel ends at page 20
    TestHal.dtb_offset = 20 * PAGE_SIZE; // DTB sits right at page 20..22
    TestHal.dtb_len = 2 * PAGE_SIZE + 128; // rounds up to 3 pages (20..23)
    TestHal.reserved = &.{};

    init();
    const s = stats();
    // Bitmap must have been placed after DTB (at page 23).
    try std.testing.expectEqual(TestHal.ramStart() + 23 * PAGE_SIZE, s.bitmap_start);
    try std.testing.expectEqual(@as(usize, 236 - 1 - 3), s.free_pages);
}

test "memmgr reserves /reserved-memory ranges and avoids placing bitmap over them" {
    TestHal.kernel_size = 12 * PAGE_SIZE; // kernel ends at page 20
    TestHal.dtb_offset = 240 * PAGE_SIZE;
    TestHal.dtb_len = PAGE_SIZE;
    const resv = [_]TestHal.PhysRange{
        .{ .start = TestHal.ramStart() + 20 * PAGE_SIZE, .size = 2 * PAGE_SIZE },
        .{ .start = TestHal.ramStart() + 100 * PAGE_SIZE, .size = 5 * PAGE_SIZE },
    };
    TestHal.reserved = &resv;
    defer TestHal.reserved = &.{};

    init();
    const s = stats();
    try std.testing.expectEqual(TestHal.ramStart() + 22 * PAGE_SIZE, s.bitmap_start);
    try std.testing.expectEqual(@as(usize, 236 - 1 - 1 - 2 - 5), s.free_pages);
}

test "memmgr RV32 2 GB RAM bounds clip to page-aligned maxInt(u32) without overflow" {
    const b2g = computeInitBounds(u32, 0x8000_0000, 0x8000_0000, 0x8020_0000, 0x0004_0000).?;
    try std.testing.expectEqual(@as(u32, 0x8024_0000), b2g.managed_start);
    try std.testing.expectEqual(@as(u32, 0xFFFF_F000), b2g.ram_end);

    const b4g = computeInitBounds(u32, 0x8000_0000, 0xFFFF_FFFF, 0x8020_0000, 0x0004_0000).?;
    try std.testing.expectEqual(@as(u32, 0xFFFF_F000), b4g.ram_end);

    const b64 = computeInitBounds(u64, 0x8000_0000, 0x8000_0000, 0x8020_0000, 0x0004_0000).?;
    try std.testing.expectEqual(@as(u64, 0x1_0000_0000), b64.ram_end);
}

test "memmgr msgbuf pool and stack canary" {
    TestHal.kernel_size = 12 * PAGE_SIZE;
    TestHal.dtb_offset = 240 * PAGE_SIZE;
    TestHal.dtb_len = PAGE_SIZE;
    TestHal.reserved = &.{};
    init();

    const m1 = allocMsgBuf().?;
    const m2 = allocMsgBuf().?;
    try std.testing.expect(@intFromPtr(m1) != @intFromPtr(m2));
    m1[0] = 0xAA;
    m1[255] = 0x55;
    freeMsgBuf(m1);
    const m3 = allocMsgBuf().?;
    try std.testing.expectEqual(@intFromPtr(m1), @intFromPtr(m3));
    freeMsgBuf(m2);
    freeMsgBuf(m3);

    const stk = allocStack().?;
    try std.testing.expectEqual(stk.base + STACK_SIZE, stk.top);
    try std.testing.expect(checkStackCanary(stk.base));
    try std.testing.expectEqual(STACK_SIZE - @sizeOf(usize), stackFreeBytes(stk.base));
    try std.testing.expect(checkStackHeadroom(stk.base, STACK_MIN_HEADROOM));
    // Simulate stack growth leaving less than STACK_MIN_HEADROOM free bytes.
    const stk_bytes: [*]u8 = @ptrFromInt(stk.base);
    stk_bytes[@sizeOf(usize) + STACK_MIN_HEADROOM - 1] = 0x55;
    try std.testing.expect(checkStackCanary(stk.base));
    try std.testing.expectEqual(STACK_MIN_HEADROOM - 1, stackFreeBytes(stk.base));
    try std.testing.expect(!checkStackHeadroom(stk.base, STACK_MIN_HEADROOM));
    // Corrupt canary word and verify detection.
    @as(*volatile usize, @ptrFromInt(stk.base)).* = 0;
    try std.testing.expect(!checkStackCanary(stk.base));
    try std.testing.expectEqual(@as(usize, 0), stackFreeBytes(stk.base));
    try std.testing.expect(!checkStackHeadroom(stk.base, STACK_MIN_HEADROOM));
    freeStack(stk.base);
}
