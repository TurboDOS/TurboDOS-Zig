//! Our own stand-in for the check library that zmoltcp uses (zirakzigil). Its
//! proofs run only in zmoltcp's own test runs; here each check is an ordinary
//! assertion, or nothing. See third_party/zmoltcp/SOURCE.md.

const std = @import("std");

pub const ghost = false;

pub fn Ghost(comptime T: type) type {
    return if (ghost) T else void;
}

pub fn requireAssurance(comptime _: type, comptime _: anytype) void {}

pub fn governed(comptime T: type) type {
    return T;
}

pub inline fn requires(ok: bool) void {
    std.debug.assert(ok);
}

pub inline fn invariant(ok: bool) void {
    std.debug.assert(ok);
}

pub inline fn assume(ok: bool) void {
    std.debug.assert(ok);
}

pub inline fn decreases(_: anytype) void {}

pub inline fn ensures(value: anytype, ok: bool) @TypeOf(value) {
    std.debug.assert(ok);
    return value;
}
