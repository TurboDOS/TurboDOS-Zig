//! Starts TurboDOS-Zig on a PC with a UEFI: `\EFI\BOOT\BOOTX64.EFI` on the stick,
//! which is where a UEFI looks on a disk that it doesn't know. It does what
//! `stickboot.S` does with a BIOS: it reads OSMASTER.SYS from the root directory
//! of the FAT volume that it was started from, and enters the kernel with a PVH
//! start-info block. It only reads, and only from that volume.
//!
//! A UEFI has no text mode and no BIOS to ask later, so the kernel also gets the
//! address of the picture, characters to draw in it, and the speed of the time
//! stamp counter (`efi_info.zig`).
//!
//! Chapters 4, 7, 12 and 13 of the UEFI specification 2.10.

const std = @import("std");
const uefi = std.os.uefi;
const efi_info = @import("efi_info.zig");
const pvh = @import("pvh.zig");
const framebuffer = @import("framebuffer");

const MIB = 1 << 20;
const PAGE = 4096;
const KERNEL_PHYS = MIB;
/// What boot.S maps, and so where the kernel can read our block.
const KERNEL_SEES = 1024 * MIB;
/// The page tables that the kernel puts behind itself, at most.
const KERNEL_TABLES = 4 * MIB;
const SECTOR = 512;
const MAX_FILE = 16 * MIB;
const MAX_REGIONS = 128;
/// Smaller pieces of memory aren't worth one of the kernel's few places.
const SMALL = 64 * 1024;

/// The first sector of OSMASTER.SYS, from tools/mkstick.zig.
const Header = extern struct { magic: [4]u8, bytes: u32, mem: u32, entry: u32 };

const font_small = @embedFile("font_small");
const font_big = @embedFile("font_big");

/// All that the kernel reads, and the code that leaves 64-bit mode. Code and data
/// in one, because it all has to be at a low address.
const Block = extern struct {
    start_info: pvh.StartInfo,
    modules: [2]pvh.Module,
    boot_sector: [SECTOR]u8,
    efi: efi_info.EfiInfo,
    regions: [MAX_REGIONS]pvh.MemmapEntry,
    glyphs: [font_big.len]u8,
    code: [512]u8 align(16),
};

/// Copies the kernel to its place and enters it: 32-bit protected mode without
/// paging, %ebx = start info. The firmware's own code and tables may be where the
/// kernel goes, so nothing of them is used after the far return.
/// In: %rsi, %rdi, %rcx: from, to, bytes. %rbx: start info. %rdx: entry.
extern const leave_start: u8;
extern const leave_end: u8;
comptime {
    asm (
        \\.section .text
        \\.balign 16
        \\.global leave_start
        \\.global leave_end
        \\leave_start:
        \\    cli
        \\    cld
        \\    leaq    5f(%rip), %rax
        \\    movq    %rax, 6f+2(%rip)
        \\    lgdtq   6f(%rip)
        \\    leaq    1f(%rip), %rax
        \\    pushq   $0x08
        \\    pushq   %rax
        \\    lretq
        \\.code32
        \\1:
        \\    movl    $0x10, %eax
        \\    movl    %eax, %ds
        \\    movl    %eax, %es
        \\    movl    %eax, %ss
        \\    movl    %eax, %fs
        \\    movl    %eax, %gs
        \\    movl    %cr0, %eax
        \\    andl    $0x7FFFFFFF, %eax
        \\    movl    %eax, %cr0
        \\    xorl    %eax, %eax
        \\    movl    %eax, %cr4
        \\    movl    $0x11, %eax
        \\    movl    %eax, %cr0
        \\    movl    %ecx, %esp
        \\    movl    %edx, %ebp
        \\    movl    $0xC0000080, %ecx
        \\    xorl    %eax, %eax
        \\    xorl    %edx, %edx
        \\    wrmsr
        \\    movl    %esp, %ecx
        \\    rep movsb
        \\    jmpl    *%ebp
        \\.code64
        \\.balign 8
        \\5:
        \\    .quad   0
        \\    .quad   0x00CF9A000000FFFF
        \\    .quad   0x00CF92000000FFFF
        \\6:
        \\    .word   23
        \\    .quad   0
        \\leave_end:
    );
}

var boot: *uefi.tables.BootServices = undefined;
var map_buf: [64 * 1024]u8 align(16) = undefined;

/// Messages are drawn in the picture, as the kernel does it: the console of some
/// firmwares can't be seen. Without a picture they go to that console.
const Screen = framebuffer.Screen(80, 25);
var screen: Screen = undefined;
var drawing = false;
var cells: [80 * 25]u16 = @splat(0x0720);
var column: usize = 0;

fn print(comptime fmt: []const u8, args: anytype) void {
    var bytes: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&bytes, fmt, args) catch return;
    if (drawing) {
        for (text) |c| {
            if (c == '\r') continue;
            if (c != '\n') {
                cells[24 * 80 + column] = 0x0700 | @as(u16, c);
                column += 1;
            }
            if (c == '\n' or column == 80) {
                @memmove(cells[0 .. 24 * 80], cells[80..]);
                @memset(cells[24 * 80 ..], 0x0720);
                column = 0;
            }
        }
        return screen.show(&cells, null);
    }
    const out = uefi.system_table.con_out orelse return;
    var wide: [257]u16 = undefined;
    for (text, 0..) |c, i| wide[i] = c;
    wide[text.len] = 0;
    _ = out.outputString(wide[0..text.len :0]) catch {};
}

/// Says what is wrong, and goes back to the firmware after a key or four minutes.
fn fail(comptime fmt: []const u8, args: anytype) uefi.Status {
    print("\r\n" ++ fmt ++ "\r\nPress a key to go back.\r\n", args);
    var quiet: usize = 0;
    for (0..2400) |_| {
        boot.stall(100_000) catch {};
        quiet += 1;
        const in = uefi.system_table.con_in orelse continue;
        _ = in.readKeyStroke() catch continue;
        // The key that chose the stick in the menu may still come, or be held down.
        if (quiet > 10) break;
        quiet = 0;
    }
    return .load_error;
}

fn readTsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("lfence; rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return (@as(u64, hi) << 32) | lo;
}

fn pagesFor(bytes: usize) usize {
    return (bytes + PAGE - 1) / PAGE;
}

/// Pages that end below `limit`, and are not where the kernel goes.
fn allocate(bytes: usize, limit: usize, kernel_end: usize) ?[]align(PAGE) u8 {
    const pages = pagesFor(bytes);
    // The ones that don't fit stay taken, or they would come again.
    for (0..8) |_| {
        const got = boot.allocatePages(.{ .max_address = @ptrFromInt(limit - PAGE) }, .loader_code, pages) catch return null;
        const at = @intFromPtr(got.ptr);
        if (at + pages * PAGE > KERNEL_PHYS and at < kernel_end) continue;
        return @as([*]align(PAGE) u8, @ptrCast(got.ptr))[0 .. pages * PAGE];
    }
    return null;
}

fn isRam(kind: uefi.tables.MemoryType) bool {
    return switch (kind) {
        .loader_code, .loader_data, .boot_services_code, .boot_services_data, .conventional_memory => true,
        else => false,
    };
}

/// The RAM after the firmware has gone, in few pieces. Returns how many.
fn regionsOf(map: uefi.tables.MemoryMapSlice, out: []pvh.MemmapEntry) usize {
    var n: usize = 0;
    var it = map.iterator();
    while (it.next()) |d| {
        if (!isRam(d.type) or d.number_of_pages == 0) continue;
        var start = d.physical_start;
        var end = start + d.number_of_pages * PAGE;
        // Joined with those that touch it: the map needn't be in order.
        var i: usize = 0;
        while (i < n) {
            const r = out[i];
            if (r.addr > end or r.addr + r.size < start) {
                i += 1;
                continue;
            }
            start = @min(start, r.addr);
            end = @max(end, r.addr + r.size);
            n -= 1;
            out[i] = out[n];
            i = 0;
        }
        if (n == out.len) continue;
        out[n] = .{ .addr = start, .size = end - start, .type = pvh.TYPE_RAM, .reserved = 0 };
        n += 1;
    }
    var kept: usize = 0;
    for (out[0..n]) |r| {
        if (r.size < SMALL) continue;
        out[kept] = r;
        kept += 1;
    }
    return kept;
}

fn findPicture() efi_info.Picture {
    const gop = (boot.locateProtocol(uefi.protocol.GraphicsOutput, null) catch null) orelse return .{};
    const info = gop.mode.info;
    const big = info.horizontal_resolution >= 80 * 16 and info.vertical_resolution >= 25 * 32;
    return .{
        .address = gop.mode.frame_buffer_base,
        .width = info.horizontal_resolution,
        .height = info.vertical_resolution,
        .stride = info.pixels_per_scan_line,
        .red_shift = switch (info.pixel_format) {
            .red_green_blue_reserved_8_bit_per_color => 0,
            .blue_green_red_reserved_8_bit_per_color => 16,
            .bit_mask => switch (info.pixel_information.red_mask) {
                0xFF => 0,
                0xFF0000 => 16,
                else => return .{},
            },
            else => return .{},
        },
        .glyphs = 0, // comes later
        .glyph_width = if (big) 16 else 8,
        .glyph_height = if (big) 32 else 16,
    };
}

fn startDrawing(p: *const efi_info.Picture) void {
    if (p.address == 0) return;
    screen.init(.{
        .pixels = @ptrFromInt(p.address),
        .width = p.width,
        .height = p.height,
        .stride = p.stride,
        .red_shift = if (p.red_shift == 0) 0 else 16,
        .glyphs = fontOf(p),
        .glyph_width = p.glyph_width,
        .glyph_height = p.glyph_height,
    }) catch return;
    drawing = true;
}

fn fontOf(p: *const efi_info.Picture) []const u8 {
    return if (p.glyph_width == 16) font_big else font_small;
}

const SYSTEM_FILE = std.unicode.utf8ToUtf16LeStringLiteral("\\OSMASTER.SYS");

/// The volume that OSMASTER.SYS comes from.
var system_volume: uefi.Handle = undefined;

fn openOn(device: uefi.Handle) ?*uefi.protocol.File {
    system_volume = device;
    const volume = (boot.handleProtocol(uefi.protocol.SimpleFileSystem, device) catch null) orelse return null;
    const root = volume.openVolume() catch |err| {
        print("Can't read the stick: {s}\r\n", .{@errorName(err)});
        return null;
    };
    return root.open(SYSTEM_FILE, .read, .{}) catch |err| {
        if (err != error.NotFound) print("Can't read OSMASTER.SYS: {s}\r\n", .{@errorName(err)});
        return null;
    };
}

/// From the volume that this was started from. Should the firmware not say which
/// that is, from the first one that has the file.
fn openSystem() ?*uefi.protocol.File {
    if (boot.handleProtocol(uefi.protocol.LoadedImage, uefi.handle) catch null) |image| {
        if (image.device_handle) |device| {
            if ((boot.handleProtocol(uefi.protocol.SimpleFileSystem, device) catch null) != null) return openOn(device);
        }
    }
    print("The UEFI doesn't say where it found this. Looking on all disks.\r\n", .{});
    const all = (boot.locateHandleBuffer(.{ .by_protocol = &uefi.protocol.SimpleFileSystem.guid }) catch null) orelse return null;
    for (all) |device| if (openOn(device)) |file| return file;
    return null;
}

/// By this sector the kernel finds the volume again, as its drive `SYSDSK`.
fn readBootSector(out: *[SECTOR]u8) bool {
    const disk = (boot.handleProtocol(uefi.protocol.BlockIo, system_volume) catch null) orelse return false;
    const size = disk.media.block_size;
    var block: [PAGE]u8 align(PAGE) = undefined;
    if (size < SECTOR or size > block.len) return false;
    disk.readBlocks(disk.media.media_id, 0, block[0..size]) catch return false;
    out.* = block[0..SECTOR].*;
    return true;
}

/// What the firmware keeps of the memory where the kernel goes.
fn tellTaken(map: uefi.tables.MemoryMapSlice, end: u64) void {
    var it = map.iterator();
    while (it.next()) |d| {
        const top = d.physical_start + d.number_of_pages * PAGE;
        if (isRam(d.type) or top <= KERNEL_PHYS or d.physical_start >= end) continue;
        print("  {x} to {x}: kind {d}\r\n", .{ d.physical_start, top, @intFromEnum(d.type) });
    }
}

pub fn main() uefi.Status {
    boot = uefi.system_table.boot_services orelse return .load_error;
    var picture = findPicture();
    startDrawing(&picture);
    print("TurboDOS-Zig, the loader for UEFI\r\n", .{});
    if (drawing) {
        print("Picture {d} x {d} at {x}\r\n", .{ picture.width, picture.height, picture.address });
    } else print("This UEFI gives no picture that TurboDOS can use: the screen will stay dark.\r\n", .{});

    const file = openSystem() orelse return fail("No OSMASTER.SYS in the root directory.", .{});

    const not_ours = "OSMASTER.SYS is not a system for this loader, or not complete.";
    var first: [SECTOR]u8 align(@alignOf(Header)) = undefined;
    if (!readAll(file, &first)) return fail(not_ours, .{});
    const header: *const Header = @ptrCast(&first);
    if (!std.mem.eql(u8, &header.magic, "TDZB") or header.bytes > MAX_FILE or header.mem < header.bytes or header.mem > KERNEL_SEES / 2)
        return fail(not_ours, .{});
    const kernel_end: usize = KERNEL_PHYS + @as(usize, header.mem) + KERNEL_TABLES;

    const kernel = allocate(header.bytes, 1 << 32, kernel_end) orelse return fail("Not enough memory for the system.", .{});
    if (!readAll(file, kernel[0..header.bytes])) return fail(not_ours, .{});
    file.close() catch {};
    print("OSMASTER.SYS read, {d} KB\r\n", .{header.bytes / 1024});

    const place = allocate(@sizeOf(Block), KERNEL_SEES, kernel_end) orelse return fail("No memory below 1 GB.", .{});
    const block: *Block = @ptrCast(@alignCast(place.ptr));
    const code = @as([*]const u8, @ptrCast(&leave_start))[0 .. @intFromPtr(&leave_end) - @intFromPtr(&leave_start)];
    @memcpy(block.code[0..code.len], code);

    const font = fontOf(&picture);
    @memcpy(block.glyphs[0..font.len], font);
    picture.glyphs = @intFromPtr(&block.glyphs);

    const before = readTsc();
    boot.stall(50_000) catch {};
    block.efi = .{ .tsc_hz = (readTsc() - before) * 20, .picture = picture };
    block.modules = .{
        .{ .paddr = @intFromPtr(&block.efi), .size = @sizeOf(efi_info.EfiInfo), .cmdline_paddr = 0, .reserved = 0 },
        .{ .paddr = @intFromPtr(&block.boot_sector), .size = SECTOR, .cmdline_paddr = 0, .reserved = pvh.BOOT_SECTOR },
    };
    const has_boot_sector = readBootSector(&block.boot_sector);

    print("Clock {d} MHz. Starting the system\r\n", .{block.efi.tsc_hz / 1_000_000});

    // Nothing may be allocated or printed between the map and the end of the firmware's
    // services. An event can change the map all the same: then once more.
    for (0..8) |try_n| {
        const map = boot.getMemoryMap(&map_buf) catch |err| {
            if (try_n > 0) break;
            return fail("No memory map: {s}", .{@errorName(err)});
        };
        const n = regionsOf(map, &block.regions);
        for (block.regions[0..n]) |r| {
            if (r.addr <= KERNEL_PHYS and r.addr + r.size >= kernel_end) break;
        } else {
            if (try_n > 0) break;
            tellTaken(map, kernel_end);
            return fail("The memory from 1 MB to {x} is not free in this PC.", .{kernel_end});
        }
        block.start_info = .{
            .magic = pvh.MAGIC,
            .version = 1,
            .flags = 0,
            .nr_modules = if (has_boot_sector) 2 else 1,
            .modlist_paddr = @intFromPtr(&block.modules),
            .cmdline_paddr = 0,
            .rsdp_paddr = 0,
            .memmap_paddr = @intFromPtr(&block.regions),
            .memmap_entries = @intCast(n),
            .reserved = 0,
        };
        boot.exitBootServices(uefi.handle, map.info.key) catch continue;
        asm volatile ("jmpq *%[code]"
            :
            : [code] "{rax}" (&block.code),
              [from] "{rsi}" (kernel.ptr),
              [to] "{rdi}" (@as(usize, KERNEL_PHYS)),
              [bytes] "{rcx}" (@as(usize, header.bytes)),
              [info] "{rbx}" (&block.start_info),
              [entry] "{rdx}" (@as(usize, header.entry)),
            : .{ .memory = true }
        );
        unreachable;
    }
    // Most of the firmware has gone now, so there is no way back.
    print("\r\nThe UEFI doesn't end its services. Switch the PC off.\r\n", .{});
    while (true) asm volatile ("pause");
}

fn readAll(file: *uefi.protocol.File, out: []u8) bool {
    var done: usize = 0;
    while (done < out.len) {
        // In pieces, because some firmwares don't manage a large one.
        const n = file.read(out[done..][0..@min(out.len - done, 64 * 1024)]) catch return false;
        if (n == 0) return false;
        done += n;
    }
    return true;
}

pub fn panic(msg: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    print("\r\nThe loader has failed: {s}\r\n", .{msg[0..@min(msg.len, 200)]});
    while (true) asm volatile ("hlt");
}
