//! x86-64 4-level paging for the user address space.
//!
//! The kernel's part is in every address space: its image and the PCI window in
//! PML4 entry 511 (see boot.S), all RAM from `RAM_BASE` in entry 256, and
//! devices above 4 GiB in entry 257. A program's own tables hold only its pages:
//! - `0x0000_1000..0x0000_1FFF`: base page, read/write, not executable
//! - `0x0040_0000..0x0040_0000 + tpa_size - 1`: program area, read/write/execute.
//!   Its pages come when they are first touched (`lazy_user.zig`)
//! Everything else in the low half, address 0 included, is unmapped.

const cpu = @import("cpu.zig");
const user_mem = @import("user_mem.zig");
const lazy_user = @import("../lazy_user.zig");

pub const PAGE_SIZE: usize = 4096;
/// Kernel virtual address of physical address 0, for the kernel's image.
pub const KERNEL_OFFSET: usize = 0xFFFF_FFFF_8000_0000;
/// What boot.S maps at `KERNEL_OFFSET`.
pub const BOOT_RAM: usize = 0x4000_0000;
/// Kernel virtual address of physical address 0, for all RAM (not executable).
pub const RAM_BASE: usize = 0xFFFF_8000_0000_0000;
/// One PDPT below PML4 entry 256.
pub const MAX_RAM: usize = 512 << 30;
/// 64 GiB, which is what `TPAMB` can say. The addresses would allow 128 TiB.
const MAX_TPA: usize = 0xFFFF << 20;
/// Kernel virtual address of the uncached window on physical 3..4 GiB.
pub const MMIO_WINDOW: usize = 0xFFFF_FFFF_C000_0000;
pub const MMIO_PHYS_BASE: usize = 0xC000_0000;
/// Kernel virtual address of the uncached 2 MiB pages of `mapDevice`.
const DEVICE_BASE: usize = 0xFFFF_8080_0000_0000;
const TWO_MIB: usize = 0x20_0000;

const P: u64 = 1 << 0;
const W: u64 = 1 << 1;
const U: u64 = 1 << 2;
const PWT: u64 = 1 << 3;
const PCD: u64 = 1 << 4;
const PS: u64 = 1 << 7;
const NX: u64 = 1 << 63;
/// Set by the CPU when it uses a page.
const ACCESSED_DIRTY: u64 = 3 << 5;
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

pub const lazy = lazy_user.LazyUser(@This(), user_mem.TPA_START);

pub const PhysRange = struct { start: usize, end: usize };

/// Bytes of page tables that `mapRam` needs for RAM up to `ram_end`.
pub fn ramTablesSize(ram_end: usize) usize {
    return (1 + (ram_end + (1 << 30) - 1 >> 30)) * PAGE_SIZE;
}

/// Maps all RAM from `RAM_BASE`, with 2 MiB pages. The tables go to the
/// physical address `tables`, which must be below `BOOT_RAM`.
pub fn mapRam(ranges: []const PhysRange, ram_end: usize, tables: usize) error{NoRoom}!void {
    const size = ramTablesSize(ram_end);
    if (tables + size > BOOT_RAM) return error.NoRoom;
    const mem: [*]Table = @ptrFromInt(KERNEL_OFFSET + tables);
    @memset(mem[0 .. size / PAGE_SIZE], @splat(0));
    const pdpt = &mem[0];
    for (1..size / PAGE_SIZE) |i| pdpt[i - 1] = (tables + i * PAGE_SIZE) | P | W;
    for (ranges) |r| {
        var addr = r.start & ~(TWO_MIB - 1);
        while (addr < r.end) : (addr += TWO_MIB) {
            mem[1 + (addr >> 30)][(addr >> 21) & 511] = addr | P | W | PS | NX;
        }
    }
    kernel_pml4[256] = tables | P | W;
}

/// Before the first `mapDevice`, so that they are in every program's tables.
pub fn initDevices() void {
    device_pdpt[0] = virtToPhys(@intFromPtr(&device_pd)) | P | W;
    kernel_pml4[257] = virtToPhys(@intFromPtr(&device_pdpt)) | P | W;
}

var device_pdpt: Table align(PAGE_SIZE) = @splat(0);
var device_pd: Table align(PAGE_SIZE) = @splat(0);
var device_pages: usize = 0;

/// The memory of a picture: writes are collected, which is many times faster.
/// `PWT` alone stands for that from now on; nothing else here uses it.
pub fn mapPicture(phys: u64, len: u32) ?usize {
    const MSR_PAT = 0x277;
    const COLLECT: u64 = 1;
    cpu.writeMsr(MSR_PAT, cpu.readMsr(MSR_PAT) & ~@as(u64, 0xFF00) | COLLECT << 8);
    return mapBig(phys, len, PWT);
}

/// Kernel address of the registers of a device at any physical address: with
/// much RAM, the firmware puts PCI devices far above 4 GiB, and with little RAM
/// below 3 GiB. Null if the address is not possible or the window is full.
pub fn mapDevice(phys: u64, len: u32) ?usize {
    if (phys >= MMIO_PHYS_BASE and phys + len <= 0x1_0000_0000) {
        return MMIO_WINDOW + (@as(usize, @intCast(phys)) - MMIO_PHYS_BASE);
    }
    return mapBig(phys, len, PWT | PCD);
}

fn mapBig(phys: u64, len: u32, cache: u64) ?usize {
    if (phys < 0x10_0000 or len == 0 or phys > ADDR_MASK - len) return null;
    const first = phys & ~@as(u64, TWO_MIB - 1);
    const count: usize = @intCast((phys + len - 1 - first) / TWO_MIB + 1);
    const flags = P | W | cache | PS | NX;
    // The register blocks of one device are usually in one page.
    const slot = if (device_pages > 0 and count == 1 and device_pd[device_pages - 1] & ~ACCESSED_DIRTY == first | flags)
        device_pages - 1
    else blk: {
        if (count > device_pd.len - device_pages) return null;
        for (0..count) |i| device_pd[device_pages + i] = (first + i * TWO_MIB) | flags;
        device_pages += count;
        break :blk device_pages - count;
    };
    return DEVICE_BASE + slot * TWO_MIB + @as(usize, @intCast(phys - first));
}

/// The largest program area.
pub fn maxTpaSize() usize {
    return MAX_TPA;
}

pub fn activeRoot() usize {
    return active_mmu.root;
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
    return if (virt >= KERNEL_OFFSET) virt - KERNEL_OFFSET else virt - RAM_BASE;
}

fn tableAt(entry: u64) *align(PAGE_SIZE) Table {
    return @ptrFromInt(@as(usize, @intCast(entry & ADDR_MASK)) + RAM_BASE);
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

/// The entry of the page at `va`, if its tables exist.
fn findSlot(root: *Table, va: usize) ?*u64 {
    var table = root;
    for ([_]u6{ 39, 30, 21 }) |shift| {
        const entry = table[(va >> shift) & 511];
        if ((entry & P) == 0) return null;
        table = tableAt(entry);
    }
    return &table[(va >> 12) & 511];
}

pub fn pageAt(va: usize) ?[*]u8 {
    if (active_mmu.root == 0) return null;
    const slot = findSlot(@ptrFromInt(active_mmu.root), va) orelse return null;
    return if ((slot.* & P) != 0) @ptrCast(tableAt(slot.*)) else null;
}

pub fn mapFresh(va: usize) bool {
    if (active_mmu.root == 0) return false;
    mapNewPage(@ptrFromInt(active_mmu.root), va, 0) catch return false;
    return true;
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
    root[256] = 0; // the kernel's tables are shared: never free them
    root[257] = 0;
    root[511] = 0;
    freeTree(root, 4);
}

pub fn createUser(tpa_size: usize) !UserMmu {
    if (page_alloc == null or page_free == null) return error.NoPageAllocator;
    if (tpa_size == 0 or (tpa_size & (PAGE_SIZE - 1)) != 0 or tpa_size > MAX_TPA) return error.InvalidTpaSize;

    const root = tableAt(try allocZeroed());
    errdefer freeRoot(root);
    root[256] = kernel_pml4[256];
    root[257] = kernel_pml4[257];
    root[511] = kernel_pml4[511];

    try mapNewPage(root, user_mem.BASE_PAGE_START, NX);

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
    lazy.forget(root_addr);
    freeRoot(@ptrFromInt(root_addr));
}
