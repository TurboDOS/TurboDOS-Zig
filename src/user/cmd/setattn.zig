const std = @import("std");
const tdos = @import("libtdos");

fn printStatus(st: *const tdos.tdos.ConCtlStatus) void {
    const eff = tdos.tdos.ConsoleMode.fromFlags(st.effective_mode);
    const atn_str: []const u8 = if (eff.atn_enable and st.atn_char != 0) "ON" else "OFF";
    const raw_str: []const u8 = if (eff.raw_8bit) "ON" else "OFF";
    if (st.atn_char >= 0x01 and st.atn_char <= 0x1A) {
        const ctl_letter: u8 = st.atn_char + 0x40;
        tdos.io.writeFmt("Attention: {s} (0x{X:0>2} ^{c}), Raw 8-bit: {s}\r\n", .{
            atn_str,
            st.atn_char,
            ctl_letter,
            raw_str,
        });
    } else {
        tdos.io.writeFmt("Attention: {s} (0x{X:0>2}), Raw 8-bit: {s}\r\n", .{
            atn_str,
            st.atn_char,
            raw_str,
        });
    }
}

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);

    var st: tdos.tdos.ConCtlStatus = .{};
    if (tdos.tdos.conctlGetStatus(&st) != 0) {
        tdos.io.screenLine("CONCTL module unavailable");
        return 1;
    }

    const tok = tdos.args.nextToken(&rest) orelse {
        printStatus(&st);
        return 0;
    };

    if (tdos.args.nextToken(&rest) != null) {
        tdos.io.screenLine("Usage: SETATTN [ON | OFF | RAW | 0xXX]");
        return 1;
    }

    if (tok.len >= 3 and (std.mem.startsWith(u8, tok, "0x") or std.mem.startsWith(u8, tok, "0X"))) {
        const ch = std.fmt.parseInt(u8, tok[2..], 16) catch {
            tdos.io.screenLine("Usage: SETATTN [ON | OFF | RAW | 0xXX]");
            return 1;
        };
        if (tdos.tdos.conctlSetAttentionChar(ch) != 0) {
            tdos.io.screenLine("Failed to update attention character");
            return 1;
        }
    } else {
        var mode = tdos.tdos.ConsoleMode.fromFlags(st.session_mode);
        if (std.ascii.eqlIgnoreCase(tok, "ON")) {
            mode.atn_enable = true;
            mode.raw_8bit = false;
        } else if (std.ascii.eqlIgnoreCase(tok, "OFF")) {
            mode.atn_enable = false;
            mode.raw_8bit = false;
        } else if (std.ascii.eqlIgnoreCase(tok, "RAW")) {
            mode.atn_enable = false;
            mode.raw_8bit = true;
        } else {
            tdos.io.screenLine("Usage: SETATTN [ON | OFF | RAW | 0xXX]");
            return 1;
        }

        if (tdos.tdos.conctlSetSessionMode(mode) != 0) {
            tdos.io.screenLine("Failed to update session console mode");
            return 1;
        }
    }

    if (tdos.tdos.conctlGetStatus(&st) != 0) {
        tdos.io.screenLine("CONCTL status query failed");
        return 1;
    }
    printStatus(&st);
    return 0;
}
