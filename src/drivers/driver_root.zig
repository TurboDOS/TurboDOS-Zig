//! The root of a driver that is a file of its own (`tools/mkdriver.zig`). `driver` is the
//! module of the driver itself, the same one that the kernel can have linked in.

const std = @import("std");
const driver = @import("driver");
const env = driver.env;

pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(text: []const u8, _: ?usize) noreturn {
    env.kernel.fatal(text.ptr, @intCast(text.len));
}

/// `mkdriver` finds it as the entry point of the ELF file.
export const driver_info: env.abi.Info = driver.info;
