//! x86-64 process context matching `switch.S`: the callee-saved registers are
//! on the process's own stack, so only the stack pointer is kept here.

pub const ProcessEntry = *const fn (arg: usize) callconv(.c) void;

pub const Context = extern struct {
    rsp: usize = 0,
};

/// What `context_switch` pops, lowest address first.
const SwitchFrame = extern struct {
    r15: usize = 0,
    r14: usize = 0,
    r13: usize = 0,
    r12: usize = 0,
    rbp: usize = 0,
    rbx: usize = 0,
    ret: usize = 0,
};

extern fn context_switch(from: *Context, to: *const Context) callconv(.c) void;
extern fn process_entry_trampoline() callconv(.c) noreturn;

pub fn contextInit(ctx: *Context, stack_top: usize, entry: ProcessEntry, arg: usize) void {
    const top = stack_top & ~@as(usize, 0xF);
    const frame: *SwitchFrame = @ptrFromInt(top - @sizeOf(SwitchFrame));
    frame.* = .{
        .rbx = @intFromPtr(entry),
        .r12 = arg,
        .ret = @intFromPtr(&process_entry_trampoline),
    };
    ctx.rsp = @intFromPtr(frame);
}

pub inline fn contextSwitch(from: *Context, to: *const Context) void {
    context_switch(from, to);
}
