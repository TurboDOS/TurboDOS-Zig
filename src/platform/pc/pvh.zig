//! PVH boot information (Xen `hvm_start_info`): the PC's memory map.

const PhysRange = @import("../../arch/x86_64/mmu.zig").PhysRange;

const MAGIC: u32 = 0x336E_C578;
const TYPE_RAM: u32 = 1;

const StartInfo = extern struct {
    magic: u32,
    version: u32,
    flags: u32,
    nr_modules: u32,
    modlist_paddr: u64,
    cmdline_paddr: u64,
    rsdp_paddr: u64,
    memmap_paddr: u64,
    memmap_entries: u32,
    reserved: u32,
};

const MemmapEntry = extern struct {
    addr: u64,
    size: u64,
    type: u32,
    reserved: u32,
};

pub const Error = error{ BadMagic, NoMemoryMap, NoRam };

/// Copies the RAM regions to `out`, sorted by address and cut to whole pages
/// in `min..max`. `koff` is the kernel virtual address of physical address 0.
pub fn ramRanges(info_phys: usize, koff: usize, min: usize, max: usize, out: []PhysRange) Error![]PhysRange {
    const info: *const StartInfo = @ptrFromInt(info_phys + koff);
    if (info.magic != MAGIC) return error.BadMagic;
    if (info.version < 1 or info.memmap_entries == 0) return error.NoMemoryMap;
    const map: [*]const MemmapEntry = @ptrFromInt(@as(usize, @intCast(info.memmap_paddr)) + koff);
    var n: usize = 0;
    for (map[0..info.memmap_entries]) |e| {
        if (e.type != TYPE_RAM) continue;
        const start: usize = @intCast(@max(e.addr +| 4095 & ~@as(u64, 4095), min));
        const end: usize = @intCast(@min(e.addr +| e.size & ~@as(u64, 4095), max));
        if (end <= start or n == out.len) continue;
        var i = n;
        while (i > 0 and out[i - 1].start > start) : (i -= 1) out[i] = out[i - 1];
        out[i] = .{ .start = start, .end = end };
        n += 1;
    }
    if (n == 0) return error.NoRam;
    return out[0..n];
}
