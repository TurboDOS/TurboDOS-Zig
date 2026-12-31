//! Program memory that gets its pages when it is first touched.
//!
//! A program area (`tpa_size` from `TPA_START`) is only a range of addresses
//! at first. A page of it is allocated, all zero, when the program touches it
//! (page fault, `touch`) or when the kernel copies to or from it (`ensure`).
//! So the kernel never takes a page fault itself.
//!
//! `Mmu` is the page table code of a CPU, for the address space in use now:
//! - `activeRoot()`, `activeTpaSize()`
//! - `pageAt(va)`: the page at `va` as the kernel sees it, if there is one
//! - `mapFresh(va)`: adds a zeroed page at `va`; false without free memory

const PAGE_SIZE: usize = 4096;

pub const Touch = enum {
    /// There was no page, and there is one now: run the instruction again.
    mapped,
    /// The page was there already, so the fault had another reason.
    present,
    /// Not an address of the program area.
    outside,
    no_memory,
};

pub fn LazyUser(comptime Mmu: type, comptime tpa_start: usize) type {
    return struct {
        /// The address space in which a copy by the kernel found no free memory.
        var starved_root: usize = 0;

        pub fn touch(va: usize) Touch {
            if (va < tpa_start or va - tpa_start >= Mmu.activeTpaSize()) return .outside;
            if (Mmu.pageAt(va) != null) return .present;
            return if (Mmu.mapFresh(va & ~(PAGE_SIZE - 1))) .mapped else .no_memory;
        }

        /// Gives all of a range that `isValidUserRange` has accepted its pages.
        pub fn ensure(user_addr: usize, len: usize) bool {
            if (len == 0) return true;
            var va = user_addr & ~(PAGE_SIZE - 1);
            const last = user_addr + (len - 1);
            while (true) : (va += PAGE_SIZE) {
                if (touch(va) == .no_memory) {
                    starved_root = Mmu.activeRoot();
                    return false;
                }
                if (last - va < PAGE_SIZE) return true;
            }
        }

        /// Clears a valid range. Pages that don't exist yet will be zero anyway.
        pub fn zero(user_addr: usize, len: usize) void {
            var va = user_addr;
            var left = len;
            while (left > 0) {
                const off = va & (PAGE_SIZE - 1);
                const n = @min(left, PAGE_SIZE - off);
                if (Mmu.pageAt(va)) |page| @memset(page[off..][0..n], 0);
                va += n;
                left -= n;
            }
        }

        /// True once after `ensure` failed for the running program.
        pub fn takeStarved() bool {
            if (starved_root == 0 or starved_root != Mmu.activeRoot()) return false;
            starved_root = 0;
            return true;
        }

        /// The address space `root` is gone, and its number can be used again.
        pub fn forget(root: usize) void {
            if (starved_root == root) starved_root = 0;
        }
    };
}

// --- Host unit tests ---

const std = @import("std");

const TestMmu = struct {
    var pages: [8]?*align(PAGE_SIZE) [PAGE_SIZE]u8 = @splat(null);
    var store: [8][PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    var free: usize = 8;
    var root: usize = 1;

    fn index(va: usize) usize {
        return (va - 0x40_0000) / PAGE_SIZE;
    }
    pub fn activeRoot() usize {
        return root;
    }
    pub fn activeTpaSize() usize {
        return 8 * PAGE_SIZE;
    }
    pub fn pageAt(va: usize) ?[*]u8 {
        return if (pages[index(va)]) |p| p else null;
    }
    pub fn mapFresh(va: usize) bool {
        if (free == 0) return false;
        free -= 1;
        store[index(va)] = @splat(0);
        pages[index(va)] = @alignCast(&store[index(va)]);
        return true;
    }
};

test "pages come with the first touch, and only the touched ones" {
    const T = LazyUser(TestMmu, 0x40_0000);
    try std.testing.expectEqual(Touch.outside, T.touch(0x1000));
    try std.testing.expectEqual(Touch.outside, T.touch(0x40_0000 + 8 * PAGE_SIZE));
    try std.testing.expectEqual(Touch.mapped, T.touch(0x40_0000 + 5));
    try std.testing.expectEqual(Touch.present, T.touch(0x40_0FFF));
    try std.testing.expect(TestMmu.pageAt(0x40_1000) == null);

    // Two bytes over a page end need both pages, one byte before it only one.
    try std.testing.expect(T.ensure(0x40_2FFF, 2));
    try std.testing.expect(TestMmu.pageAt(0x40_2000) != null and TestMmu.pageAt(0x40_3000) != null);
    try std.testing.expect(T.ensure(0x40_4FFF, 1));
    try std.testing.expect(TestMmu.pageAt(0x40_5000) == null);

    // `zero` clears what is there and adds nothing.
    TestMmu.store[4] = @splat(0xAA);
    T.zero(0x40_4800, 3 * PAGE_SIZE);
    try std.testing.expect(TestMmu.pageAt(0x40_5000) == null);
    try std.testing.expectEqual(@as(u8, 0xAA), TestMmu.store[4][0x7FF]);
    try std.testing.expectEqual(@as(u8, 0), TestMmu.store[4][0x800]);
    try std.testing.expectEqual(@as(u8, 0), TestMmu.store[4][0xFFF]);

    // Out of memory is reported once, and only in that address space.
    TestMmu.free = 0;
    try std.testing.expectEqual(Touch.no_memory, T.touch(0x40_5000));
    try std.testing.expect(!T.takeStarved());
    try std.testing.expect(!T.ensure(0x40_5000, 4));
    TestMmu.root = 2;
    try std.testing.expect(!T.takeStarved());
    TestMmu.root = 1;
    try std.testing.expect(T.takeStarved() and !T.takeStarved());
    try std.testing.expect(!T.ensure(0x40_5000, 4));
    T.forget(1);
    try std.testing.expect(!T.takeStarved());
}
