const builtin = @import("builtin");
const tdos = @import("libtdos");

export fn main() callconv(.c) usize {
    const arch_str = switch (builtin.cpu.arch) {
        .riscv64 => "RV64",
        .riscv32 => "RV32",
        .x86_64 => "X64",
        else => "UNKNOWN",
    };

    var ni: tdos.tdos.TdosNodeInfo = .{};
    _ = tdos.sys.tdosNodeInfo(&ni);
    const osver = tdos.sys.sOsVer();
    const bdosver = tdos.sys.sBdosVer();

    tdos.io.writeFmt("TurboDOS-Zig 0.1 ({s}, OS=0x{x:0>4}, BDOS=0x{x:0>4}, node=0x{x:0>4})\r\n", .{
        arch_str,
        osver,
        bdosver,
        ni.unit,
    });
    return 0;
}
