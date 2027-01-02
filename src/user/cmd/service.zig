//! `SERVICE`: lists, starts and stops the services of this system, and shows
//! what they have written. It lists the drivers in files too, and starts one.

const std = @import("std");
const tdos = @import("libtdos");
const io = tdos.io;
const service = tdos.service;

fn usage() usize {
    io.screenLine("Usage:");
    io.screenLine("  SERVICE");
    io.screenLine("  SERVICE START name");
    io.screenLine("  SERVICE STOP name");
    io.screenLine("  SERVICE RESTART name");
    io.screenLine("  SERVICE LOG {name}");
    return 1;
}

fn list() usize {
    var e: service.Entry = .{};
    if (!service.get(0, &e)) {
        io.writeLine("No services");
        listDrivers();
        return 0;
    }
    io.writeLine("NAME      STATE          TIME  RESTARTS  LAST END                COMMAND");
    var i: usize = 0;
    while (service.get(i, &e)) : (i += 1) {
        var time_buf: [16]u8 = undefined;
        const s = e.seconds;
        const time = if (e.state == .off or e.state == .waiting)
            ""
        else
            std.fmt.bufPrint(&time_buf, "{d}:{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60, s % 60 }) catch "";
        // The list fits on an 80-column line.
        const cmd = e.command();
        io.writeFmt("{s:<8}  {s:<8}  {s:>9}  {d:>8}  {s:<22}  {s}\r\n", .{
            e.name(),
            @tagName(e.state),
            time,
            e.restarts,
            e.why(),
            cmd[0..@min(cmd.len, 15)],
        });
    }
    listDrivers();
    return 0;
}

/// The drivers in files, if the system has looked for any.
fn listDrivers() void {
    var d: service.DriverEntry = .{};
    if (!service.getDriver(0, &d)) return;
    io.writeLine("");
    io.writeLine("DRIVER    VERSION   STATE       DEVICE");
    var i: usize = 0;
    while (service.getDriver(i, &d)) : (i += 1) {
        const version = std.mem.sliceTo(&d.version, 0);
        const state = switch (d.state) {
            .not_needed => "not needed",
            .running => "running",
            .failed => "failed",
            .off => "off",
            _ => "?",
        };
        const whole = std.mem.sliceTo(&d.text, 0);
        // What the device is. Its address and so on are in the log.
        const text = if (d.state == .running) std.mem.sliceTo(whole, ',') else whole;
        io.writeFmt("{s}  {s:<8}  {s:<10}  ", .{ &d.name, version, state });
        if (d.vendor != 0) io.writeFmt("{x:0>4}:{x:0>4} ", .{ d.vendor, d.device });
        io.writeFmt("{s}\r\n", .{text[0..@min(text.len, 37)]});
    }
}

fn find(name: []const u8, out: *service.Entry) ?usize {
    var i: usize = 0;
    while (service.get(i, out)) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(out.name(), name)) return i;
    }
    return null;
}

fn findDriver(name: []const u8, out: *service.DriverEntry) ?usize {
    var i: usize = 0;
    while (service.getDriver(i, out)) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, &out.name, " "), name)) return i;
    }
    return null;
}

fn startDriver(index: usize, d: *service.DriverEntry) usize {
    const name = std.mem.trimEnd(u8, &d.name, " ");
    switch (service.startDriver(index)) {
        .ok => {},
        .not_privileged => {
            io.screenLine("Privileged users only");
            return 1;
        },
        .already => {
            io.screenFmt("{s} is already running\r\n", .{name});
            return 1;
        },
        else => {
            io.writeLine("No device needs a driver now");
            return 1;
        },
    }
    // It can have to wait for the device.
    for (0..50) |_| {
        _ = tdos.sys.pDelay(5);
        if (!service.getDriver(index, d)) break;
        const text = std.mem.sliceTo(&d.text, 0);
        switch (d.state) {
            .running => io.writeFmt("{s}: {s}\r\n", .{ name, text }),
            .failed => {
                io.screenFmt("{s} failed: {s}\r\n", .{ name, text });
                return 1;
            },
            else => continue,
        }
        return 0;
    }
    io.screenFmt("{s} fits no device\r\n", .{name});
    return 1;
}

fn control(op: service.Operation, index: usize, e: *service.Entry) usize {
    const name = e.name();
    switch (service.control(op, index)) {
        .ok => {},
        .not_privileged => {
            io.screenLine("Privileged users only");
            return 1;
        },
        .already => {
            io.screenFmt("{s} is {s}\r\n", .{ name, if (op == .stop) "not running" else "already running" });
            return 1;
        },
        .timeout => {
            io.screenFmt("{s} has not ended yet\r\n", .{name});
            return 1;
        },
        else => {
            io.screenFmt("Can't {s} {s} now\r\n", .{ @tagName(op), name });
            return 1;
        },
    }
    if (op == .stop) {
        io.writeFmt("{s} stopped\r\n", .{name});
        return 0;
    }

    // Look for a second, so that a command that fails at once is reported here.
    var after: service.Entry = .{};
    for (0..25) |_| {
        _ = tdos.sys.pDelay(2);
        _ = service.get(index, &after);
        switch (after.state) {
            .ended => {
                io.writeFmt("{s} started and ended\r\n", .{name});
                return 0;
            },
            .failed, .pausing => {
                io.screenFmt("{s} failed: {s}\r\n", .{ name, after.why() });
                return 1;
            },
            else => {},
        }
    }
    if (after.state == .waiting) {
        var dep: service.Entry = .{};
        const known = after.after != 0xFF and service.get(after.after, &dep);
        io.writeFmt("{s} waits for {s}\r\n", .{ name, if (known) dep.name() else "the server" });
    } else {
        io.writeFmt("{s} started\r\n", .{name});
    }
    return 0;
}

/// What the manager has written about a driver.
fn showDriverLog(name: []const u8) usize {
    var pos: u32 = 0;
    var buf: [128]u8 = undefined;
    var line: [200]u8 = undefined;
    var n: usize = 0;
    while (true) {
        const part = service.readLog(service.MANAGER_LOG, &pos, &buf) orelse return 1;
        if (part.len == 0) return 0;
        for (part) |ch| switch (ch) {
            '\r' => {},
            '\n' => {
                if (std.ascii.findIgnoreCase(line[0..n], name) != null) io.writeLine(line[0..n]);
                n = 0;
            },
            else => if (n < line.len) {
                line[n] = if (ch >= ' ' and ch <= '~') ch else '.';
                n += 1;
            },
        };
    }
}

/// Only text and line ends reach the terminal: a log can hold bytes that came
/// over a network, and those must not control it.
fn showLog(index: u8) usize {
    var pos: u32 = 0;
    var buf: [128]u8 = undefined;
    var at_start = true;
    while (true) {
        const part = service.readLog(index, &pos, &buf) orelse return 1;
        if (part.len == 0) break;
        for (part) |ch| {
            switch (ch) {
                0x20...0x7E, '\t', '\r', '\n' => io.writeByte(ch),
                0x07, 0x08 => continue,
                else => io.writeByte('.'),
            }
            at_start = (ch == '\n');
        }
    }
    if (!at_start) io.writeLine("");
    return 0;
}

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);

    if (!service.available()) {
        io.screenLine("SVCCTL module unavailable");
        return 1;
    }

    const verb = tdos.args.nextToken(&rest) orelse return list();
    const name = tdos.args.nextToken(&rest);
    if (tdos.args.nextToken(&rest) != null) return usage();

    const is_log = std.ascii.eqlIgnoreCase(verb, "LOG");
    const op: ?service.Operation = for ([_]service.Operation{ .start, .stop, .restart }) |o| {
        if (std.ascii.eqlIgnoreCase(verb, @tagName(o))) break o;
    } else null;
    if (!is_log and op == null) return usage();
    if (is_log and name == null) return showLog(service.MANAGER_LOG);

    var entry: service.Entry = .{};
    const index = find(name orelse return usage(), &entry) orelse {
        var d: service.DriverEntry = .{};
        const i = findDriver(name.?, &d) orelse {
            io.screenFmt("{s} is not a service\r\n", .{name.?});
            return 1;
        };
        if (is_log) return showDriverLog(name.?);
        if (op == .start) return startDriver(i, &d);
        io.screenLine("A driver runs until the system stops");
        return 1;
    };
    return if (op) |o| control(o, index, &entry) else showLog(@intCast(index));
}
