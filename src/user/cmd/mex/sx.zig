const lrzsz = @import("lrzsz.zig");

export fn main() callconv(.c) usize {
    return lrzsz.run(.sx);
}
