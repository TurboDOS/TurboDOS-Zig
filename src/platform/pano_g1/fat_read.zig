//! Finds a file in the root directory of the first FAT volume of a disk and
//! reads it into memory: for the setup program of the Pano, which starts a
//! system from a USB stick. FAT12, FAT16 and FAT32, 512-byte sectors, names of
//! 8.3. It only reads, and trusts nothing on the disk.

const std = @import("std");

const SECTOR = 512;

pub const Error = error{ NoVolume, NoFile, TooLong, Damaged, DiskError };
/// Reads `buf.len / 512` sectors.
pub const ReadFn = *const fn (lba: u32, buf: []u8) error{DiskError}!void;

const Volume = struct {
    fat: u32,
    /// Of FAT12 and FAT16: its place and sectors. Of FAT32: its first cluster.
    root: u32,
    root_sectors: u32,
    data: u32,
    clusters: u32,
    per_cluster: u32,
    kind: enum { fat12, fat16, fat32 },
};

fn get16(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}

fn get32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

fn volumeAt(start: u32, b: *const [SECTOR]u8) ?Volume {
    const per_cluster: u32 = b[13];
    const reserved = get16(b, 14);
    const fats: u32 = b[16];
    const root_entries = get16(b, 17);
    const sectors = if (get16(b, 19) != 0) get16(b, 19) else get32(b, 32);
    const fat_size = if (get16(b, 22) != 0) get16(b, 22) else get32(b, 36);
    if (get16(b, 510) != 0xAA55 or (b[0] != 0xEB and b[0] != 0xE9) or get16(b, 11) != SECTOR) return null;
    if (!std.math.isPowerOfTwo(per_cluster) or reserved == 0 or fats == 0 or fats > 2 or fat_size == 0) return null;
    const root_sectors = (root_entries * 32 + SECTOR - 1) / SECTOR;
    const before = @as(u64, reserved) + @as(u64, fats) * fat_size + root_sectors;
    if (before >= sectors or @as(u64, start) + sectors > std.math.maxInt(u32)) return null;
    const clusters = (sectors - @as(u32, @intCast(before))) / per_cluster;
    const kind: @FieldType(Volume, "kind") = if (clusters < 4085) .fat12 else if (clusters < 65525) .fat16 else .fat32;
    if ((kind == .fat32) != (root_entries == 0)) return null;
    return .{
        .fat = start + reserved,
        .root = if (kind == .fat32) get32(b, 44) else start + reserved + fats * fat_size,
        .root_sectors = root_sectors,
        .data = start + @as(u32, @intCast(before)),
        .clusters = clusters,
        .per_cluster = per_cluster,
        .kind = kind,
    };
}

pub const Reader = struct {
    read: ReadFn,
    sector: [SECTOR]u8 align(4) = undefined,
    /// Of the FAT, and which sector of it that is.
    fat: [SECTOR]u8 align(4) = undefined,
    fat_at: u32 = 0,

    fn findVolume(r: *Reader) Error!Volume {
        try r.read(0, &r.sector);
        if (volumeAt(0, &r.sector)) |v| return v;
        if (get16(&r.sector, 510) != 0xAA55) return error.NoVolume;
        const table = r.sector[446..510].*;
        for (0..4) |i| {
            const p = table[16 * i ..][0..16];
            switch (p[4]) {
                0x01, 0x04, 0x06, 0x0B, 0x0C, 0x0E => {},
                else => continue,
            }
            r.read(get32(p, 8), &r.sector) catch continue;
            if (volumeAt(get32(p, 8), &r.sector)) |v| return v;
        }
        return error.NoVolume;
    }

    fn fatByte(r: *Reader, v: *const Volume, at: u32) Error!u32 {
        const lba = v.fat + at / SECTOR;
        if (r.fat_at != lba) {
            r.fat_at = 0;
            try r.read(lba, &r.fat);
            r.fat_at = lba;
        }
        return r.fat[at % SECTOR];
    }

    /// Null after the last cluster.
    fn next(r: *Reader, v: *const Volume, cluster: u32) Error!?u32 {
        const at = switch (v.kind) {
            .fat12 => cluster + cluster / 2,
            .fat16 => cluster * 2,
            .fat32 => cluster * 4,
        };
        var n = try r.fatByte(v, at) | try r.fatByte(v, at + 1) << 8;
        switch (v.kind) {
            .fat12 => n = if (cluster & 1 != 0) n >> 4 else n & 0xFFF,
            .fat16 => {},
            .fat32 => n |= (try r.fatByte(v, at + 2) | try r.fatByte(v, at + 3) << 8) << 16 & 0x0FFF_0000,
        }
        const last: u32 = switch (v.kind) {
            .fat12 => 0xFF8,
            .fat16 => 0xFFF8,
            .fat32 => 0x0FFF_FFF8,
        };
        if (n >= last) return null;
        if (!isCluster(v, n)) return error.Damaged;
        return n;
    }

    fn isCluster(v: *const Volume, n: u32) bool {
        return n >= 2 and n - 2 < v.clusters;
    }

    fn sectorOf(v: *const Volume, cluster: u32) u32 {
        return v.data + (cluster - 2) * v.per_cluster;
    }

    const Found = struct { cluster: u32, size: u32 };
    const Look = union(enum) { more, end, file: Found };

    fn lookIn(r: *Reader, lba: u32, name: *const [11]u8) Error!Look {
        try r.read(lba, &r.sector);
        for (0..SECTOR / 32) |i| {
            const e = r.sector[32 * i ..][0..32];
            if (e[0] == 0) return .end;
            // Neither a directory nor a label, which long names look like too
            if (e[11] & 0x18 != 0 or !std.mem.eql(u8, e[0..11], name)) continue;
            return .{ .file = .{ .cluster = get16(e, 20) << 16 | get16(e, 26), .size = get32(e, 28) } };
        }
        return .more;
    }

    fn find(r: *Reader, v: *const Volume, name: *const [11]u8) Error!Found {
        if (v.kind != .fat32) {
            for (0..v.root_sectors) |i| switch (try r.lookIn(v.root + @as(u32, @intCast(i)), name)) {
                .more => {},
                .end => break,
                .file => |f| return .{ .cluster = f.cluster & 0xFFFF, .size = f.size },
            };
            return error.NoFile;
        }
        var cluster = v.root;
        // A directory has 65536 entries at most.
        for (0..4096) |_| {
            if (!isCluster(v, cluster)) return error.Damaged;
            for (0..v.per_cluster) |i| switch (try r.lookIn(sectorOf(v, cluster) + @as(u32, @intCast(i)), name)) {
                .more => {},
                .end => return error.NoFile,
                .file => |f| return .{ .cluster = f.cluster & 0x0FFF_FFFF, .size = f.size },
            };
            cluster = try r.next(v, cluster) orelse return error.NoFile;
        }
        return error.Damaged;
    }

    /// Returns the size. The last sector is read as a whole, so `out` has to have
    /// room for that.
    pub fn load(r: *Reader, name: *const [11]u8, out: []u8, step: *const fn () void) Error!u32 {
        const v = try r.findVolume();
        const f = try r.find(&v, name);
        if (f.size > out.len) return error.TooLong;
        const size = std.mem.alignForward(usize, f.size, SECTOR);
        if (size > out.len) return error.TooLong;
        var at: usize = 0;
        var cluster = f.cluster;
        while (at < size) {
            if (!isCluster(&v, cluster)) return error.Damaged;
            const n = @min(size - at, v.per_cluster * SECTOR);
            try r.read(sectorOf(&v, cluster), out[at..][0..n]);
            at += n;
            step();
            if (at < size) cluster = try r.next(&v, cluster) orelse return error.Damaged;
        }
        return f.size;
    }
};

const Fake = struct {
    var disk: [64 * SECTOR]u8 = undefined;

    fn read(lba: u32, buf: []u8) error{DiskError}!void {
        const at = @as(usize, lba) * SECTOR;
        if (at + buf.len > disk.len) return error.DiskError;
        @memcpy(buf, disk[at..][0..buf.len]);
    }
    fn step() void {}

    /// FAT12: boot sector, FAT, root directory, and clusters of a sector from 3 on.
    fn make() void {
        disk = @splat(0);
        for (0..61) |c| @memset(disk[(3 + c) * SECTOR ..][0..SECTOR], @intCast(c + 2));
        const b = disk[0..SECTOR];
        b[0] = 0xEB;
        b[12] = 2; // 512 bytes
        b[13] = 1;
        b[14] = 1;
        b[16] = 1;
        b[17] = 16;
        b[19] = 64;
        b[22] = 1;
        b[510..512].* = .{ 0x55, 0xAA };
        const e = disk[2 * SECTOR + 32 ..][0..32];
        disk[2 * SECTOR] = 0xE5;
        e[0..11].* = "OSMASTERSYS".*;
        e[26] = 2;
        std.mem.writeInt(u16, e[28..30], 1100, .little);
        link(2, 5);
        link(5, 4);
        link(4, 0xFFF);
    }
    fn link(from: usize, to: u12) void {
        const p = disk[SECTOR + from * 3 / 2 ..][0..2];
        const old = std.mem.readInt(u16, p, .little);
        std.mem.writeInt(u16, p, if (from & 1 == 0) old & 0xF000 | to else old & 0xF | @as(u16, to) << 4, .little);
    }
};

test "a file in pieces, and a damaged volume" {
    Fake.make();
    var r: Reader = .{ .read = Fake.read };
    var out: [4 * SECTOR]u8 = undefined;
    try std.testing.expectEqual(1100, try r.load("OSMASTERSYS", &out, Fake.step));
    for ([_]u8{ 2, 5, 4 }, 0..) |c, i| try std.testing.expectEqual(c, out[i * SECTOR]);
    try std.testing.expectError(error.NoFile, r.load("OTHER   SYS", &out, Fake.step));
    try std.testing.expectError(error.TooLong, r.load("OSMASTERSYS", out[0..1200], Fake.step));
    Fake.link(5, 0xFFF); // shorter than the directory says
    r.fat_at = 0;
    try std.testing.expectError(error.Damaged, r.load("OSMASTERSYS", &out, Fake.step));
    Fake.link(5, 0x200); // outside of the volume
    r.fat_at = 0;
    try std.testing.expectError(error.Damaged, r.load("OSMASTERSYS", &out, Fake.step));
    Fake.disk[510] = 0;
    try std.testing.expectError(error.NoVolume, r.load("OSMASTERSYS", &out, Fake.step));
}
