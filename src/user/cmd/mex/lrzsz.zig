//! Console file transfer in the manner of lrzsz: the session console is the line.
//!
//! Clean-room commands. GNU lrzsz is GPL, so none of its source is used. The
//! protocols are the ones already in this directory.

const std = @import("std");
const tdos = @import("libtdos");
const disk = @import("disk.zig");
const modem = @import("modem.zig");
const xmodem = @import("xmodem.zig");
const ymodem = @import("ymodem.zig");
const zmodem = @import("zmodem.zig");

const io = tdos.io;

pub const Kind = enum { rz, sz, rx, sx, rb, sb };

const max_names = 16;

pub fn run(kind: Kind) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);

    var overwrite = false;
    var quiet = false;
    var one_k = kind == .sb;
    var names: [max_names][]const u8 = undefined;
    var name_n: usize = 0;
    var name_bufs: [max_names][80]u8 = undefined;

    while (tdos.args.nextToken(&rest)) |tok| {
        const plain = tdos.args.unquote(tok, &name_bufs[@min(name_n, max_names - 1)]) catch {
            io.writeLine("Bad quotes");
            return 1;
        };
        if (plain.len != 0 and plain[0] == '-') {
            if (plain.len == 1 or eql(plain, "-h") or eql(plain, "--help") or eql(plain, "-?")) {
                usage(kind);
                return 0;
            }
            for (plain[1..]) |ch| {
                switch (ch) {
                    'y', 'Y' => overwrite = true,
                    'q', 'Q' => quiet = true,
                    'k', 'K' => one_k = true,
                    'b', 'B', 'c', 'C', 'e', 'E', 'v', 'V' => {},
                    else => {
                        io.writeFmt("Unknown option -{c}\r\n", .{ch});
                        usage(kind);
                        return 1;
                    },
                }
            }
            continue;
        }
        if (name_n == max_names) {
            io.writeLine("Too many names");
            return 1;
        }
        if (plain.len > name_bufs[name_n].len) {
            io.writeLine("The name is too long");
            return 1;
        }
        std.mem.copyForwards(u8, name_bufs[name_n][0..plain.len], plain);
        names[name_n] = name_bufs[name_n][0..plain.len];
        name_n += 1;
    }

    if (needsName(kind) and name_n == 0) {
        usage(kind);
        return 1;
    }

    for (names[0..name_n]) |name| switch (kind) {
        .sz, .sb, .sx => if (!disk.any(name)) {
            io.writeFmt("File {s} not found\r\n", .{name});
            return 1;
        },
        .rx => if (!overwrite and disk.exists(name)) {
            io.writeFmt("{s} is there already. -y replaces it.\r\n", .{name});
            return 1;
        },
        else => {},
    };

    disk.replace = overwrite;
    xmodem.bakfile = false;
    ymodem.bakfile = false;
    zmodem.bakfile = false;
    xmodem.quiet = true;
    ymodem.quiet = true;
    zmodem.quiet = true;
    xmodem.use_1k = one_k;
    ymodem.use_1k = one_k or kind == .sb;
    xmodem.prefer_crc = true;

    if (!quiet) io.writeFmt("{s} ready\r\n", .{label(kind)});

    modem.console_line = true;
    defer modem.console_line = false;
    _ = tdos.tdos.conctlSetProgramMode(.{ .atn_enable = false, .raw_8bit = true, .echo_ctl = false });
    defer _ = tdos.tdos.conctlClearProgramMode();
    modem.flushInput();

    const ok = switch (kind) {
        .rz => zmodem.recvBatch(),
        .sz => zmodem.sendNamed(names[0..name_n]),
        .rb => ymodem.recvBatch(),
        .sb => ymodem.sendNamed(names[0..name_n]),
        .rx => xmodem.recvFile(names[0]),
        .sx => sendXmodem(names[0..name_n]),
    };

    // What the other end still sends must not reach the command line.
    modem.settle();
    _ = tdos.tdos.conctlClearProgramMode();
    modem.console_line = false;
    if (disk.left_out != 0) io.writeFmt("Not replaced: {d} file(s) there already. -y replaces them.\r\n", .{disk.left_out});
    if (!quiet) io.writeFmt("{s} {s}\r\n", .{ label(kind), if (ok) "done" else "failed" });
    return if (ok) 0 else 1;
}

fn sendXmodem(names: []const []const u8) bool {
    var ok = true;
    for (names) |name| {
        ok = xmodem.sendFile(name) and ok;
        if (!ok) break;
    }
    return ok;
}

fn needsName(kind: Kind) bool {
    return kind == .sz or kind == .sx or kind == .rx or kind == .sb;
}

fn label(kind: Kind) []const u8 {
    return switch (kind) {
        .rz => "rz",
        .sz => "sz",
        .rx => "rx",
        .sx => "sx",
        .rb => "rb",
        .sb => "sb",
    };
}

fn usage(kind: Kind) void {
    switch (kind) {
        .rz => io.writeLine("Usage: RZ {-y -q}"),
        .sz => io.writeLine("Usage: SZ {-q} file ..."),
        .rx => io.writeLine("Usage: RX {-y -q -c} file"),
        .sx => io.writeLine("Usage: SX {-q -k} file ..."),
        .rb => io.writeLine("Usage: RB {-y -q}"),
        .sb => io.writeLine("Usage: SB {-q -k} file ..."),
    }
    io.writeLine("The console is the line. -y replaces a file that is already there.");
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}
