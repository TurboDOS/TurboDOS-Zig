//! Step 1.4 Network Requests (`msgfmt` / `netmgr` / `netreq`) live `tdfsd` self-test (`-Dtest_netreq=true`).
//!
//! Verifies on both RV64 and RV32 against a private `tdfsd -t`:
//! 1. Lists multiple files on test `A:` via `C-17` (Search First) and `C-18` (Search Next).
//! 2. Creates (`C-22`), writes 128 bytes (`C-21`), closes (`C-16`), re-opens (`C-15`),
//!    reads back (`C-20`), verifies exact payload + `fcb[0]` drive byte preservation,
//!    and deletes (`C-19`).
//! 3. Calls `T-0` (`resetSession`) confirming `FCD_LAST` closes session cleanly in `tdfsd`.
//! 4. Injects simulated incoming request packet (without `FCD_REPLY`) to verify
//!    `netmgr` produces exact `NOSVC` reply (`FCD_REPLY` set, `FCD_CONT` clear, `AL = 0xFF`)
//!    and sends it over the live link.
//! 5. Process 1 opens a file (1 server on list), 20 short-lived processes each run `T-10`
//!    and exit cleanly (verifying `dspchr` exit hook frees `Session` slots without
//!    leaking or clobbering Process 1's session), then Process 1 sends `T-0` cleanly.
//! 6. 6 dropped TX copies of `T-10` (`error.PeerCrashed`), then immediate `T-10` retry
//!    succeeds on the first try with `unmatched_replies == 0`.

const std = @import("std");
const hal = @import("hal");
const sysgen_par = @import("sysgen_par.zig");
const dspchr = @import("dspchr.zig");
const link_v3 = @import("link_v3.zig");
const msgfmt = @import("msgfmt.zig");
const netmgr = @import("netmgr.zig");
const netreq = @import("netreq.zig");

fn printFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch "<fmt overflow>";
    hal.consoleWrite(s);
}

fn require(cond: bool, msg: []const u8) void {
    if (!cond) {
        hal.consoleWrite("\r\nNETREQ_TEST_FAIL: ");
        hal.consoleWrite(msg);
        hal.consoleWrite("\r\n");
        @panic(msg);
    }
}

fn extractEntryName(dma: *const [128]u8, slot: u8) [11]u8 {
    var name: [11]u8 = undefined;
    const off = @as(usize, slot) * 32 + 1;
    for (0..11) |i| {
        name[i] = dma[off + i] & 0x7F;
    }
    return name;
}

fn initFcb(drv_byte: u8, name11: *const [11]u8) [36]u8 {
    var fcb: [36]u8 = @splat(0);
    fcb[0] = drv_byte;
    @memcpy(fcb[1..12], name11);
    return fcb;
}

var short_t10_done: dspchr.Semaphore = dspchr.Semaphore.init(0);
var short_t10_ok: bool = false;

fn shortT10Proc(_: usize) callconv(.c) void {
    var regs: netreq.Regs = .{ .cl = 10 };
    netreq.callTFunction(&regs, null, null, null) catch {
        short_t10_ok = false;
        short_t10_done.signal();
        return;
    };
    short_t10_ok = (regs.al == 0);
    short_t10_done.signal();
}

pub fn runnerProc(_: usize) callconv(.c) void {
    require(hal.linkAvailable(), "virtio-net device not found");

    const cfg = sysgen_par.readConfig();
    link_v3.init(.{
        .par_node = cfg.cktast[0].addr,
        .default_peer_node = cfg.defdid,
    });
    link_v3.start();

    var waited: u32 = 0;
    while (!link_v3.isUp() and waited < 500) : (waited += 1) {
        dspchr.delay(1);
    }
    require(link_v3.isUp(), "HELLO v3 handshake timed out");

    netmgr.init();
    netmgr.start();
    netreq.init();

    const my_node = link_v3.myNode();
    const peer_node = link_v3.peerNode();
    printFmt("NETREQ_TEST: link up (node=0x{x:0>4}, peer=0x{x:0>4})\r\n", .{ my_node, peer_node });

    // [1/4] C-17 Search First + C-18 Search Next across multiple files on A:.
    var srch_fcb = initFcb(1, "???????????");
    var dma: [128]u8 = @splat(0);
    var regs: netreq.Regs = .{ .cl = 17 };

    netreq.callCFunction(&regs, &srch_fcb, null, &dma) catch |err| {
        printFmt("C-17 failed: {s}\r\n", .{@errorName(err)});
        require(false, "C-17 callCFunction failed");
    };
    require(srch_fcb[0] == 1, "C-17 modified fcb[0]");
    require(regs.al <= 3, "C-17 returned no files");

    var saw_alpha = false;
    var saw_beta = false;
    var saw_hello = false;
    var found_count: usize = 0;

    while (regs.al <= 3) {
        found_count += 1;
        const name = extractEntryName(&dma, regs.al);
        if (std.mem.eql(u8, &name, "ALPHA   TXT")) saw_alpha = true;
        if (std.mem.eql(u8, &name, "BETA    BIN")) saw_beta = true;
        if (std.mem.eql(u8, &name, "HELLO   TXT")) saw_hello = true;

        regs = .{ .cl = 18 };
        netreq.callCFunction(&regs, &srch_fcb, null, &dma) catch |err| {
            printFmt("C-18 failed: {s}\r\n", .{@errorName(err)});
            require(false, "C-18 callCFunction failed");
        };
        require(srch_fcb[0] == 1, "C-18 modified fcb[0]");
    }
    require(regs.al == 0xFF, "expected C-18 end-of-search 0xFF");
    require(found_count >= 3 and saw_alpha and saw_beta and saw_hello, "missing expected files in C-17/C-18 listing");
    printFmt("NETREQ_TEST: [1/6] C-17/C-18 directory listing PASS (count={d})\r\n", .{found_count});

    // [2/6] C-22 Make -> C-21 Write -> C-16 Close -> C-15 Open -> C-20 Read -> C-19 Delete.
    // Use fcb[0] = 0 (current drive A:) to verify fcb[0] drive byte preservation across replies!
    netreq.setCurrentDrive(0) catch require(false, "setCurrentDrive failed");
    var wr_fcb = initFcb(0, "WRTEST  DAT");
    regs = .{ .cl = 22 };
    netreq.callCFunction(&regs, &wr_fcb, null, null) catch |err| {
        printFmt("C-22 failed: {s}\r\n", .{@errorName(err)});
        require(false, "C-22 Make failed");
    };
    require(regs.al == 0, "C-22 Make returned non-zero AL");
    require(wr_fcb[0] == 0, "C-22 modified fcb[0]");

    var tx_rec: [128]u8 = undefined;
    for (&tx_rec, 0..) |*b, i| {
        b.* = @truncate((i * 7 + 0x35) & 0xFF);
    }
    regs = .{ .cl = 21 };
    netreq.callCFunction(&regs, &wr_fcb, &tx_rec, null) catch |err| {
        printFmt("C-21 failed: {s}\r\n", .{@errorName(err)});
        require(false, "C-21 Write failed");
    };
    require(regs.al == 0, "C-21 Write returned non-zero AL");
    require(wr_fcb[0] == 0, "C-21 modified fcb[0]");

    regs = .{ .cl = 16 };
    netreq.callCFunction(&regs, &wr_fcb, null, null) catch |err| {
        printFmt("C-16 failed: {s}\r\n", .{@errorName(err)});
        require(false, "C-16 Close failed");
    };
    require(regs.al == 0, "C-16 Close returned non-zero AL");
    require(wr_fcb[0] == 0, "C-16 modified fcb[0]");

    var rd_fcb = initFcb(0, "WRTEST  DAT");
    regs = .{ .cl = 15 };
    netreq.callCFunction(&regs, &rd_fcb, null, null) catch |err| {
        printFmt("C-15 failed: {s}\r\n", .{@errorName(err)});
        require(false, "C-15 Open failed");
    };
    require(regs.al == 0, "C-15 Open returned non-zero AL");
    require(rd_fcb[0] == 0, "C-15 modified fcb[0]");

    var rx_rec: [128]u8 = @splat(0);
    regs = .{ .cl = 20 };
    netreq.callCFunction(&regs, &rd_fcb, null, &rx_rec) catch |err| {
        printFmt("C-20 failed: {s}\r\n", .{@errorName(err)});
        require(false, "C-20 Read failed");
    };
    require(regs.al == 0, "C-20 Read returned non-zero AL");
    require(rd_fcb[0] == 0, "C-20 modified fcb[0]");
    require(std.mem.eql(u8, &tx_rec, &rx_rec), "C-20 readback data mismatch");

    regs = .{ .cl = 16 };
    netreq.callCFunction(&regs, &rd_fcb, null, null) catch require(false, "C-16 close after read failed");
    require(regs.al == 0, "C-16 close after read non-zero");

    var del_fcb = initFcb(0, "WRTEST  DAT");
    regs = .{ .cl = 19 };
    netreq.callCFunction(&regs, &del_fcb, null, null) catch |err| {
        printFmt("C-19 failed: {s}\r\n", .{@errorName(err)});
        require(false, "C-19 Delete failed");
    };
    require(regs.al == 0, "C-19 Delete returned non-zero AL");
    require(del_fcb[0] == 0, "C-19 modified fcb[0]");

    var check_fcb = initFcb(0, "WRTEST  DAT");
    regs = .{ .cl = 15 };
    netreq.callCFunction(&regs, &check_fcb, null, null) catch require(false, "C-15 verify delete failed");
    require(regs.al == 0xFF, "deleted file still opened");
    hal.consoleWrite("NETREQ_TEST: [2/6] C-22/C-21/C-16/C-15/C-20/C-19 file lifecycle PASS\r\n");

    // [3/6] T-10 Get Date/Time + T-0 resetSession (FCD_LAST).
    regs = .{ .cl = 10 };
    netreq.callTFunction(&regs, null, null, null) catch |err| {
        printFmt("T-10 failed: {s}\r\n", .{@errorName(err)});
        require(false, "T-10 failed");
    };
    require(regs.al == 0, "T-10 returned non-zero AL");

    const sess_p1 = netreq.currentSession() catch @panic("currentSession failed");
    require(sess_p1.server_count == 1, "expected 1 contacted server before T-0");
    netreq.resetSession() catch |err| {
        printFmt("T-0 resetSession failed: {s}\r\n", .{@errorName(err)});
        require(false, "T-0 resetSession failed");
    };
    require(sess_p1.server_count == 0, "server list not cleared after T-0");
    hal.consoleWrite("NETREQ_TEST: [3/6] T-10 & T-0 resetSession (FCD_LAST) PASS\r\n");

    // [4/6] Simulated incoming request (without FCD_REPLY) -> NOSVC reply.
    var sim_req: link_v3.DataMsg = .{ .len = 19 };
    sim_req.data[0] = 19;
    sim_req.data[1] = @truncate(my_node);
    sim_req.data[2] = @truncate(my_node >> 8);
    sim_req.data[3] = 33; // MSGPID
    sim_req.data[4] = @truncate(peer_node);
    sim_req.data[5] = @truncate(peer_node >> 8);
    sim_req.data[6] = @truncate(peer_node);
    sim_req.data[7] = @truncate(peer_node >> 8);
    sim_req.data[8] = 33; // MSGOPR
    sim_req.data[9] = 0; // MSGLVL
    sim_req.data[10] = msgfmt.FCD_FIRST | msgfmt.FCD_CONT; // 0x05, FCD_REPLY clear
    sim_req.data[11] = 0x12; // AL
    sim_req.data[12] = 10; // CL
    sim_req.data[18] = msgfmt.USR_TFN;

    var nosvc_out: [msgfmt.MSG_MAX_LEN]u8 = undefined;
    const nosvc_len = netmgr.handleIncomingForTest(.{ .data = sim_req }, null, &nosvc_out) orelse
        @panic("netmgr did not emit NOSVC reply");
    require(nosvc_len == 19, "NOSVC len != 19");
    require((nosvc_out[10] & msgfmt.FCD_REPLY) != 0, "NOSVC missing FCD_REPLY");
    require((nosvc_out[10] & msgfmt.FCD_CONT) == 0, "NOSVC did not clear FCD_CONT");
    require(nosvc_out[11] == 0xFF, "NOSVC AL != 0xFF");
    const out_did: u16 = @as(u16, nosvc_out[1]) | (@as(u16, nosvc_out[2]) << 8);
    const out_sid: u16 = @as(u16, nosvc_out[4]) | (@as(u16, nosvc_out[5]) << 8);
    require(out_did == peer_node and out_sid == my_node, "NOSVC did/sid swap mismatch");

    // Allow link_v3 to flush & receive ACK for the NOSVC frame so tdfsd -t traces it.
    dspchr.delay(10);

    require(netmgr.stats().rx_requests_nosvc >= 1, "expected rx_requests_nosvc >= 1");
    hal.consoleWrite("NETREQ_TEST: [4/6] NOSVC incoming request bounce PASS\r\n");

    // [5/6] Session exit-hook release: Process 1 opens a file (1 server on list),
    // 20 short-lived processes each run T-10 and exit cleanly, and Process 1 STILL
    // has its server on its list and sends T-0 cleanly.
    var hello_fcb = initFcb(1, "HELLO   TXT");
    regs = .{ .cl = 15 };
    netreq.callCFunction(&regs, &hello_fcb, null, null) catch |err| {
        printFmt("HELLO.TXT C-15 failed: {s}\r\n", .{@errorName(err)});
        require(false, "HELLO.TXT C-15 failed");
    };
    require(regs.al == 0, "HELLO.TXT C-15 returned non-zero AL");
    require(sess_p1.server_count == 1, "Process 1 expected 1 server after C-15");

    var child_i: usize = 0;
    while (child_i < 20) : (child_i += 1) {
        short_t10_ok = false;
        _ = dspchr.createProcess("short_t10", shortT10Proc, 0) catch
            @panic("failed to create short_t10 process");
        short_t10_done.wait();
        require(short_t10_ok, "short-lived process T-10 failed");
    }

    require(netreq.activeSessionCount() == 1, "short-lived process sessions leaked");
    require(sess_p1.server_count == 1, "Process 1 lost its server after 20 short-lived processes");
    require(sess_p1.servers[0].did == peer_node, "Process 1 server DID mismatch");

    netreq.resetSession() catch |err| {
        printFmt("Process 1 post-20-exit T-0 failed: {s}\r\n", .{@errorName(err)});
        require(false, "Process 1 post-20-exit T-0 failed");
    };
    require(sess_p1.server_count == 0, "Process 1 server list not cleared after T-0");
    hal.consoleWrite("NETREQ_TEST: [5/6] Session exit-hook release (20 short procs) PASS\r\n");

    // [6/6] Stale peer_crashed epoch guard: 6 dropped TX copies of T-10 -> PeerCrashed,
    // then immediately retry T-10 and verify it succeeds on the first try with unmatched_replies == 0.
    const unmatched_before = netmgr.stats().unmatched_replies;
    require(unmatched_before == 0, "expected unmatched_replies == 0 before retry test");

    link_v3.debug_drop_next_tx_count = 6;
    regs = .{ .cl = 10 };
    if (netreq.callTFunction(&regs, null, null, null)) |_| {
        require(false, "expected error.PeerCrashed after 6 dropped TX copies");
    } else |err| {
        require(err == error.PeerCrashed, "expected error.PeerCrashed on 6 dropped TX copies");
    }

    // Immediate retry with zero delay: stale peer_crashed event must NOT abort this mailbox!
    regs = .{ .cl = 10 };
    netreq.callTFunction(&regs, null, null, null) catch |err| {
        printFmt("Immediate T-10 retry failed: {s}\r\n", .{@errorName(err)});
        require(false, "immediate T-10 retry failed");
    };
    require(regs.al == 0, "immediate T-10 retry returned non-zero AL");
    require(netmgr.stats().unmatched_replies == 0, "expected unmatched_replies == 0 after retry");

    netreq.resetSession() catch require(false, "final T-0 resetSession failed");
    require(dspchr.checkAllStacks(), "stack canary corrupted");
    hal.consoleWrite("NETREQ_TEST: [6/6] Stale peer_crashed retry guard PASS\r\n");
    hal.consoleWrite("NETREQ_TEST_PASS\r\n");
    hal.shutdown();
}
