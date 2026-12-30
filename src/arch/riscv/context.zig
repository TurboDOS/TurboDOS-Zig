//! RISC-V callee-saved process context matching `switch.S`.

pub const ProcessEntry = *const fn (arg: usize) callconv(.c) void;

pub const Context = extern struct {
    ra: usize = 0,
    sp: usize = 0,
    s0: usize = 0,
    s1: usize = 0,
    s2: usize = 0,
    s3: usize = 0,
    s4: usize = 0,
    s5: usize = 0,
    s6: usize = 0,
    s7: usize = 0,
    s8: usize = 0,
    s9: usize = 0,
    s10: usize = 0,
    s11: usize = 0,
};

comptime {
    if (@sizeOf(Context) != 14 * @sizeOf(usize)) {
        @compileError("Context size mismatch with switch.S");
    }
}

extern fn context_switch(from: *Context, to: *const Context) callconv(.c) void;
extern fn process_entry_trampoline() callconv(.c) noreturn;

pub fn contextInit(ctx: *Context, stack_top: usize, entry: ProcessEntry, arg: usize) void {
    ctx.* = .{
        .ra = @intFromPtr(&process_entry_trampoline),
        .sp = stack_top & ~@as(usize, 0xF),
        .s0 = @intFromPtr(entry),
        .s1 = arg,
    };
}

pub inline fn contextSwitch(from: *Context, to: *const Context) void {
    context_switch(from, to);
}
