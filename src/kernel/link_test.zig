//! Step 1.3 Link Protocol v3 + VirtIO-NET live `tdfsd` self-test (`-Dtest_link=true`).
//!
//! Verifies on both RV64 and RV32 against a private `tdfsd`:
//! 1. Modern VirtIO-MMIO v2 MAC discovery + `HELLO` v3 dynamic node assignment (0x0120..0x01FE).
//! 2. Real TurboDOS `T-10` (get date/time) & `C-17` (search first) `DATA` exchange + piggybacked ACK.
//! 3. Simulated dropped TX/RX frame retry recovery (500 ms timer, zero error).
//! 4. 6 lost TX copies (`PeerCrashed`) + exact same `T-10` request recovery.
//! 5. Keepalive `PING`/`PONG` soak driven by host test script (`SOAK_SECONDS`).
//! 6. `SIGSTOP`/`SIGCONT` pause (~10 s) of `tdfsd` + exact same `T-10` request recovery.
//! 7. Live `tdfsd` kill & restart recovery (`PeerRestarted` + fresh `HELLO` + `T-10`).

const std = @import("std");
const hal = @import("hal");
const sysgen_par = @import("sysgen_par.zig");
const dspchr = @import("dspchr.zig");
const link_v3 = @import("link_v3.zig");

fn printFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch "<fmt overflow>";
    hal.consoleWrite(s);
}

fn require(cond: bool, msg: []const u8) void {
    if (!cond) {
        hal.consoleWrite("\r\nLINK_TEST_FAIL: ");
        hal.consoleWrite(msg);
        hal.consoleWrite("\r\n");
        @panic(msg);
    }
}

fn buildT10GetDateTime(my_node: u16, peer_node: u16) [19]u8 {
    var msg: [19]u8 = @splat(0);
    msg[0] = 19; // MSGLEN
    msg[1] = @truncate(peer_node); // MSGDID lo
    msg[2] = @truncate(peer_node >> 8); // MSGDID hi
    msg[3] = 1; // MSGPID
    msg[4] = @truncate(my_node); // MSGSID lo
    msg[5] = @truncate(my_node >> 8); // MSGSID hi
    msg[6] = @truncate(my_node); // MSGOID lo
    msg[7] = @truncate(my_node >> 8); // MSGOID hi
    msg[8] = 1; // MSGOPR
    msg[9] = 0; // MSGLVL
    msg[10] = 0x01; // MSGFCD: FCD_FIRST
    msg[11] = 0; // AL
    msg[12] = 10; // CL = T-10 get date/time
    msg[18] = 0x20; // M_USR: user 0, T-function bit (bit 5)
    return msg;
}

fn buildC17SearchFirst(my_node: u16, peer_node: u16) [56]u8 {
    var msg: [56]u8 = @splat(0);
    msg[0] = 56; // MSGLEN (19 + 37 FCB)
    msg[1] = @truncate(peer_node); // MSGDID
    msg[2] = @truncate(peer_node >> 8);
    msg[3] = 2; // MSGPID
    msg[4] = @truncate(my_node); // MSGSID
    msg[5] = @truncate(my_node >> 8);
    msg[6] = @truncate(my_node); // MSGOID
    msg[7] = @truncate(my_node >> 8);
    msg[8] = 2; // MSGOPR
    msg[9] = 0; // MSGLVL
    msg[10] = 0x01 | 0x68; // FCD_FIRST | FCD_RQFCB | FCD_RPFCB | FCD_RPREC (MSGFMT C-17)
    msg[11] = 0; // AL
    msg[12] = 17; // CL = C-17 search first
    msg[18] = 0x00; // M_USR: user 0, C-function
    // 37-byte FCB starting at offset 19 (M_FCB):
    // byte 0 = drive (1 = A:), bytes 1..11 = "???????????", byte 36 = COMPAT (0x80)
    msg[19] = 1;
    @memset(msg[20..31], '?');
    msg[55] = 0x80;
    return msg;
}

fn waitDataReply(expected_my_node: u16, expected_peer_node: u16, saw_restart: *bool) link_v3.DataMsg {
    while (true) {
        const ev = link_v3.nextEvent();
        switch (ev) {
            .data => |d| {
                require(d.len >= link_v3.MIN_TURBODOS_HDR, "short DATA reply");
                const did: u16 = @as(u16, d.data[1]) | (@as(u16, d.data[2]) << 8);
                const sid: u16 = @as(u16, d.data[4]) | (@as(u16, d.data[5]) << 8);
                const fcd = d.data[10];
                require((fcd & 0x80) != 0, "expected FCD_REPLY bit");
                require(did == expected_my_node, "reply MSGDID mismatch");
                require(sid == expected_peer_node, "reply MSGSID mismatch");
                return d;
            },
            .peer_restarted => {
                saw_restart.* = true;
                require(false, "unexpected peer_restarted during DATA exchange");
            },
            .peer_crashed => require(false, "unexpected peer_crashed during DATA exchange"),
            .unreach => {},
        }
    }
}

fn containsBytes(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

pub fn runnerProc(_: usize) callconv(.c) void {
    require(hal.linkAvailable(), "virtio-net device not found");
    const mac = hal.linkMac();
    printFmt("LINK_TEST: MAC={x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\r\n", .{
        mac[0], mac[1], mac[2], mac[3], mac[4], mac[5],
    });

    const cfg = sysgen_par.readConfig();
    link_v3.init(.{
        .par_node = cfg.cktast[0].addr,
        .default_peer_node = cfg.defdid,
    });
    link_v3.start();

    // [1/7] Wait for HELLO v3 handshake & dynamic node assignment (0x0120..0x01FE).
    var waited: u32 = 0;
    while (!link_v3.isUp() and waited < 500) : (waited += 1) {
        dspchr.delay(1);
    }
    require(link_v3.isUp(), "HELLO v3 handshake timed out");

    const my_node = link_v3.myNode();
    const peer_node = link_v3.peerNode();
    require(my_node >= 0x0120 and my_node <= 0x01FE, "assigned node outside 0x0120..0x01FE");
    require(peer_node == 0x0101, "expected peer node 0x0101");
    printFmt("LINK_TEST: [1/7] HELLO v3 handshake & assign: PASS (node=0x{x:0>4}, peer=0x{x:0>4})\r\n", .{
        my_node,
        peer_node,
    });

    var saw_restart = false;

    // [2/7] Real TurboDOS T-10 and C-17 DATA exchange + piggybacked ACK.
    const t10_req = buildT10GetDateTime(my_node, peer_node);
    link_v3.sendData(&t10_req) catch |err| {
        printFmt("T-10 sendData failed: {s}\r\n", .{@errorName(err)});
        require(false, "T-10 sendData failed");
    };
    const t10_rep = waitDataReply(my_node, peer_node, &saw_restart);
    require(t10_rep.len == 19, "T-10 reply length != 19");

    const c17_req = buildC17SearchFirst(my_node, peer_node);
    link_v3.sendData(&c17_req) catch |err| {
        printFmt("C-17 sendData failed: {s}\r\n", .{@errorName(err)});
        require(false, "C-17 sendData failed");
    };
    const c17_rep = waitDataReply(my_node, peer_node, &saw_restart);
    require(c17_rep.len == 184, "C-17 reply length != 184");
    require(c17_rep.data[11] != 0xFF, "C-17 search did not find HELLO.TXT");
    require(containsBytes(c17_rep.data[56..184], "HELLO   TXT"), "C-17 record missing HELLO   TXT");

    const st_after_data = link_v3.stats();
    require(st_after_data.piggy_acks_recv >= 1, "expected piggybacked ACK from tdfsd");
    printFmt("LINK_TEST: [2/7] TurboDOS T-10 & C-17 DATA exchange: PASS (piggy_rx={d})\r\n", .{
        st_after_data.piggy_acks_recv,
    });

    // [3/7] Simulated dropped TX (2 frames) and dropped RX (1 frame) recovery.
    link_v3.debug_drop_next_tx_count = 2;
    link_v3.sendData(&t10_req) catch |err| {
        printFmt("Dropped-TX T-10 sendData failed: {s}\r\n", .{@errorName(err)});
        require(false, "dropped-TX T-10 failed");
    };
    const tx_drop_rep = waitDataReply(my_node, peer_node, &saw_restart);
    require(tx_drop_rep.len == 19, "dropped-TX T-10 reply len mismatch");

    const st_after_tx_drop = link_v3.stats();
    require(st_after_tx_drop.debug_dropped_tx == 2, "expected 2 dropped TX frames");
    require(st_after_tx_drop.tx_retries >= 2, "expected >= 2 TX retries after drop");

    link_v3.debug_drop_next_rx_count = 1;
    link_v3.sendData(&t10_req) catch |err| {
        printFmt("Dropped-RX T-10 sendData failed: {s}\r\n", .{@errorName(err)});
        require(false, "dropped-RX T-10 failed");
    };
    const rx_drop_rep = waitDataReply(my_node, peer_node, &saw_restart);
    require(rx_drop_rep.len == 19, "dropped-RX T-10 reply len mismatch");

    const st_after_rx_drop = link_v3.stats();
    require(st_after_rx_drop.debug_dropped_rx == 1, "expected 1 dropped RX frame");
    printFmt("LINK_TEST: [3/7] Dropped TX/RX frame retry recovery: PASS (retries={d}, drop_tx={d}, drop_rx={d})\r\n", .{
        st_after_rx_drop.tx_retries,
        st_after_rx_drop.debug_dropped_tx,
        st_after_rx_drop.debug_dropped_rx,
    });

    // [4/7] 6 lost TX copies (PeerCrashed) + exact same T-10 request recovery.
    link_v3.debug_drop_next_tx_count = 6;
    if (link_v3.sendData(&t10_req)) |_| {
        require(false, "expected error.PeerCrashed after 6 lost TX copies");
    } else |err| {
        require(err == error.PeerCrashed, "expected error.PeerCrashed after 6 lost TX copies");
    }
    const crash_ev = link_v3.nextEvent();
    switch (crash_ev) {
        .peer_crashed => |ev| require(ev.node == peer_node, "peer_crashed node mismatch"),
        else => require(false, "expected peer_crashed event after 6 lost TX copies"),
    }
    require(link_v3.isUp(), "link should remain up after 6-send TX timeout");
    link_v3.sendData(&t10_req) catch |err| {
        printFmt("Post-6-drop T-10 sendData failed: {s}\r\n", .{@errorName(err)});
        require(false, "post-6-drop T-10 failed");
    };
    const post_crash_rep = waitDataReply(my_node, peer_node, &saw_restart);
    require(post_crash_rep.len == 19, "post-6-drop T-10 reply len mismatch");
    printFmt("LINK_TEST: [4/7] 6 lost TX copies (PeerCrashed) + same T-10 recovery: PASS (drop_tx={d})\r\n", .{
        link_v3.stats().debug_dropped_tx,
    });

    // [5/7] Keepalive PING/PONG soak until host sends 'C' on UART.
    const crashes_before_soak = link_v3.stats().peer_crashes;
    const pings_before_soak = link_v3.stats().pings_sent;
    hal.consoleWrite("LINK_TEST: READY_FOR_SOAK\r\n");
    while (true) {
        if (link_v3.tryNextEvent()) |ev| {
            switch (ev) {
                .peer_crashed => require(false, "peer_crashed during keepalive soak"),
                .peer_restarted => saw_restart = true,
                .data, .unreach => {},
            }
        }
        if (hal.consoleTryRead()) |ch| {
            if (ch == 'C') break;
        }
        dspchr.delay(2);
    }

    // Verify link is still alive with a fresh T-10 after the soak.
    link_v3.sendData(&t10_req) catch |err| {
        printFmt("Post-soak T-10 sendData failed: {s}\r\n", .{@errorName(err)});
        require(false, "post-soak T-10 failed");
    };
    const soak_rep = waitDataReply(my_node, peer_node, &saw_restart);
    require(soak_rep.len == 19, "post-soak T-10 reply len mismatch");

    const st_after_soak = link_v3.stats();
    require(st_after_soak.pings_sent > pings_before_soak, "expected keepalive PINGs during soak");
    require(st_after_soak.peer_crashes == crashes_before_soak, "unexpected peer crash during soak");
    require(st_after_soak.bad_frames == 0, "unexpected bad frames during soak");
    printFmt("LINK_TEST: [5/7] Keepalive soak PASS (pings={d}, tx={d}, rx={d})\r\n", .{
        st_after_soak.pings_sent,
        st_after_soak.tx_frames,
        st_after_soak.rx_frames,
    });

    // [6/7] SIGSTOP/SIGCONT pause (~10 s) of private tdfsd + same T-10 request recovery.
    const crashes_before_pause = st_after_soak.peer_crashes;
    const restarts_before_pause = st_after_soak.peer_restarts;
    hal.consoleWrite("LINK_TEST: READY_FOR_PAUSE\r\n");

    var saw_pause_crash = false;
    var wait_pause_crash: u32 = 0;
    while (!saw_pause_crash and wait_pause_crash < 1000) : (wait_pause_crash += 1) {
        if (link_v3.tryNextEvent()) |ev| {
            switch (ev) {
                .peer_crashed => saw_pause_crash = true,
                .peer_restarted => require(false, "unexpected peer_restarted during tdfsd pause"),
                .data, .unreach => {},
            }
        }
        if (!saw_pause_crash) dspchr.delay(1);
    }
    require(saw_pause_crash, "did not observe silence timeout peer_crashed during tdfsd SIGSTOP");
    require(!link_v3.isUp(), "link should be down after silence timeout");

    var wait_resume: u32 = 0;
    while (!link_v3.isUp() and wait_resume < 750) : (wait_resume += 1) {
        if (link_v3.tryNextEvent()) |ev| {
            switch (ev) {
                .peer_restarted => require(false, "unexpected peer_restarted on SIGCONT (boot_id should match)"),
                .peer_crashed, .data, .unreach => {},
            }
        }
        dspchr.delay(1);
    }
    require(link_v3.isUp(), "link did not re-establish after tdfsd SIGCONT");
    require(link_v3.myNode() == my_node, "node changed across tdfsd SIGSTOP/SIGCONT");
    require(link_v3.stats().peer_restarts == restarts_before_pause, "unexpected peer_restart count change on SIGCONT");
    require(link_v3.stats().peer_crashes == crashes_before_pause + 1, "expected +1 peer_crash from silence timeout");

    link_v3.sendData(&t10_req) catch |err| {
        printFmt("Post-pause T-10 sendData failed: {s}\r\n", .{@errorName(err)});
        require(false, "post-pause T-10 failed");
    };
    const pause_rep = waitDataReply(my_node, peer_node, &saw_restart);
    require(pause_rep.len == 19, "post-pause T-10 reply len mismatch");
    printFmt("LINK_TEST: [6/7] SIGSTOP/SIGCONT pause + same T-10 recovery: PASS (node=0x{x:0>4}, crashes={d})\r\n", .{
        link_v3.myNode(),
        link_v3.stats().peer_crashes,
    });

    // [7/7] Live tdfsd restart recovery.
    hal.consoleWrite("LINK_TEST: READY_FOR_RESTART\r\n");
    var wait_rst: u32 = 0;
    while (!saw_restart and wait_rst < 1000) : (wait_rst += 1) {
        if (link_v3.tryNextEvent()) |ev| {
            switch (ev) {
                .peer_restarted => saw_restart = true,
                .peer_crashed => require(false, "unexpected peer_crashed instead of peer_restarted"),
                .data, .unreach => {},
            }
        }
        if (!saw_restart) dspchr.delay(1);
    }
    require(saw_restart, "did not detect tdfsd restart (PeerRestarted)");

    var wait_up: u32 = 0;
    while (!link_v3.isUp() and wait_up < 500) : (wait_up += 1) {
        dspchr.delay(1);
    }
    require(link_v3.isUp(), "link did not re-establish after tdfsd restart");

    const new_node = link_v3.myNode();
    const new_peer = link_v3.peerNode();
    const t10_req2 = buildT10GetDateTime(new_node, new_peer);
    link_v3.sendData(&t10_req2) catch |err| {
        printFmt("Post-restart T-10 sendData failed: {s}\r\n", .{@errorName(err)});
        require(false, "post-restart T-10 failed");
    };
    var dummy_rst = false;
    const rst_rep = waitDataReply(new_node, new_peer, &dummy_rst);
    require(rst_rep.len == 19, "post-restart T-10 reply len mismatch");

    const st_final = link_v3.stats();
    require(st_final.peer_restarts >= 1, "expected peer_restarts >= 1");
    require(dspchr.checkAllStacks(), "stack canary corrupted");
    printFmt("LINK_TEST: [7/7] Live tdfsd restart recovery: PASS (node=0x{x:0>4}, restarts={d})\r\n", .{
        new_node,
        st_final.peer_restarts,
    });

    hal.consoleWrite("LINK_TEST_PASS\r\n");
    hal.shutdown();
}
