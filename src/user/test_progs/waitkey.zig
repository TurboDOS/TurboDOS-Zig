const sys = @import("sys");

export fn main() callconv(.c) usize {
    sys.writeStr("WAITING_KEY\r\n");
    const ch = sys.cRead();
    sys.writeStr("GOT_KEY=");
    sys.cWrite(ch);
    sys.writeStr("\r\n");
    return 0;
}
