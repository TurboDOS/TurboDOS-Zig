//! x86-64 4-level paging for the user address space.
//!
//! The kernel lives in PML4 entry 511 (see boot.S) in every address space, so
//! a program's tables hold only its own pages:
//! - `0x0000_1000..0x0000_1FFF`: base page, read/write, not executable
//! - `0x0040_0000..0x0040_0000 + tpa_size - 1`: program area, read/write/execute
//! Everything else in the low half, address 0 included, is unmapped.

const cpu = @import("cpu.zig");
const user_mem = @import("user_mem.zig");

pub const PAGE_SIZE: usize = 4096;
/// Kernel virtual address of physical address 0.
pub const KERNEL_OFFSET: usize = 0xFFFF_FFFF_8000_0000;
/// RAM that the kernel map in boot.S covers.
pub const MAX_RAM: usize = 0x4000_0000;
/// Kernel virtual address of the uncached window on physical 3..4 GiB.
pub const MMIO_WINDOW: usize = 0xFFFF_FFFF_C000_0000;
pub const MMIO_PHYS_BASE: usize = 0xC000_0000;

const P: u64 = 1 << 0;
const W: u64 = 1 << 1;
const U: u64 = 1 << 2;
const NX: u64 = 1 << 63;
const ADDR_MASK: u64 = 0x000F_FFFF_FFFF_F000;

const Table = [512]u64;
pub const PageAllocFn = *const fn (count: usize) ?[*]align(PAGE_SIZE) u8;
pub const PageFreeFn = *const fn (ptr: [*]align(PAGE_SIZE) u8, count: usize) void;

extern var kernel_pml4: Table;

pub const UserMmu = struct {
    root: usize = 0,
    tpa_size: usize = 0,
};

var page_alloc: ?PageAllocFn = null;
var page_free: ?PageFreeFn = null;
var active_mmu: UserMmu = .{};

pub fn setPageAllocator(alloc_fn: PageAllocFn, free_fn: PageFreeFn) void {
    page_alloc = alloc_fn;
    page_free = free_fn;
}

pub fn activeTpaSize() usize {
    return active_mmu.tpa_size;
}

pub fn switchUser(target: ?UserMmu) void {
    const next = target orelse UserMmu{};
    if (next.root == active_mmu.root) {
        active_mmu.tpa_size = next.tpa_size;
        return;
    }

    active_mmu = next;
    if (next.root == 0) {
        cpu.writeCr3(virtToPhys(@intFromPtr(&kernel_pml4)));
    } else {
        cpu.writeCr3(virtToPhys(next.root));
    }
}

pub fn virtToPhys(virt: usize) usize {
    return virt - KERNEL_OFFSET;
}

fn tableAt(entry: u64) *align(PAGE_SIZE) Table {
    return @ptrFromInt(@as(usize, @intCast(entry & ADDR_MASK)) + KERNEL_OFFSET);
}

fn allocZeroed() !u64 {
    const p = page_alloc.?(1) orelse return error.OutOfMemory;
    @memset(p[0..PAGE_SIZE], 0);
    return virtToPhys(@intFromPtr(p));
}

fn nextTable(slot: *u64) !*align(PAGE_SIZE) Table {
    if ((slot.* & P) == 0) slot.* = (try allocZeroed()) | P | W | U;
    return tableAt(slot.*);
}

fn mapNewPage(root: *Table, va: usize, flags: u64) !void {
    const pdpt = try nextTable(&root[(va >> 39) & 511]);
    const pd = try nextTable(&pdpt[(va >> 30) & 511]);
    const pt = try nextTable(&pd[(va >> 21) & 511]);
    pt[(va >> 12) & 511] = (try allocZeroed()) | P | W | U | flags;
}

/// Frees a table and all below it. `level` 1 is a page table, whose entries
/// are the program's pages.
fn freeTree(table: *align(PAGE_SIZE) Table, level: usize) void {
    for (table) |entry| {
        if ((entry & P) == 0) continue;
        if (level == 1) {
            page_free.?(@ptrCast(tableAt(entry)), 1);
        } else {
            freeTree(tableAt(entry), level - 1);
        }
    }
    page_free.?(@ptrCast(table), 1);
}

fn freeRoot(root: *align(PAGE_SIZE) Table) void {
    root[511] = 0; // the kernel's tables are shared: never free them
    freeTree(root, 4);
}

pub fn createUser(tpa_size: usize) !UserMmu {
    if (page_alloc == null or page_free == null) return error.NoPageAllocator;
    if (tpa_size == 0 or (tpa_size & (PAGE_SIZE - 1)) != 0) return error.InvalidTpaSize;

    const root = tableAt(try allocZeroed());
    errdefer freeRoot(root);
    root[511] = kernel_pml4[511];

    try mapNewPage(root, user_mem.BASE_PAGE_START, NX);
    var off: usize = 0;
    while (off < tpa_size) : (off += PAGE_SIZE) {
        try mapNewPage(root, user_mem.TPA_START + off, 0);
    }

    const ummu: UserMmu = .{ .root = @intFromPtr(root), .tpa_size = tpa_size };
    switchUser(ummu);
    return ummu;
}

pub fn destroyUser(ummu: *UserMmu) void {
    if (ummu.root == 0) return;

    const root_addr = ummu.root;
    ummu.* = .{};

    // Leave the address space before its pages are given back.
    if (active_mmu.root == root_addr) {
        switchUser(null);
    }
    freeRoot(@ptrFromInt(root_addr));
}
