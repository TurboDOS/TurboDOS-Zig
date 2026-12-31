//! `TCPIP.CFG`: one keyword and its value in each line, `;` starts a comment.

const std = @import("std");

pub const Address = [4]u8;

pub const Config = struct {
    address: Address = @splat(0),
    prefix_len: u6 = 24,
    gateway: ?Address = null,
};

pub const Error = error{ UnknownWord, BadAddress, BadMask, BadGateway, NoAddress };

pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.UnknownWord => "expected ADDRESS, MASK or GATEWAY and one value",
        error.BadAddress => "this can't be the address of a machine",
        error.BadMask => "this is not a network mask",
        error.BadGateway => "the gateway must be another machine in the network of ADDRESS",
        error.NoAddress => "ADDRESS is missing",
    };
}

/// `line_no` is the line of an error, or 0 when it is not in one line.
pub fn parse(text: []const u8, line_no: *usize) Error!Config {
    var cfg: Config = .{};
    var address_line: usize = 0;
    var gateway_line: usize = 0;
    line_no.* = 0;
    var lines = std.mem.splitScalar(u8, std.mem.sliceTo(text, 0x1A), '\n');
    while (lines.next()) |raw| {
        line_no.* += 1;
        var words = std.mem.tokenizeAny(u8, std.mem.sliceTo(raw, ';'), " \t\r");
        const key = words.next() orelse continue;
        const value = words.next() orelse return error.UnknownWord;
        if (words.next() != null) return error.UnknownWord;
        if (std.ascii.eqlIgnoreCase(key, "ADDRESS")) {
            cfg.address = parseAddress(value) orelse return error.BadAddress;
            address_line = line_no.*;
        } else if (std.ascii.eqlIgnoreCase(key, "MASK")) {
            const mask = std.mem.readInt(u32, &(parseAddress(value) orelse return error.BadMask), .big);
            const ones = @clz(~mask);
            if (ones == 0 or ones > 30 or mask << @intCast(ones) != 0) return error.BadMask;
            cfg.prefix_len = @intCast(ones);
        } else if (std.ascii.eqlIgnoreCase(key, "GATEWAY")) {
            cfg.gateway = parseAddress(value) orelse return error.BadGateway;
            gateway_line = line_no.*;
        } else return error.UnknownWord;
    }
    line_no.* = address_line;
    if (address_line == 0) return error.NoAddress;
    if (!isHost(cfg.address, cfg.prefix_len)) return error.BadAddress;
    if (cfg.gateway) |g| {
        line_no.* = gateway_line;
        if (!isHost(g, cfg.prefix_len) or std.mem.eql(u8, &g, &cfg.address) or
            network(g, cfg.prefix_len) != network(cfg.address, cfg.prefix_len)) return error.BadGateway;
    }
    return cfg;
}

fn hostMask(prefix_len: u6) u32 {
    return @as(u32, 0xFFFF_FFFF) >> @intCast(prefix_len);
}

fn network(a: Address, prefix_len: u6) u32 {
    return std.mem.readInt(u32, &a, .big) & ~hostMask(prefix_len);
}

fn isHost(a: Address, prefix_len: u6) bool {
    if (a[0] == 0 or a[0] == 127 or a[0] >= 224) return false;
    const host = std.mem.readInt(u32, &a, .big) & hostMask(prefix_len);
    return host != 0 and host != hostMask(prefix_len);
}

fn parseAddress(text: []const u8) ?Address {
    var out: Address = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    for (&out) |*b| {
        const part = parts.next() orelse return null;
        for (part) |ch| if (!std.ascii.isDigit(ch)) return null;
        b.* = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    return if (parts.next() == null) out else null;
}

test "a full file, in any order and case" {
    var line: usize = undefined;
    const cfg = try parse("; my machine\r\nmask 255.255.252.0 ; four\r\n\r\nGATEWAY 10.1.0.1\r\nAddress\t10.1.3.7\r\n\x1Arubbish", &line);
    try std.testing.expectEqual(Config{ .address = .{ 10, 1, 3, 7 }, .prefix_len = 22, .gateway = .{ 10, 1, 0, 1 } }, cfg);
    const plain = try parse("ADDRESS 192.168.0.36", &line);
    try std.testing.expectEqual(Config{ .address = .{ 192, 168, 0, 36 } }, plain);
}

test "mistakes are found, with their line" {
    const cases = [_]struct { []const u8, Error, usize }{
        .{ "", error.NoAddress, 0 },
        .{ "MASK 255.255.255.0", error.NoAddress, 0 },
        .{ "ADDRESS", error.UnknownWord, 1 },
        .{ "\nTELNET 2", error.UnknownWord, 2 },
        .{ "ADDRESS 1.2.3.4 5", error.UnknownWord, 1 },
        .{ "ADDRESS 1.2.3", error.BadAddress, 1 },
        .{ "ADDRESS 1.2.3.4.5", error.BadAddress, 1 },
        .{ "ADDRESS 1.2.3.256", error.BadAddress, 1 },
        .{ "ADDRESS 1.2.3.+4", error.BadAddress, 1 },
        .{ "ADDRESS 1.2..4", error.BadAddress, 1 },
        .{ "ADDRESS 127.0.0.1", error.BadAddress, 1 },
        .{ "ADDRESS 224.0.0.1", error.BadAddress, 1 },
        .{ "MASK 255.255.0.0\nADDRESS 10.1.255.255", error.BadAddress, 2 },
        .{ "ADDRESS 10.1.0.0\nMASK 255.255.0.0", error.BadAddress, 1 },
        .{ "MASK 255.0.255.0", error.BadMask, 1 },
        .{ "MASK 0.0.0.0", error.BadMask, 1 },
        .{ "MASK 255.255.255.255", error.BadMask, 1 },
        .{ "ADDRESS 10.1.0.2\nGATEWAY 10.2.0.1", error.BadGateway, 2 },
        .{ "GATEWAY 10.1.0.2\nADDRESS 10.1.0.2", error.BadGateway, 1 },
        .{ "GATEWAY 10.1.0.255\nADDRESS 10.1.0.2", error.BadGateway, 1 },
    };
    for (cases) |c| {
        var line: usize = undefined;
        try std.testing.expectError(c[1], parse(c[0], &line));
        try std.testing.expectEqual(c[2], line);
    }
}
