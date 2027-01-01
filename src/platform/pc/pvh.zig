//! PVH boot information (Xen `hvm_start_info`): the PC's memory map, and what
//! our own UEFI loader adds to it.

const efi_info = @import("efi_info.zig");

pub const MAGIC: u32 = 0x336E_C578;
pub const TYPE_RAM: u32 = 1;

pub const StartInfo = extern struct {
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

pub const Module = extern struct {
    paddr: u64,
    size: u64,
    cmdline_paddr: u64,
    reserved: u64,
};

/// In `Module.reserved`: the module is the boot sector of the volume that the system
/// was read from. Both of our loaders pass it. Also in stickboot.S.
pub const BOOT_SECTOR: u64 = 0x4B53_4453_5953; // "SYSDSK"

pub const MemmapEntry = extern struct {
    addr: u64,
    size: u64,
    type: u32,
    reserved: u32,
};

pub const Error = error{ BadMagic, NoMemoryMap, NoRam };

/// Copies the RAM regions to `out`, sorted by address and cut to whole pages
/// in `min..max`. `koff` is the kernel virtual address of physical address 0.
pub fn ramRanges(comptime PhysRange: type, info_phys: usize, koff: usize, min: usize, max: usize, out: []PhysRange) Error![]PhysRange {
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

/// The boot sector of the volume that OSMASTER.SYS came from, if the loader has passed
/// it. `seen` as for `efiInfo`.
pub fn bootSector(info_phys: usize, koff: usize, seen: usize) ?*const [512]u8 {
    const info: *const StartInfo = @ptrFromInt(info_phys + koff);
    if (info.magic != MAGIC or info.nr_modules == 0 or info.nr_modules > 16) return null;
    if (info.modlist_paddr > seen - 16 * @sizeOf(Module) or info.modlist_paddr % 8 != 0) return null;
    const modules: [*]const Module = @ptrFromInt(@as(usize, @intCast(info.modlist_paddr)) + koff);
    for (modules[0..info.nr_modules]) |m| {
        if (m.reserved != BOOT_SECTOR or m.size != 512 or m.paddr > seen - 512) continue;
        return @ptrFromInt(@as(usize, @intCast(m.paddr)) + koff);
    }
    return null;
}

/// What `uefiboot.zig` has added, or null: QEMU or a BIOS has started the kernel.
/// `seen` is how much memory can be read at `koff`.
pub fn efiInfo(info_phys: usize, koff: usize, seen: usize) ?efi_info.EfiInfo {
    const info: *const StartInfo = @ptrFromInt(info_phys + koff);
    if (info.magic != MAGIC or info.nr_modules == 0 or info.modlist_paddr > seen - @sizeOf(Module)) return null;
    const module: *const Module = @ptrFromInt(@as(usize, @intCast(info.modlist_paddr)) + koff);
    if (module.size != @sizeOf(efi_info.EfiInfo) or module.paddr > seen - module.size or module.paddr % 8 != 0) return null;
    const found: *const efi_info.EfiInfo = @ptrFromInt(@as(usize, @intCast(module.paddr)) + koff);
    return if (found.isValid()) found.* else null;
}
