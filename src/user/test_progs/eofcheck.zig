const sys = @import("sys");

export fn main() callconv(.c) usize {
    var dma_buf: [128]u8 = @splat(0);
    if (sys.fDmaOffAddr(@intFromPtr(&dma_buf)) != 0) {
        sys.writeStr("EOFCHECK_FAIL dma\r\n");
        return 1;
    }

    var fcb: [36]u8 = @splat(0);
    @memcpy(fcb[1..9], "ONE     ");
    @memcpy(fcb[9..12], "TXT");

    const open_rc = sys.fOpenAddr(@intFromPtr(&fcb));
    if (open_rc != 0) {
        sys.writeStr("EOFCHECK_FAIL open rc=");
        sys.writeHex(open_rc);
        sys.writeStr("\r\n");
        return 1;
    }

    // First C-20 read gets the single record (AL == 0).
    const rc1 = sys.fReadSeqAddr(@intFromPtr(&fcb));
    if (rc1 != 0) {
        sys.writeStr("EOFCHECK_FAIL read1 rc=");
        sys.writeHex(rc1);
        sys.writeStr("\r\n");
        return 1;
    }

    // Sentinel-fill user DMA buffer, then read past EOF (expect AL == 1 and buffer untouched).
    @memset(&dma_buf, 0x55);
    const rc2 = sys.fReadSeqAddr(@intFromPtr(&fcb));
    if (rc2 != 1) {
        sys.writeStr("EOFCHECK_FAIL read2 rc=");
        sys.writeHex(rc2);
        sys.writeStr("\r\n");
        return 1;
    }

    for (dma_buf, 0..) |b, idx| {
        if (b != 0x55) {
            sys.writeStr("EOFCHECK_FAIL clobber idx=");
            sys.writeInt(@intCast(idx));
            sys.writeStr(" val=");
            sys.writeHex(b);
            sys.writeStr("\r\n");
            return 1;
        }
    }

    sys.writeStr("EOFCHECK_PASS\r\n");
    return 0;
}
