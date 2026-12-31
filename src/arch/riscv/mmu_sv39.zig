//! RISC-V Sv39 (RV64) 3-level MMU for User-mode TPA isolation.
//!
//! Paging is always on. Every address space has the kernel's part:
//! - `ram_start..ram_end`: RAM at its physical address (1 GiB / 2 MiB pages)
//! - `MMIO_BASE + phys`: devices (1 GiB pages), out of the way of programs
//!
//! and a program's address space also has:
//! - `0x0000_0000..0x0000_0FFF`: unmapped, so that a null pointer faults
//! - `0x0000_1000..0x0000_1FFF`: base page, read/write
//! - `0x0040_0000..0x0040_0000 + tpa_size - 1`: program area, read/write/execute.
//!   Its pages come when they are first touched (`lazy_user.zig`). It can
//!   reach up to the 1 GiB page in which RAM starts.

const csr = @import("csr.zig");
const user_mem = @import("user_mem.zig");
const lazy_user = @import("../lazy_user.zig");

pub const PAGE_SIZE: usize = 4096;
pub const SATP_MODE_SV39: u64 = @as(u64, 8) << 60;
const GIB: u64 = 0x4000_0000;
/// Kernel address of the device at physical address 0 (root entry 256).
const MMIO_BASE: usize = 0xFFFF_FFC0_0000_0000;

pub const PageAllocFn = *const fn (count: usize) ?[*]align(PAGE_SIZE) u8;
pub const PageFreeFn = *const fn (ptr: [*]align(PAGE_SIZE) u8, count: usize) void;

pub const Pte = packed struct(u64) {
    v: bool = false,
    r: bool = false,
    w: bool = false,
    x: bool = false,
    u: bool = false,
    g: bool = false,
    a: bool = false,
    d: bool = false,
    rsw: u2 = 0,
    ppn: u44 = 0,
    reserved: u10 = 0,

    pub fn nonLeaf(phys: usize) Pte {
        return .{
            .v = true,
            .ppn = @intCast(phys >> 12),
        };
    }

    pub fn leaf(phys: usize, r: bool, w: bool, x: bool, u: bool) Pte {
        return .{
            .v = true,
            .r = r,
            .w = w,
            .x = x,
            .u = u,
            .a = true,
            .d = true,
            .ppn = @intCast(phys >> 12),
        };
    }

    pub fn isLeaf(self: Pte) bool {
        return self.r or self.w or self.x;
    }

    pub fn physAddr(self: Pte) usize {
        return @as(usize, self.ppn) << 12;
    }
};

comptime {
    if (@bitSizeOf(Pte) != 64 or @sizeOf(Pte) != 8) {
        @compileError("Sv39 Pte must be 8 bytes");
    }
}

pub const UserMmu = struct {
    root: usize = 0,
    tpa_size: usize = 0,
};

const Table = [512]Pte;

var page_alloc: ?PageAllocFn = null;
var page_free: ?PageFreeFn = null;
var active_mmu: UserMmu = .{};
var kernel_root: Table align(PAGE_SIZE) = @splat(.{});
/// For the first and the last GiB of RAM, when they are not whole.
var kernel_l1: [2]Table align(PAGE_SIZE) = @splat(@splat(.{}));
/// The first root entry that is the kernel's: programs end below it.
var first_kernel_slot: usize = 0;

pub const lazy = lazy_user.LazyUser(@This(), user_mem.TPA_START);

pub fn setPageAllocator(alloc_fn: PageAllocFn, free_fn: PageFreeFn) void {
    page_alloc = alloc_fn;
    page_free = free_fn;
}

/// Maps RAM for the kernel and turns paging on. Call before any device is used.
pub fn initKernel(ram_start: u64, ram_size: u64) void {
    const two_mib: u64 = 0x20_0000;
    var addr = ram_start & ~(two_mib - 1);
    const end = (ram_start + ram_size + two_mib - 1) & ~(two_mib - 1);
    first_kernel_slot = @intCast(addr >> 30);
    var spare: usize = 0;
    while (addr < end) {
        const slot = &kernel_root[@intCast(addr >> 30)];
        if ((addr & (GIB - 1)) == 0 and end - addr >= GIB) {
            slot.* = Pte.leaf(@intCast(addr), true, true, true, false);
            addr += GIB;
            continue;
        }
        if (!slot.v) {
            slot.* = Pte.nonLeaf(@intFromPtr(&kernel_l1[spare]));
            spare += 1;
        }
        tableAt(slot.*)[@intCast((addr >> 21) & 511)] = Pte.leaf(@intCast(addr), true, true, true, false);
        addr += two_mib;
    }
    writeRoot(@intFromPtr(&kernel_root));
}

/// The kernel's address of a device register.
pub fn mmio(phys: usize) usize {
    const slot = &kernel_root[256 + (phys >> 30)];
    if (!slot.v) {
        slot.* = Pte.leaf(phys & ~@as(usize, GIB - 1), true, true, false, false);
        csr.sfenceVma();
    }
    return MMIO_BASE + phys;
}

/// The largest program area.
pub fn maxTpaSize() usize {
    return (first_kernel_slot << 30) -| user_mem.TPA_START;
}

pub fn activeTpaSize() usize {
    return active_mmu.tpa_size;
}

pub fn activeRoot() usize {
    return active_mmu.root;
}

fn writeRoot(root: usize) void {
    csr.writeSatp(@intCast(SATP_MODE_SV39 | (@as(u64, root) >> 12)));
    csr.sfenceVma();
}

pub fn switchUser(target: ?UserMmu) void {
    const next = target orelse UserMmu{};
    if (next.root == active_mmu.root) {
        active_mmu.tpa_size = next.tpa_size;
        return;
    }
    active_mmu = next;
    writeRoot(if (next.root == 0) @intFromPtr(&kernel_root) else next.root);
}

fn tableAt(entry: Pte) *align(PAGE_SIZE) Table {
    return @ptrFromInt(entry.physAddr());
}

fn nextTable(slot: *Pte) ?*align(PAGE_SIZE) Table {
    if (!slot.v) slot.* = Pte.nonLeaf(@intFromPtr(page_alloc.?(1) orelse return null));
    return tableAt(slot.*);
}

/// The entry of the page at `va`, if its tables exist.
fn findSlot(root: *Table, va: usize) ?*Pte {
    const l2 = root[(va >> 30) & 511];
    if (!l2.v) return null;
    const l1 = tableAt(l2)[(va >> 21) & 511];
    if (!l1.v) return null;
    return &tableAt(l1)[(va >> 12) & 511];
}

fn mapNewPage(root: *Table, va: usize, exec: bool) bool {
    const l1 = nextTable(&root[(va >> 30) & 511]) orelse return false;
    const l0 = nextTable(&l1[(va >> 21) & 511]) orelse return false;
    const page = page_alloc.?(1) orelse return false;
    l0[(va >> 12) & 511] = Pte.leaf(@intFromPtr(page), true, true, exec, true);
    return true;
}

pub fn pageAt(va: usize) ?[*]u8 {
    if (active_mmu.root == 0) return null;
    const slot = findSlot(@ptrFromInt(active_mmu.root), va) orelse return null;
    return if (slot.v) @ptrFromInt(slot.physAddr()) else null;
}

pub fn mapFresh(va: usize) bool {
    if (active_mmu.root == 0) return false;
    if (!mapNewPage(@ptrFromInt(active_mmu.root), va, true)) return false;
    csr.sfenceVmaPage(va); // the CPU may remember that there was no page
    return true;
}

/// Frees what the program has: its pages and the tables above them.
fn freeRoot(root: *align(PAGE_SIZE) Table) void {
    const free_fn = page_free.?;
    for (root[0..first_kernel_slot]) |l2| {
        if (!l2.v) continue;
        for (tableAt(l2)) |l1| {
            if (!l1.v) continue;
            for (tableAt(l1)) |page| {
                if (page.v) free_fn(@ptrCast(tableAt(page)), 1);
            }
            free_fn(@ptrCast(tableAt(l1)), 1);
        }
        free_fn(@ptrCast(tableAt(l2)), 1);
    }
    free_fn(@ptrCast(root), 1);
}

pub fn createUser(tpa_size: usize) !UserMmu {
    if (page_alloc == null or page_free == null) return error.NoPageAllocator;
    if (tpa_size == 0 or (tpa_size & (PAGE_SIZE - 1)) != 0 or tpa_size > maxTpaSize()) return error.InvalidTpaSize;

    const root: *align(PAGE_SIZE) Table = @ptrCast(page_alloc.?(1) orelse return error.OutOfMemory);
    root.* = kernel_root;
    errdefer freeRoot(root);
    if (!mapNewPage(root, user_mem.BASE_PAGE_START, false)) return error.OutOfMemory;

    const ummu: UserMmu = .{ .root = @intFromPtr(root), .tpa_size = tpa_size };
    switchUser(ummu);
    return ummu;
}

pub fn destroyUser(ummu: *UserMmu) void {
    if (ummu.root == 0) return;

    const root = ummu.root;
    ummu.* = .{};

    // Leave the address space before its pages are given back.
    if (active_mmu.root == root) switchUser(null);
    lazy.forget(root);
    freeRoot(@ptrFromInt(root));
}
