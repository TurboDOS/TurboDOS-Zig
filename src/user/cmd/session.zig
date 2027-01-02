const std = @import("std");
const tdos = @import("libtdos");

fn printUsage() void {
    tdos.io.screenLine("Usage:");
    tdos.io.screenLine("  SESSION [LIST]");
    tdos.io.screenLine("  SESSION NEW [SWITCH | ;S]");
    tdos.io.screenLine("  SESSION SWITCH <id>");
    tdos.io.screenLine("  SESSION END <id>");
}

fn parseSessionId(tok: []const u8) ?u16 {
    const id = std.fmt.parseInt(u16, tok, 10) catch return null;
    if (id == 0) return null;
    return id;
}

fn listSessions() usize {
    var list: tdos.tdos.SesCtlList = .{};
    var shown: u16 = 0;
    if (tdos.tdos.sesctlList(&list, 0) != 0) {
        tdos.io.screenLine("SESCTL module unavailable");
        return 1;
    }

    tdos.io.writeLine("  ID  PID  USR  DRV  FOCUS  MODE    STATE");
    while (true) {
        const count = @min(list.count, list.entries.len);
        showEntries(list.entries[0..count]);
        shown += count;
        if (count == 0 or shown >= list.total or tdos.tdos.sesctlList(&list, shown) != 0) return 0;
    }
}

fn showEntries(entries: []const tdos.tdos.SessionEntryInfo) void {
    for (entries) |e| {
        const cur_mark: u8 = if ((e.flags & tdos.tdos.SES_FLAG_CURRENT) != 0) '*' else ' ';
        const drv_ch: u8 = 'A' + @as(u8, @intCast(e.drive & 0x0F));
        const focus: []const u8 = if ((e.flags & tdos.tdos.SES_FLAG_UART_FOCUS) != 0)
            "UART "
        else if ((e.flags & tdos.tdos.SES_FLAG_HELD) != 0)
            "HELD "
        else if (e.transport_kind == 1)
            "PTY  "
        else
            "DET  ";
        const mode: []const u8 = if ((e.flags & tdos.tdos.SES_FLAG_RAW_8BIT) != 0)
            "RAW8  "
        else
            "COOKED";
        const state: []const u8 = if ((e.flags & tdos.tdos.SES_FLAG_EXITING) != 0)
            "EXIT"
        else if ((e.flags & tdos.tdos.SES_FLAG_IN_USER_MODE) != 0)
            "USER"
        else
            "CMD";

        tdos.io.writeFmt("{c} {d:>2}  {d:>3}  {d:>3}   {c}:  {s}  {s}  {s}\r\n", .{
            cur_mark,
            e.id,
            e.pid,
            e.user,
            drv_ch,
            focus,
            mode,
            state,
        });
    }
}

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);

    if (tdos.tdos.sesctlLookup() == null) {
        tdos.io.screenLine("SESCTL module unavailable");
        return 1;
    }

    const tok1 = tdos.args.nextToken(&rest) orelse return listSessions();
    const sp1 = tdos.args.splitOption(tok1);

    if (std.mem.eql(u8, tok1, "/?") or std.ascii.eqlIgnoreCase(tok1, "HELP")) {
        if (tdos.args.nextToken(&rest) != null) {
            printUsage();
            return 1;
        }
        printUsage();
        return 0;
    }

    if (std.ascii.eqlIgnoreCase(tok1, "LIST")) {
        if (tdos.args.nextToken(&rest) != null) {
            printUsage();
            return 1;
        }
        return listSessions();
    }

    if (std.ascii.eqlIgnoreCase(sp1.main, "NEW")) {
        var make_fg = false;
        if (sp1.opt) |opt| {
            if (std.ascii.eqlIgnoreCase(opt, "S")) {
                make_fg = true;
            } else {
                printUsage();
                return 1;
            }
            if (tdos.args.nextToken(&rest) != null) {
                printUsage();
                return 1;
            }
        } else if (tdos.args.nextToken(&rest)) |tok2| {
            if (std.ascii.eqlIgnoreCase(tok2, "SWITCH") or std.ascii.eqlIgnoreCase(tok2, ";S")) {
                make_fg = true;
            } else {
                printUsage();
                return 1;
            }
            if (tdos.args.nextToken(&rest) != null) {
                printUsage();
                return 1;
            }
        }

        const new_id = tdos.tdos.sesctlSpawn(make_fg) orelse {
            tdos.io.screenLine("Failed to start session");
            return 1;
        };
        tdos.io.writeFmt("Session {d} started\r\n", .{new_id});
        return 0;
    }

    if (std.ascii.eqlIgnoreCase(tok1, "SWITCH")) {
        const id_tok = tdos.args.nextToken(&rest) orelse {
            printUsage();
            return 1;
        };
        if (tdos.args.nextToken(&rest) != null) {
            printUsage();
            return 1;
        }
        const id = parseSessionId(id_tok) orelse {
            tdos.io.screenLine("Invalid session ID");
            return 1;
        };
        if (tdos.tdos.sesctlSwitch(id) != 0) {
            tdos.io.screenFmt("Session {d} not found or exiting\r\n", .{id});
            return 1;
        }
        return 0;
    }

    if (std.ascii.eqlIgnoreCase(tok1, "END")) {
        const id_tok = tdos.args.nextToken(&rest) orelse {
            printUsage();
            return 1;
        };
        if (tdos.args.nextToken(&rest) != null) {
            printUsage();
            return 1;
        }
        const id = parseSessionId(id_tok) orelse {
            tdos.io.screenLine("Invalid session ID");
            return 1;
        };
        switch (tdos.tdos.sesctlEnd(id)) {
            0 => {
                tdos.io.writeFmt("Session {d} ended\r\n", .{id});
                return 0;
            },
            1 => {
                tdos.io.screenLine("Cannot end the last active session");
                return 1;
            },
            2 => {
                tdos.io.screenFmt("Session {d} is still exiting (timed out waiting)\r\n", .{id});
                return 1;
            },
            3 => {
                tdos.io.screenLine("Not your session");
                return 1;
            },
            else => {
                tdos.io.screenFmt("Session {d} not found\r\n", .{id});
                return 1;
            },
        }
    }

    printUsage();
    return 1;
}
