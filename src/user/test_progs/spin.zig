const sys = @import("sys");

export fn main() callconv(.c) usize {
    sys.writeStr("SPINNING\r\n");
    while (true) {
        asm volatile ("" ::: .{ .memory = true });
    }
}
