//! RISC-V Sv32 (RV32) 2-level MMU for User-mode TPA isolation.
//!
//! Address space layout:
//! - `0x0000_0000..0x0000_0FFF`: UNMAPPED NULL guard (inside Slot 0 4 KB leaf PT)
//! - `0x0000_1000..0x0000_1FFF`: User R/W Base Page (`V|R|W|U|A|D`)
//! - `0x0040_0000..0x0040_0000 + tpa_size - 1`: User R/W/X TPA (`V|R|W|X|U|A|D`).
//!   Its pages come when they are first touched (`lazy_user.zig`)
//! - `0x0C00_0000..0x103F_FFFF`: Kernel identity-mapped MMIO (PLIC, UART, virtio)
//! - `ram_start..ram_end`: Kernel identity-mapped RAM (4 MiB megapages)

const csr = @import("csr.zig");
const user_mem = @import("user_mem.zig");
const lazy_user = @import("../lazy_user.zig");

pub const PAGE_SIZE: usize = 4096;
pub const SATP_MODE_SV32: u32 = @as(u32, 1) << 31;
const MAX_MMIO_END: usize = 0x0C00_0000;

pub const PageAllocFn = *const fn (count: usize) ?[*]align(PAGE_SIZE) u8;
pub const PageFreeFn = *const fn (ptr: [*]align(PAGE_SIZE) u8, count: usize) void;

pub const Pte = packed struct(u32) {
    v: bool = false,
    r: bool = false,
    w: bool = false,
    x: bool = false,
    u: bool = false,
    g: bool = false,
    a: bool = false,
    d: bool = false,
    rsw: u2 = 0,
    ppn: u22 = 0,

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

    pub fn leafMegapage(vpn1: usize, r: bool, w: bool, x: bool, u: bool) Pte {
        return .{
            .v = true,
            .r = r,
            .w = w,
            .x = x,
            .u = u,
            .a = true,
            .d = true,
            .ppn = @intCast(vpn1 << 10),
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
    if (@bitSizeOf(Pte) != 32 or @sizeOf(Pte) != 4) {
        @compileError("Sv32 Pte must be 4 bytes");
    }
}

pub const UserMmu = struct {
    root: usize = 0,
    tpa_size: usize = 0,
};

var page_alloc: ?PageAllocFn = null;
var page_free: ?PageFreeFn = null;
var active_mmu: UserMmu = .{};
/// Kernel RAM and devices, for the tables of each program.
var ram_start: u64 = 0;
var ram_end: u64 = 0;
var device_slots: [4]usize = @splat(0);
var device_slot_count: usize = 0;

pub const lazy = lazy_user.LazyUser(@This(), user_mem.TPA_START);

pub fn setPageAllocator(alloc_fn: PageAllocFn, free_fn: PageFreeFn) void {
    page_alloc = alloc_fn;
    page_free = free_fn;
}

/// Notes where RAM is. The kernel runs without paging outside of programs.
pub fn initKernel(start: u64, size: u64) void {
    ram_start = start;
    // Use u64 bounds so 2 GiB RV32 RAM (0x8000_0000..0x1_0000_0000) never wraps.
    ram_end = @min(start + size, 0x1_0000_0000);
}

/// The kernel's address of a device register: the physical one.
pub fn mmio(phys: usize) usize {
    const slot = phys >> 22;
    for (device_slots[0..device_slot_count]) |s| if (s == slot) return phys;
    if (phys >= MAX_MMIO_END and device_slot_count < device_slots.len) {
        device_slots[device_slot_count] = slot;
        device_slot_count += 1;
    }
    return phys;
}

/// The largest program area: up to the devices.
pub fn maxTpaSize() usize {
    return MAX_MMIO_END - user_mem.TPA_START;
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
        csr.writeSatp(0);
    } else {
        const satp_val: usize = @intCast(SATP_MODE_SV32 | (@as(u32, next.root) >> 12));
        csr.writeSatp(satp_val);
    }
    csr.sfenceVma();
}

fn allocTablePage(alloc_fn: PageAllocFn) ?[*]align(PAGE_SIZE) Pte {
    const p = alloc_fn(1) orelse return null;
    return @ptrCast(p);
}

fn freeTablePage(free_fn: PageFreeFn, phys: usize) void {
    free_fn(@ptrFromInt(phys), 1);
}

fn teardownTree(root_phys: usize, free_fn: PageFreeFn) void {
    const root: [*]align(PAGE_SIZE) Pte = @ptrFromInt(root_phys);
    const user_l1_end: usize = MAX_MMIO_END >> 22; // 48 (0x0C00_0000)

    for (0..user_l1_end) |vpn1| {
        if (root[vpn1].v and !root[vpn1].isLeaf()) {
            const l0: [*]align(PAGE_SIZE) Pte = @ptrFromInt(root[vpn1].physAddr());
            for (0..1024) |vpn0| {
                if (l0[vpn0].v and l0[vpn0].isLeaf() and l0[vpn0].u) {
                    freeTablePage(free_fn, l0[vpn0].physAddr());
                }
            }
            freeTablePage(free_fn, root[vpn1].physAddr());
        }
    }

    freeTablePage(free_fn, root_phys);
}

/// The entry of the page at `va`, if its table exists.
fn findSlot(root_phys: usize, va: usize) ?*Pte {
    const root: [*]align(PAGE_SIZE) Pte = @ptrFromInt(root_phys);
    const l1 = root[va >> 22];
    if (!l1.v) return null;
    const l0: [*]align(PAGE_SIZE) Pte = @ptrFromInt(l1.physAddr());
    return &l0[(va >> 12) & 0x3FF];
}

fn mapNewPage(root_phys: usize, va: usize, exec: bool) bool {
    const alloc_fn = page_alloc.?;
    const root: [*]align(PAGE_SIZE) Pte = @ptrFromInt(root_phys);
    if (!root[va >> 22].v) {
        root[va >> 22] = Pte.nonLeaf(@intFromPtr(allocTablePage(alloc_fn) orelse return false));
    }
    const page = alloc_fn(1) orelse return false;
    findSlot(root_phys, va).?.* = Pte.leaf(@intFromPtr(page), true, true, exec, true);
    return true;
}

pub fn pageAt(va: usize) ?[*]u8 {
    if (active_mmu.root == 0) return null;
    const slot = findSlot(active_mmu.root, va) orelse return null;
    return if (slot.v) @ptrFromInt(slot.physAddr()) else null;
}

pub fn mapFresh(va: usize) bool {
    if (active_mmu.root == 0) return false;
    if (!mapNewPage(active_mmu.root, va, true)) return false;
    csr.sfenceVmaPage(va); // the CPU may remember that there was no page
    return true;
}

pub fn createUser(tpa_size: usize) !UserMmu {
    const alloc_fn = page_alloc orelse return error.NoPageAllocator;
    const free_fn = page_free orelse return error.NoPageAllocator;

    if (tpa_size == 0 or (tpa_size & (PAGE_SIZE - 1)) != 0 or tpa_size > maxTpaSize()) return error.InvalidTpaSize;

    const root = allocTablePage(alloc_fn) orelse return error.OutOfMemory;
    const root_phys = @intFromPtr(root);
    errdefer teardownTree(root_phys, free_fn);

    // The first page stays unmapped (null pointers), the second is the base page.
    if (!mapNewPage(root_phys, user_mem.BASE_PAGE_START, false)) return error.OutOfMemory;

    // Kernel MMIO identity map (Supervisor-only, NO U bit):
    // Cover PLIC (0x0C00_0000..0x0FFF_FFFF) and UART/virtio (0x1000_0000..0x103F_FFFF).
    for (MAX_MMIO_END >> 22..(0x1000_0000 >> 22) + 1) |vpn1| {
        root[vpn1] = Pte.leafMegapage(vpn1, true, true, false, false);
    }
    for (device_slots[0..device_slot_count]) |vpn1| {
        root[vpn1] = Pte.leafMegapage(vpn1, true, true, false, false);
    }

    // Kernel RAM identity map (Supervisor-only, NO U bit, V|R|W|X|A|D).
    if (ram_end > ram_start) {
        var vpn1: usize = @intCast(ram_start >> 22);
        const last_vpn1: usize = @intCast((ram_end - 1) >> 22);
        while (vpn1 <= last_vpn1) : (vpn1 += 1) {
            root[vpn1] = Pte.leafMegapage(vpn1, true, true, true, false);
        }
    }

    const ummu: UserMmu = .{ .root = root_phys, .tpa_size = tpa_size };
    switchUser(ummu);
    return ummu;
}

pub fn destroyUser(ummu: *UserMmu) void {
    if (ummu.root == 0) return;

    const root_phys = ummu.root;
    ummu.* = .{};

    // Exact teardown sequence: unmap user area -> sfence.vma -> free physical pages.
    if (active_mmu.root == root_phys) {
        switchUser(null);
    }
    lazy.forget(root_phys);

    if (page_free) |free_fn| {
        teardownTree(root_phys, free_fn);
    }
}
