//! Function 267: random numbers that nobody can guess, for keys and the like.
//! Module `RNDMGR`.
//!
//! They come from ChaCha8 with a key that is replaced after every use
//! (`std.Random.ChaCha`). The hardware gives the first key, and more is mixed in
//! at every call when it has some. Before the first there are no random numbers:
//! the clock alone is too easy to guess.

const std = @import("std");
const builtin = @import("builtin");
const build_options = if (builtin.is_test) struct {
    pub const has_rndmgr = true;
} else @import("build_options");
const hal = if (builtin.is_test) TestHal else @import("hal");

pub const enabled = build_options.has_rndmgr;

/// Most bytes in one call.
pub const MAX_LEN = 256;

const Generator = std.Random.ChaCha;
var generator: ?Generator = null;

/// Fills `out`. False: the hardware has given nothing yet, or never will.
pub fn fill(out: []u8) bool {
    var fresh: [Generator.secret_seed_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &fresh);
    // All zeros: a device that says it has answered, and has written nothing.
    if (hal.hardwareRandom(&fresh) and !std.mem.allEqual(u8, &fresh, 0)) {
        if (generator) |*g| {
            g.addEntropy(&fresh);
        } else {
            generator = .init(fresh);
            // A copy of a stopped machine may begin with the same bytes.
            generator.?.addEntropy(std.mem.asBytes(&hal.bootEntropy()));
        }
    }
    if (generator) |*g| g.fill(out) else return false;
    return true;
}

const TestHal = struct {
    var next: ?u8 = null;

    fn hardwareRandom(out: *[32]u8) bool {
        @memset(out, next orelse return false);
        return true;
    }

    fn bootEntropy() u32 {
        return 5;
    }
};

test "no random numbers before the hardware has given some, and never the same twice" {
    generator = null;
    var a: [40]u8 = @splat(0);
    var b: [40]u8 = @splat(0);
    TestHal.next = null;
    try std.testing.expect(!fill(&a));
    try std.testing.expectEqual(@as([40]u8, @splat(0)), a);
    TestHal.next = 0;
    try std.testing.expect(!fill(&a));
    TestHal.next = 1;
    try std.testing.expect(fill(&a));
    TestHal.next = null;
    try std.testing.expect(fill(&b));
    try std.testing.expect(!std.mem.eql(u8, &a, &b));

    // The hardware's part counts: the same state with other bytes goes another way.
    const state = generator;
    TestHal.next = 2;
    try std.testing.expect(fill(&a));
    generator = state;
    TestHal.next = 3;
    try std.testing.expect(fill(&b));
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
}
