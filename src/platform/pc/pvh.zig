//! PVH boot information (Xen `hvm_start_info`): the PC's memory map.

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

/// Returns the end of the RAM region that holds `kernel_phys`.
/// `koff` is the kernel virtual address of physical address 0.
pub fn ramEndAbove(info_phys: usize, kernel_phys: usize, koff: usize) Error!u64 {
    const info: *const StartInfo = @ptrFromInt(info_phys + koff);
    if (info.magic != MAGIC) return error.BadMagic;
    if (info.version < 1 or info.memmap_entries == 0) return error.NoMemoryMap;
    const map: [*]const MemmapEntry = @ptrFromInt(@as(usize, @intCast(info.memmap_paddr)) + koff);
    for (map[0..info.memmap_entries]) |e| {
        if (e.type == TYPE_RAM and e.addr <= kernel_phys and e.addr + e.size > kernel_phys) {
            return e.addr + e.size;
        }
    }
    return error.NoRam;
}
