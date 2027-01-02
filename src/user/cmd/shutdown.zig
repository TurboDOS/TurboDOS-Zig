const tdos = @import("libtdos");

export fn main() callconv(.c) usize {
    if (!tdos.tdos.pcpowerTest()) {
        tdos.io.screenLine("PCPOWER module not available");
        return 1;
    }
    tdos.io.writeLine("Shutting down.");
    _ = tdos.tdos.pcpowerShutdown();
    tdos.io.screenLine("Shutdown failed");
    return 1;
}
