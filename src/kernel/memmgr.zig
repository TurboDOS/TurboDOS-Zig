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
//! - 8 KB canary-guarded kernel stack allocator (`allocStack` / `freeStack` /
//!   `checkStackCanary`).

const std = @import("std");
const builtin = @import("builtin");

const hal = if (builtin.is_test) TestHal else @import("hal");

pub const PAGE_SIZE: usize = 4096;
pub const MSG_BUF_SIZE: usize = 256;
pub const STACK_PAGES: usize = 2;
pub const STACK_SIZE: usize = STACK_PAGES * PAGE_SIZE;
pub const STACK_CANARY: usize = if (@bitSizeOf(usize) == 64) 0xDEAD_BEEF_CAFE_BABE else 0xDEAD_CAFE;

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

var msg_pool: Pool(MsgBuf) = .{};

inline fn alignDown(val: usize, alignment: usize) usize {
    return val & ~(alignment - 1);
}

inline fn alignUp(val: usize, alignment: usize) usize {
    return (val + alignment - 1) & ~(alignment - 1);
}

fn rangesOverlap(a_start: usize, a_end: usize, b_start: usize, b_end: usize) bool {
    return a_start < b_end and b_start < a_end;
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

fn markRangeUsed(range_start: usize, range_end: usize) void {
    if (range_end <= range_start) return;
    const clipped_start = @max(range_start, managed_start);
    const clipped_end = @min(range_end, ram_end);
    if (clipped_end <= clipped_start) return;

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
/// Reserves OpenSBI (below kernel), the kernel image itself, and the DTB.
pub fn init() void {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);

    const ram_start = hal.ramStart();
    const ram_size = hal.ramSize();
    const kern = hal.kernelRange();
    const dtb = hal.dtbRange();

    const kern_end = kern.start + kern.size;
    // Everything below `__kernel_end` (OpenSBI + kernel image) is reserved.
    managed_start = alignUp(@max(ram_start, kern_end), PAGE_SIZE);
    ram_end = alignDown(ram_start + ram_size, PAGE_SIZE);

    if (ram_end <= managed_start) {
        @panic("memmgr: no usable RAM above kernel image");
    }

    total_pages = (ram_end - managed_start) / PAGE_SIZE;
    const bitmap_bytes = (total_pages + 7) / 8;
    bitmap_pages = alignUp(bitmap_bytes, PAGE_SIZE) / PAGE_SIZE;

    const dtb_page_start = if (dtb.size > 0) alignDown(dtb.start, PAGE_SIZE) else 0;
    const dtb_page_end = if (dtb.size > 0) alignUp(dtb.start + dtb.size, PAGE_SIZE) else 0;

    var bm_addr = managed_start;
    if (dtb.size > 0 and rangesOverlap(bm_addr, bm_addr + bitmap_pages * PAGE_SIZE, dtb_page_start, dtb_page_end)) {
        bm_addr = dtb_page_end;
    }
    if (bm_addr + bitmap_pages * PAGE_SIZE > ram_end) {
        @panic("memmgr: insufficient RAM for page bitmap");
    }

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

    // Carve out the bitmap pages and DTB range.
    markRangeUsed(bm_addr, bm_addr + bitmap_pages * PAGE_SIZE);
    if (dtb.size > 0) {
        markRangeUsed(dtb_page_start, dtb_page_end);
    }

    msg_pool = .{};
    initialized = true;
}

fn allocPagesLocked(count: usize) ?[*]align(PAGE_SIZE) u8 {
    if (!initialized or count == 0 or count > free_pages) return null;

    var run_start: usize = 0;
    var run_len: usize = 0;
    var idx: usize = 0;

    while (idx < total_pages) {
        // Fast-skip fully allocated bytes when searching for the start of a run.
        if (run_len == 0 and (idx & 7) == 0 and bitmap[idx >> 3] == 0xFF) {
            idx += 8;
            continue;
        }
        if (!isPageUsed(idx)) {
            if (run_len == 0) run_start = idx;
            run_len += 1;
            if (run_len == count) {
                var k: usize = 0;
                while (k < count) : (k += 1) {
                    setPageUsed(run_start + k);
                }
                free_pages -= count;
                const addr = managed_start + run_start * PAGE_SIZE;
                const ptr: [*]align(PAGE_SIZE) u8 = @ptrFromInt(addr);
                @memset(ptr[0 .. count * PAGE_SIZE], 0);
                return ptr;
            }
        } else {
            run_len = 0;
        }
        idx += 1;
    }

    return null;
}

/// Allocates `count` physically contiguous, 4 KB-aligned zeroed pages.
pub fn allocPages(count: usize) ?[*]align(PAGE_SIZE) u8 {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    return allocPagesLocked(count);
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

/// Allocates an 8 KB kernel stack with a bottom canary word.
pub fn allocStack() ?KernelStack {
    const pages = allocPages(STACK_PAGES) orelse return null;
    const base = @intFromPtr(pages);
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

    // 1 MiB simulated RAM (256 pages of 4 KB).
    var fake_ram: [256 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    var kernel_size: usize = 16 * PAGE_SIZE;
    var dtb_offset: usize = 20 * PAGE_SIZE;
    var dtb_len: usize = 3 * PAGE_SIZE;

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
};

test "memmgr carves out OpenSBI, kernel, DTB, and allocates/frees pages" {
    // DTB sits near the top of RAM (pages 240..243).
    TestHal.kernel_size = 12 * PAGE_SIZE; // kernel ends at page 20
    TestHal.dtb_offset = 240 * PAGE_SIZE;
    TestHal.dtb_len = 3 * PAGE_SIZE;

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

test "memmgr handles DTB directly after kernel without overwriting DTB" {
    TestHal.kernel_size = 12 * PAGE_SIZE; // kernel ends at page 20
    TestHal.dtb_offset = 20 * PAGE_SIZE; // DTB sits right at page 20..22
    TestHal.dtb_len = 2 * PAGE_SIZE + 128; // rounds up to 3 pages (20..23)

    init();
    const s = stats();
    // Bitmap must have been placed after DTB (at page 23).
    try std.testing.expectEqual(TestHal.ramStart() + 23 * PAGE_SIZE, s.bitmap_start);
    try std.testing.expectEqual(@as(usize, 236 - 1 - 3), s.free_pages);
}

test "memmgr msgbuf pool and stack canary" {
    TestHal.kernel_size = 12 * PAGE_SIZE;
    TestHal.dtb_offset = 240 * PAGE_SIZE;
    TestHal.dtb_len = PAGE_SIZE;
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
    // Corrupt canary word and verify detection.
    @as(*volatile usize, @ptrFromInt(stk.base)).* = 0;
    try std.testing.expect(!checkStackCanary(stk.base));
    freeStack(stk.base);
}
