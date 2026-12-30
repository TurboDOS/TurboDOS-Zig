//! RISC-V Sv39 (RV64) 3-level MMU for User-mode TPA isolation.
//!
//! Address space layout:
//! - `0x0000_0000..0x0000_0FFF`: UNMAPPED NULL guard (inside Slot 0 4 KB leaf PT)
//! - `0x0000_1000..0x0000_1FFF`: User R/W Base Page (`V|R|W|U|A|D`)
//! - `0x0040_0000..0x0040_0000 + tpa_size - 1`: User R/W/X TPA (`V|R|W|X|U|A|D`)
//! - `0x0C00_0000..0x103F_FFFF`: Kernel identity-mapped MMIO (PLIC, UART, virtio)
//! - `ram_start..ram_end`: Kernel identity-mapped RAM (1 GiB / 2 MiB megapages)

const csr = @import("csr.zig");
const user_mem = @import("user_mem.zig");

pub const PAGE_SIZE: usize = 4096;
pub const SATP_MODE_SV39: u64 = @as(u64, 8) << 60;
const MAX_MMIO_END: usize = 0x0C00_0000;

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
        csr.writeSatp(0);
    } else {
        const satp_val: usize = @intCast(SATP_MODE_SV39 | (@as(u64, next.root) >> 12));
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

    // Free user tables and user data pages inside slot 0 (0x0000_0000..0x3FFF_FFFF).
    if (root[0].v and !root[0].isLeaf()) {
        const l1_low: [*]align(PAGE_SIZE) Pte = @ptrFromInt(root[0].physAddr());
        const user_l1_end: usize = MAX_MMIO_END >> 21; // 96 (0x0C00_0000)
        for (0..user_l1_end) |vpn1| {
            if (l1_low[vpn1].v and !l1_low[vpn1].isLeaf()) {
                const l0: [*]align(PAGE_SIZE) Pte = @ptrFromInt(l1_low[vpn1].physAddr());
                for (0..512) |vpn0| {
                    if (l0[vpn0].v and l0[vpn0].isLeaf() and l0[vpn0].u) {
                        freeTablePage(free_fn, l0[vpn0].physAddr());
                    }
                }
                freeTablePage(free_fn, l1_low[vpn1].physAddr());
            }
        }
        freeTablePage(free_fn, root[0].physAddr());
    }

    // Free any L1 page tables created for kernel RAM regions (>= 1 GiB slot 1).
    for (1..512) |vpn2| {
        if (root[vpn2].v and !root[vpn2].isLeaf()) {
            freeTablePage(free_fn, root[vpn2].physAddr());
        }
    }

    freeTablePage(free_fn, root_phys);
}

fn mapMmio2M(l1_low: [*]align(PAGE_SIZE) Pte, addr: usize) void {
    if (addr >= MAX_MMIO_END and addr < 0x4000_0000) {
        const vpn1 = (addr >> 21) & 0x1FF;
        const aligned = addr & ~@as(usize, 0x1F_FFFF);
        l1_low[vpn1] = Pte.leaf(aligned, true, true, false, false);
    }
}

pub fn createUser(
    tpa_size: usize,
    ram_start: usize,
    ram_size: usize,
    uart_base: usize,
    plic_base: usize,
) !UserMmu {
    const alloc_fn = page_alloc orelse return error.NoPageAllocator;
    const free_fn = page_free orelse return error.NoPageAllocator;

    if (tpa_size == 0 or (tpa_size & (PAGE_SIZE - 1)) != 0) return error.InvalidTpaSize;
    if (user_mem.TPA_START + tpa_size > MAX_MMIO_END) return error.InvalidTpaSize;

    const root = allocTablePage(alloc_fn) orelse return error.OutOfMemory;
    const root_phys = @intFromPtr(root);
    errdefer teardownTree(root_phys, free_fn);

    const l1_low = allocTablePage(alloc_fn) orelse return error.OutOfMemory;
    root[0] = Pte.nonLeaf(@intFromPtr(l1_low));

    // Slot 0 (0x0000_0000..0x001F_FFFF): 4 KB leaf page table.
    // Entry 0 (0x0000_0000) stays UNMAPPED (NULL guard).
    // Entry 1 (0x0000_1000) maps the User R/W Base Page.
    const l0_slot0 = allocTablePage(alloc_fn) orelse return error.OutOfMemory;
    l1_low[0] = Pte.nonLeaf(@intFromPtr(l0_slot0));
    const base_page = alloc_fn(1) orelse return error.OutOfMemory;
    l0_slot0[1] = Pte.leaf(@intFromPtr(base_page), true, true, false, true);

    // User TPA: 0x0040_0000 .. 0x0040_0000 + tpa_size - 1 (User R/W/X).
    const tpa_pages = tpa_size / PAGE_SIZE;
    const contig_tpa = alloc_fn(tpa_pages);

    for (0..tpa_pages) |i| {
        const va = user_mem.TPA_START + i * PAGE_SIZE;
        const vpn1 = (va >> 21) & 0x1FF;
        const vpn0 = (va >> 12) & 0x1FF;

        if (!l1_low[vpn1].v) {
            const l0_tpa = allocTablePage(alloc_fn) orelse {
                if (contig_tpa) |blk| {
                    // Free any unmapped tail pages from contiguous block before teardown.
                    free_fn(@ptrFromInt(@intFromPtr(blk) + i * PAGE_SIZE), tpa_pages - i);
                }
                return error.OutOfMemory;
            };
            l1_low[vpn1] = Pte.nonLeaf(@intFromPtr(l0_tpa));
        }

        const l0: [*]align(PAGE_SIZE) Pte = @ptrFromInt(l1_low[vpn1].physAddr());
        const page_phys: usize = if (contig_tpa) |blk|
            @intFromPtr(blk) + i * PAGE_SIZE
        else blk2: {
            const p = alloc_fn(1) orelse return error.OutOfMemory;
            break :blk2 @intFromPtr(p);
        };
        l0[vpn0] = Pte.leaf(page_phys, true, true, true, true);
    }

    // Kernel MMIO identity map (Supervisor-only, NO U bit):
    // Cover PLIC (0x0C00_0000..0x0FFF_FFFF) and UART/virtio (0x1000_0000..0x103F_FFFF).
    var mmio_addr: usize = 0x0C00_0000;
    while (mmio_addr < 0x1040_0000) : (mmio_addr += 0x20_0000) {
        mapMmio2M(l1_low, mmio_addr);
    }
    mapMmio2M(l1_low, plic_base);
    mapMmio2M(l1_low, uart_base);

    // Kernel RAM identity map (Supervisor-only, NO U bit, V|R|W|X|A|D).
    const ram_end = ((@as(u64, ram_start) + @as(u64, ram_size)) + 0x1F_FFFF) & ~@as(u64, 0x1F_FFFF);
    var addr: u64 = @as(u64, ram_start) & ~@as(u64, 0x1F_FFFF);
    while (addr < ram_end) {
        const vpn2: usize = @intCast((addr >> 30) & 0x1FF);
        if ((addr & 0x3FFF_FFFF) == 0 and addr + 0x4000_0000 <= ram_end) {
            root[vpn2] = Pte.leaf(@intCast(addr), true, true, true, false);
            addr += 0x4000_0000;
        } else {
            if (!root[vpn2].v) {
                const l1_ram = allocTablePage(alloc_fn) orelse return error.OutOfMemory;
                root[vpn2] = Pte.nonLeaf(@intFromPtr(l1_ram));
            }
            const l1: [*]align(PAGE_SIZE) Pte = @ptrFromInt(root[vpn2].physAddr());
            const vpn1: usize = @intCast((addr >> 21) & 0x1FF);
            l1[vpn1] = Pte.leaf(@intCast(addr), true, true, true, false);
            addr += 0x20_0000;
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

    if (page_free) |free_fn| {
        teardownTree(root_phys, free_fn);
    }
}
