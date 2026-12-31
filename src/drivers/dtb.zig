//! Minimal Flattened Device Tree (FDT / DTB) parser.
//!
//! Extracts RAM range, UART0 MMIO base and IRQ (`ns16550a`), PLIC base,
//! `timebase-frequency`, and DTB `totalsize`.

const std = @import("std");

pub const FDT_MAGIC: u32 = 0xd00dfeed;
const FDT_BEGIN_NODE: u32 = 0x00000001;
const FDT_END_NODE: u32 = 0x00000002;
const FDT_PROP: u32 = 0x00000003;
const FDT_NOP: u32 = 0x00000004;
const FDT_END: u32 = 0x00000009;

pub const MAX_VIRTIO_MMIO: usize = 8;

pub const VirtioMmioDevice = struct {
    base: usize = 0,
    irq: u32 = 0,
};

pub const MAX_RESERVED_RANGES: usize = 8;

pub const ReservedRange = struct {
    start: u64 = 0,
    size: u64 = 0,
};

/// `pci-host-ecam-generic`
pub const PciHost = struct {
    config: usize,
    /// I/O space: where the CPU sees address 0 of it, and how much there is.
    io: usize = 0,
    io_size: u32 = 0,
    /// Interrupts of the pins A to D of slot 0. Each next slot begins one further.
    irqs: [4]u32 = @splat(0),
};

pub const DtbInfo = struct {
    dtb_start: usize = 0,
    dtb_size: usize = 0,
    ram_base: u64 = 0,
    ram_size: u64 = 0,
    uart_base: usize = 0,
    uart_irq: u32 = 0,
    plic_base: usize = 0,
    pci: ?PciHost = null,
    timebase_freq: u64 = 0,
    virtio_mmio: [MAX_VIRTIO_MMIO]VirtioMmioDevice = @splat(.{}),
    virtio_mmio_count: usize = 0,
    reserved_ranges: [MAX_RESERVED_RANGES]ReservedRange = @splat(.{}),
    reserved_count: usize = 0,
    rng_seed: [32]u8 = @splat(0),
    rng_seed_len: usize = 0,
    has_ram: bool = false,
    has_uart: bool = false,
    has_plic: bool = false,
    has_timebase: bool = false,
};

pub const DtbError = error{
    InvalidPointer,
    BadMagic,
    Truncated,
    DepthOverflow,
    MalformedTree,
    MissingRequiredDevice,
};

const FdtHeader = extern struct {
    magic: u32,
    totalsize: u32,
    off_dt_struct: u32,
    off_dt_strings: u32,
    off_mem_rsvmap: u32,
    version: u32,
    last_comp_version: u32,
    boot_cpuid_phys: u32,
    size_dt_strings: u32,
    size_dt_struct: u32,
};

comptime {
    if (@sizeOf(FdtHeader) != 40) @compileError("FdtHeader must be 40 bytes");
}

inline fn be32(v: u32) u32 {
    return std.mem.bigToNative(u32, v);
}

inline fn readBe32(bytes: []const u8, off: usize) DtbError!u32 {
    if (off + 4 > bytes.len) return error.Truncated;
    const raw: *align(1) const u32 = @ptrCast(bytes[off .. off + 4].ptr);
    return be32(raw.*);
}

inline fn readCells(bytes: []const u8, off: usize, cells: u32) DtbError!u64 {
    return switch (cells) {
        0 => 0,
        1 => @as(u64, try readBe32(bytes, off)),
        2 => (@as(u64, try readBe32(bytes, off)) << 32) | @as(u64, try readBe32(bytes, off + 4)),
        else => error.MalformedTree,
    };
}

fn alignUp4(v: usize) usize {
    return (v + 3) & ~@as(usize, 3);
}

fn cstrAt(buf: []const u8, off: usize) []const u8 {
    if (off >= buf.len) return "";
    const slice = buf[off..];
    if (std.mem.indexOfScalar(u8, slice, 0)) |nul| {
        return slice[0..nul];
    }
    return slice;
}

fn compatibleContains(prop_val: []const u8, needle: []const u8) bool {
    var pos: usize = 0;
    while (pos < prop_val.len) {
        const rest = prop_val[pos..];
        const end = std.mem.indexOfScalar(u8, rest, 0) orelse rest.len;
        const item = rest[0..end];
        if (std.mem.eql(u8, item, needle)) return true;
        pos += end + 1;
    }
    return false;
}

const MAX_DEPTH = 16;

const NodeAccum = struct {
    name: []const u8 = "",
    is_memory: bool = false,
    is_uart: bool = false,
    is_plic: bool = false,
    is_virtio_mmio: bool = false,
    is_pci: bool = false,
    pci: PciHost = .{ .config = 0 },
    is_reserved_root: bool = false,
    is_reserved_child: bool = false,
    is_chosen: bool = false,
    has_reg: bool = false,
    reg_base: u64 = 0,
    reg_size: u64 = 0,
    has_irq: bool = false,
    irq: u32 = 0,
    committed: bool = false,
};

fn commitNode(acc: *NodeAccum, info: *DtbInfo) void {
    if (acc.committed) return;
    acc.committed = true;

    if (acc.is_memory and acc.has_reg and !info.has_ram) {
        info.ram_base = acc.reg_base;
        info.ram_size = acc.reg_size;
        info.has_ram = true;
    }
    if (acc.is_uart and acc.has_reg and !info.has_uart) {
        info.uart_base = @intCast(acc.reg_base);
        info.uart_irq = acc.irq;
        info.has_uart = true;
    }
    if (acc.is_plic and acc.has_reg and !info.has_plic) {
        info.plic_base = @intCast(acc.reg_base);
        info.has_plic = true;
    }
    if (acc.is_pci and acc.has_reg and info.pci == null) {
        info.pci = acc.pci;
        info.pci.?.config = @intCast(acc.reg_base);
    }
    if (acc.is_virtio_mmio and acc.has_reg and info.virtio_mmio_count < MAX_VIRTIO_MMIO) {
        info.virtio_mmio[info.virtio_mmio_count] = .{
            .base = @intCast(acc.reg_base),
            .irq = acc.irq,
        };
        info.virtio_mmio_count += 1;
    }
}

/// Of the ranges of a PCI bus: 3 cells for the address there, `cells` for that of the
/// CPU, and 2 for the size.
fn pciIoSpace(val: []const u8, cells: u32, pci: *PciHost) DtbError!void {
    const IO = 0x0100_0000;
    const len = (5 + @as(usize, cells)) * 4;
    var at: usize = 0;
    while (at + len <= val.len) : (at += len) {
        if (try readBe32(val, at) & 0x0300_0000 != IO) continue;
        if (try readCells(val, at + 4, 2) != 0) continue;
        pci.io = std.math.cast(usize, try readCells(val, at + 12, cells)) orelse continue;
        pci.io_size = std.math.cast(u32, try readCells(val, at + len - 8, 2)) orelse continue;
        return;
    }
}

/// Slot 0 of the map, with a PLIC as the only controller: each entry has 3 cells for the
/// device, the pin, the controller and its interrupt.
fn pciInterrupts(val: []const u8, pci: *PciHost) DtbError!void {
    var at: usize = 0;
    while (at + 24 <= val.len) : (at += 24) {
        const pin = try readBe32(val, at + 12);
        if (try readBe32(val, at) != 0 or pin < 1 or pin > 4) continue;
        pci.irqs[pin - 1] = try readBe32(val, at + 20);
    }
}

pub fn parse(dtb_phys: usize) DtbError!DtbInfo {
    if (dtb_phys == 0) return error.InvalidPointer;

    const hdr: *const FdtHeader = @ptrFromInt(dtb_phys);
    if (be32(hdr.magic) != FDT_MAGIC) return error.BadMagic;

    const totalsize: usize = be32(hdr.totalsize);
    const off_struct: usize = be32(hdr.off_dt_struct);
    const off_strings: usize = be32(hdr.off_dt_strings);
    const size_struct: usize = be32(hdr.size_dt_struct);
    const size_strings: usize = be32(hdr.size_dt_strings);

    if (totalsize < @sizeOf(FdtHeader)) return error.Truncated;
    if (off_struct + size_struct > totalsize) return error.Truncated;
    if (off_strings + size_strings > totalsize) return error.Truncated;

    const base_ptr: [*]const u8 = @ptrFromInt(dtb_phys);
    const dtb_bytes = base_ptr[0..totalsize];
    const struct_bytes = dtb_bytes[off_struct .. off_struct + size_struct];
    const strings_bytes = dtb_bytes[off_strings .. off_strings + size_strings];

    var info: DtbInfo = .{
        .dtb_start = dtb_phys,
        .dtb_size = totalsize,
    };

    var addr_cells: [MAX_DEPTH]u32 = @splat(2);
    var size_cells: [MAX_DEPTH]u32 = @splat(1);
    var nodes: [MAX_DEPTH]NodeAccum = @splat(.{});
    var depth: usize = 0;

    var off: usize = 0;
    while (off + 4 <= struct_bytes.len) {
        const token = try readBe32(struct_bytes, off);
        off += 4;

        switch (token) {
            FDT_BEGIN_NODE => {
                if (depth > 0) {
                    commitNode(&nodes[depth - 1], &info);
                }
                if (depth >= MAX_DEPTH) return error.DepthOverflow;

                const name = cstrAt(struct_bytes, off);
                off += alignUp4(name.len + 1);
                if (off > struct_bytes.len) return error.Truncated;

                addr_cells[depth] = 2;
                size_cells[depth] = 1;
                const is_resv_root = (depth == 1) and
                    (std.mem.eql(u8, name, "reserved-memory") or std.mem.startsWith(u8, name, "reserved-memory@"));
                const is_resv_child = (depth == 2) and nodes[1].is_reserved_root;
                const is_chosen = (depth == 1) and std.mem.eql(u8, name, "chosen");
                nodes[depth] = .{
                    .name = name,
                    .is_memory = std.mem.eql(u8, name, "memory") or std.mem.startsWith(u8, name, "memory@"),
                    .is_reserved_root = is_resv_root,
                    .is_reserved_child = is_resv_child,
                    .is_chosen = is_chosen,
                };
                depth += 1;
            },
            FDT_END_NODE => {
                if (depth == 0) return error.MalformedTree;
                depth -= 1;
                commitNode(&nodes[depth], &info);
            },
            FDT_PROP => {
                if (depth == 0) return error.MalformedTree;
                const len = try readBe32(struct_bytes, off);
                const nameoff = try readBe32(struct_bytes, off + 4);
                off += 8;

                if (off + len > struct_bytes.len) return error.Truncated;
                const prop_val = struct_bytes[off .. off + len];
                off += alignUp4(len);

                const prop_name = cstrAt(strings_bytes, nameoff);
                const cur = &nodes[depth - 1];

                if (std.mem.eql(u8, prop_name, "#address-cells") and len >= 4) {
                    addr_cells[depth - 1] = try readBe32(prop_val, 0);
                } else if (std.mem.eql(u8, prop_name, "#size-cells") and len >= 4) {
                    size_cells[depth - 1] = try readBe32(prop_val, 0);
                } else if (std.mem.eql(u8, prop_name, "device_type")) {
                    if (compatibleContains(prop_val, "memory")) {
                        cur.is_memory = true;
                    }
                } else if (std.mem.eql(u8, prop_name, "compatible")) {
                    if (compatibleContains(prop_val, "ns16550a")) {
                        cur.is_uart = true;
                    } else if (compatibleContains(prop_val, "sifive,plic-1.0.0") or
                        compatibleContains(prop_val, "riscv,plic0"))
                    {
                        cur.is_plic = true;
                    } else if (compatibleContains(prop_val, "virtio,mmio")) {
                        cur.is_virtio_mmio = true;
                    } else if (compatibleContains(prop_val, "pci-host-ecam-generic")) {
                        cur.is_pci = true;
                    }
                } else if (std.mem.eql(u8, prop_name, "ranges") and depth >= 2) {
                    pciIoSpace(prop_val, addr_cells[depth - 2], &cur.pci) catch {};
                } else if (std.mem.eql(u8, prop_name, "interrupt-map")) {
                    pciInterrupts(prop_val, &cur.pci) catch {};
                } else if (std.mem.eql(u8, prop_name, "reg") and depth >= 2) {
                    const ac = addr_cells[depth - 2];
                    const sc = size_cells[depth - 2];
                    const need_bytes = (@as(usize, ac) + @as(usize, sc)) * 4;
                    if (need_bytes > 0 and len >= need_bytes and ac <= 2 and sc <= 2) {
                        cur.reg_base = try readCells(prop_val, 0, ac);
                        cur.reg_size = try readCells(prop_val, @as(usize, ac) * 4, sc);
                        cur.has_reg = true;
                        if (cur.is_reserved_child) {
                            var pos: usize = 0;
                            while (pos + need_bytes <= len and info.reserved_count < MAX_RESERVED_RANGES) : (pos += need_bytes) {
                                const r_base = try readCells(prop_val, pos, ac);
                                const r_size = try readCells(prop_val, pos + @as(usize, ac) * 4, sc);
                                if (r_size > 0) {
                                    info.reserved_ranges[info.reserved_count] = .{
                                        .start = r_base,
                                        .size = r_size,
                                    };
                                    info.reserved_count += 1;
                                }
                            }
                        }
                    }
                } else if (std.mem.eql(u8, prop_name, "interrupts") and len >= 4) {
                    cur.irq = try readBe32(prop_val, 0);
                    cur.has_irq = true;
                } else if (cur.is_chosen and std.mem.eql(u8, prop_name, "rng-seed")) {
                    const n = @min(prop_val.len, info.rng_seed.len);
                    if (n > 0) {
                        @memcpy(info.rng_seed[0..n], prop_val[0..n]);
                        info.rng_seed_len = n;
                    }
                } else if (std.mem.eql(u8, prop_name, "timebase-frequency") and !info.has_timebase) {
                    if (len == 4) {
                        info.timebase_freq = try readBe32(prop_val, 0);
                        info.has_timebase = true;
                    } else if (len == 8) {
                        info.timebase_freq = try readCells(prop_val, 0, 2);
                        info.has_timebase = true;
                    }
                }
            },
            FDT_NOP => {},
            FDT_END => break,
            else => return error.MalformedTree,
        }
    }

    if (!info.has_ram or !info.has_uart or !info.has_plic or !info.has_timebase) {
        return error.MissingRequiredDevice;
    }

    return info;
}
