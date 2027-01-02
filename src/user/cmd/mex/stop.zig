//! Ctrl-C on the console. Whoever looks for it takes the key, so the key is kept here
//! until the next command: a transfer looks in many places.

const tdos = @import("libtdos");
const sys = tdos.sys;

var pressed: bool = false;

pub fn clear() void {
    pressed = false;
}

pub fn hit() bool {
    if (!pressed and sys.cRawIo(0xFE) != 0) pressed = sys.cRawIo(0xFF) == 0x03;
    return pressed;
}
