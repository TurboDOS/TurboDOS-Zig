//! Compile-time Hardware Abstraction Layer (HAL) contract.
//!
//! Binds architecture and platform implementations selected in `.GEN` without
//! exposing inline assembly, CSRs, or MMIO addresses to `src/kernel/`.

const build_options = @import("build_options");

pub const InterruptSource = enum {
    console_rx,
    console_tx,
    timer,
    link,
    disk,
    comm,
};

pub const InterruptHandler = *const fn () void;
pub const TxWaitHandler = *const fn () void;
pub const DiskWaitHandler = *const fn (dev_idx: usize) void;
pub const Context = impl.Context;
pub const ProcessEntry = impl.ProcessEntry;
pub const UserMmu = impl.UserMmu;
pub const UserFpState = impl.UserFpState;

pub const DiskInfo = struct {
    sector_count: u64 = 0,
    sector_size: u32 = 512,
    read_only: bool = false,
    flush_supported: bool = false,
    /// Another number: another medium, or none.
    media: u32 = 0,
    name: [16]u8 = @splat(0),
    name_len: u8 = 0,

    pub fn nameSlice(self: *const DiskInfo) []const u8 {
        return self.name[0..self.name_len];
    }
};

pub const DiskError = error{
    InvalidDevice,
    ReadOnly,
    IoError,
    NotReady,
    Unsupported,
};

pub const PageAllocFn = *const fn (count: usize) ?[*]align(4096) u8;
pub const PageFreeFn = *const fn (ptr: [*]align(4096) u8, count: usize) void;

pub const FaultInfo = struct {
    scause: usize,
    sepc: usize,
    stval: usize,
};

pub const UserExit = union(enum) {
    exited: u16,
    fault: FaultInfo,
    aborted,
    /// There was no free page for memory that the program touched.
    no_memory,
};

pub const SyscallResult = union(enum) {
    continue_with_result: usize,
    exit: u16,
    aborted,
};

pub const SyscallHandler = *const fn (func: usize, a0: usize, a1: usize, a2: usize) SyscallResult;
pub const UserTickHandler = *const fn () bool;

pub const MemRange = struct {
    start: usize,
    size: usize,
};

pub const PhysRange = struct {
    start: u64,
    size: u64,
};

pub const arch_ext: []const u8 = switch (build_options.arch) {
    .rv64 => ".R64",
    .rv32 => ".R32",
    .x86_64 => ".X64",
};

/// The CPU can run `.386` programs, and the `.GEN` file asks for it (`LOD386`).
pub const has_lod386: bool = build_options.has_lod386;

pub const arch_name: []const u8 = switch (build_options.arch) {
    .rv64 => "RV64",
    .rv32 => "RV32",
    .x86_64 => "X64",
};

pub const platform_name: []const u8 = switch (build_options.platform) {
    .qemu_riscv_virt => "qemu-riscv-virt",
    .pc => "pc",
    .pano_g1 => "pano-g1",
};

const impl = switch (build_options.platform) {
    .qemu_riscv_virt => @import("platform/qemu_riscv_virt/board.zig"),
    .pc => @import("platform/pc/board.zig"),
    .pano_g1 => @import("platform/pano_g1/board.zig"),
};

/// What the boot loader describes the hardware with, for the sign-on.
pub const hw_info_name: []const u8 = if (@hasDecl(impl, "hw_info_name")) impl.hw_info_name else "DTB";

/// The sign-on is for a screen that people look at: a few lines, without addresses. Null:
/// with all that is known about the machine.
pub fn startScreen() ?StartScreen {
    return if (@hasDecl(impl, "startScreen")) impl.startScreen() else null;
}
pub const has_start_screen: bool = @hasDecl(impl, "startScreen");

pub const StartScreen = struct { machine: []const u8, cpu: u8, cpus: u8 };

/// This CPU's names for the three fields of `FaultInfo`.
pub const fault_names: [3][]const u8 = if (@hasDecl(impl, "fault_names"))
    impl.fault_names
else
    .{ "scause", "sepc", "stval" };

pub fn init(boot_cpu_id: usize, boot_hw_info: usize) void {
    impl.init(boot_cpu_id, boot_hw_info);
}

pub fn consoleWrite(bytes: []const u8) void {
    impl.consoleWrite(bytes);
}

pub fn consoleTryRead() ?u8 {
    return impl.consoleTryRead();
}

/// `DELAY#`, for a driver.
pub const DelayFn = *const fn (ticks: u64) void;
/// A driver whose set-up has to wait gets a process, which the kernel starts.
pub const DriverProcess = *const fn (delay: DelayFn) void;
pub const driver_process: ?DriverProcess = if (@hasDecl(impl, "driver_process")) impl.driver_process else null;

/// The console is on a display of the machine, with a screen for each of the first
/// sessions: `vt100.Screens`. The next four are for those of a second core (`cpucon.zig`).
/// If not, `screens` must not be used.
pub const has_screens: bool = if (@hasDecl(impl, "has_screens")) impl.has_screens else false;
pub const screens = if (has_screens) impl.screens else struct {};

/// If not, a process waits with `consoleWaitTx` before it writes to a screen that isn't in
/// front: that goes the same way as the console's output.
pub fn screensReady() bool {
    return if (@hasDecl(impl, "screensReady")) impl.screensReady() else true;
}

/// The display can show pictures: where their memory comes from, and how many pages
/// those of one screen may take.
pub fn setPictureMemory(alloc: PageAllocFn, free: PageFreeFn, pages: usize) void {
    if (has_screens and @hasDecl(impl, "setPictureMemory")) impl.setPictureMemory(alloc, free, pages);
}

/// As `consoleTryWrite`, but only to the serial port: the display has it.
pub fn consoleTryWriteSerial(ch: u8) bool {
    return if (has_screens) impl.consoleTryWriteSerial(ch) else impl.consoleTryWrite(ch);
}

/// Columns and rows of the machine's own console.
pub const console_size: struct { cols: u16, rows: u16 } = if (@hasDecl(impl, "console_size"))
    .{ .cols = impl.console_size[0], .rows = impl.console_size[1] }
else
    .{ .cols = 80, .rows = 24 };

/// The console has no input and no attention request that the kernel hasn't taken yet. False
/// only means that it has to look.
pub fn consoleQuiet() bool {
    return impl.consoleQuiet();
}

pub fn setAttentionChar(ch: ?u8) void {
    impl.setAttentionChar(ch);
}

/// For boards with a keyboard of their own: `handler` gets the number of a key
/// that stands for a session (Alt-F1 is 1), with interrupts off.
pub fn setSessionKeyHandler(handler: *const fn (number: u8) void) void {
    if (@hasDecl(impl, "setSessionKeyHandler")) impl.setSessionKeyHandler(handler);
}

pub fn takeAttentionFlag() bool {
    return impl.takeAttentionFlag();
}

/// Opens an attention request at the next unread byte (for an attention
/// character found in the input itself, not reported by `takeAttentionFlag`).
pub fn consoleBeginAttention() void {
    impl.consoleBeginAttention();
}

/// Closes the attention request, so that the next attention character is
/// reported again.
pub fn consoleEndAttention() void {
    impl.consoleEndAttention();
}

/// Number of unread bytes typed before the attention character.
pub fn consoleInputBeforeAttention() usize {
    return impl.consoleInputBeforeAttention();
}

/// Takes the first byte typed after the attention character. What was typed
/// ahead of it stays unread.
pub fn consoleTryReadAttentionKey() ?u8 {
    return impl.consoleTryReadAttentionKey();
}

/// Waits until `consoleTryWrite` may have room again. Interrupts must be enabled.
pub fn consoleWaitTx() void {
    impl.consoleWaitTx();
}

pub fn consoleTryWrite(ch: u8) bool {
    return impl.consoleTryWrite(ch);
}

pub fn consoleTxReady() bool {
    return impl.consoleTxReady();
}

pub fn setTxWaitHandler(handler: ?TxWaitHandler) void {
    impl.setTxWaitHandler(handler);
}

pub fn setInterruptHandler(source: InterruptSource, handler: ?InterruptHandler) void {
    impl.setInterruptHandler(source, handler);
}

pub fn enableInterrupts() void {
    impl.enableInterrupts();
}

pub fn disableInterrupts() usize {
    return impl.disableInterrupts();
}

pub fn restoreInterrupts(state: usize) void {
    impl.restoreInterrupts(state);
}

pub fn ticks50Hz() u64 {
    return impl.ticks50Hz();
}

pub fn waitInterrupt() void {
    impl.waitInterrupt();
}

pub fn ramStart() usize {
    return impl.ramStart();
}

pub fn ramSize() usize {
    return impl.ramSize();
}

/// Bytes of RAM, without the holes that `ramSize()` can have.
pub fn ramInstalled() u64 {
    return impl.ramInstalled();
}

/// Physical address of `ramStart()`: differs where the kernel is mapped high.
pub fn ramPhysStart() u64 {
    return if (@hasDecl(impl, "ramPhysStart")) impl.ramPhysStart() else impl.ramStart();
}

pub fn dtbRange() MemRange {
    return impl.dtbRange();
}

pub fn kernelRange() MemRange {
    return impl.kernelRange();
}

pub fn reservedRanges() []const PhysRange {
    return impl.reservedRanges();
}

pub fn contextInit(ctx: *Context, stack_top: usize, entry: ProcessEntry, arg: usize) void {
    impl.contextInit(ctx, stack_top, entry, arg);
}

pub inline fn contextSwitch(from: *Context, to: *const Context) void {
    impl.contextSwitch(from, to);
}

pub fn consoleDeviceAddr() usize {
    return impl.consoleDeviceAddr();
}

pub fn timebaseFrequency() u64 {
    return impl.timebaseFrequency();
}

pub fn linkAvailable() bool {
    return impl.linkAvailable();
}

pub fn linkMac() [6]u8 {
    return impl.linkMac();
}

/// Has the network card a link with the other end of its cable? Null: it can't tell, or
/// there is no card yet.
pub fn linkCable() ?bool {
    return if (@hasDecl(impl, "linkCable")) impl.linkCable() else null;
}

pub fn linkSend(frame: []const u8) bool {
    return impl.linkSend(frame);
}

/// How many frames `linkSend` can take now.
pub fn linkTransmitRoom() usize {
    return impl.linkTransmitRoom();
}

pub fn linkTryReceive(buf: []u8) ?usize {
    return impl.linkTryReceive(buf);
}

/// A device whose driver can come from a file (`LODDRV`).
pub const DriverDevice = struct {
    bus: driver_file.Bus,
    /// Where it is, for the board. On USB it is another one after each plugging in.
    place: u32,
    /// It is known to be a network card.
    ethernet: bool,
    vendor: u16,
    device: u16,
    /// Class, subclass and programming interface.
    class: u32,
};

pub const DriverLoad = union(enum) {
    started: struct {
        /// What the device is.
        text: []const u8,
        /// For `driverAgain`.
        number: u8,
    },
    /// It is not a device for this driver.
    refused,
    /// Why.
    failed: []const u8,
};

pub const driver_file = @import("drivers/driver_file.zig");

/// The devices that have no driver yet.
pub fn driverDevices() []const DriverDevice {
    return if (build_options.has_loddrv) impl.driverDevices() else &.{};
}

/// Puts the driver in `file` into memory and starts it for `dev`. Only for a process:
/// it waits with `delay`.
pub fn driverLoad(file: []const u8, dev: *const DriverDevice, delay: DelayFn) DriverLoad {
    return if (build_options.has_loddrv) impl.driverLoad(file, dev, delay) else .refused;
}

/// Starts a driver that is in memory already, for another device or the same one.
pub fn driverAgain(number: u8, dev: *const DriverDevice, delay: DelayFn) DriverLoad {
    return if (build_options.has_loddrv) impl.driverAgain(number, dev, delay) else .refused;
}

/// The network card that the last started driver has taken is still there.
pub fn driverIsRunning() bool {
    return build_options.has_loddrv and impl.driverIsRunning();
}

/// Ports for comm channels. `port` is an entry of `COMAST` in the `.PAR` file: the driver
/// in the upper 4 bits, and which of its ports in the lower. One that isn't there is not
/// `present`.
pub const CommState = if (build_options.has_comm) impl.comm.State else struct {};

pub fn commState(port: u8) CommState {
    return impl.comm.state(port);
}

pub fn commRead(port: u8) ?u8 {
    return impl.comm.read(port);
}

/// False: there is no room.
pub fn commWrite(port: u8, byte: u8) bool {
    return impl.comm.write(port, byte);
}

/// The value of T-37. It is in force when the channel is `settled`.
pub fn commSetRate(port: u8, rate: u8) void {
    impl.comm.setRate(port, rate);
}

/// The value of T-39, in the same way.
pub fn commSetControls(port: u8, controls: u8) void {
    impl.comm.setControls(port, controls);
}

/// `USBCOM` of the `.PAR` file, before the driver runs.
pub fn commSetPlaces(places: [2]u16) void {
    impl.comm.setPlaces(places);
}

pub fn setDiskWaitHandler(handler: ?DiskWaitHandler) void {
    if (!build_options.has_disk) return;
    impl.setDiskWaitHandler(handler);
}

/// The first sector of the FAT volume that the boot loader read the system from, or
/// null: the loader doesn't say. See `sysdsk.zig`.
pub fn bootSector() ?*const [512]u8 {
    return if (@hasDecl(impl, "bootSector")) impl.bootSector() else null;
}

/// The flash that the hardware starts from: see `drivers/pano_flash.zig`.
pub const has_flash: bool = @hasDecl(impl, "flash") and build_options.has_flspan;
pub const flash = if (has_flash) impl.flash else struct {
    pub const BLOCK = 0x10000;
    pub const PAGE = 256;
};

/// A second core with a system of its own: see `drivers/pano_cpu2.zig`.
pub const has_second_cpu: bool = @hasDecl(impl, "second_cpu") and build_options.has_cpupan;
pub const second_cpu = if (has_second_cpu) impl.second_cpu else struct {};
/// For the line that names the sessions.
pub fn showSecondCpu(now: enum { off, on }) void {
    if (has_second_cpu) impl.showSecondCpu(now == .on);
}
/// That port is for `cpucon.zig`, and no comm channel.
pub fn isSecondCpuConsole(comm_port: u8) bool {
    return has_second_cpu and second_cpu.isAvailable() and comm_port == second_cpu.CONSOLE_PORT;
}

pub fn diskCount() usize {
    if (!build_options.has_disk) return 0;
    return impl.diskCount();
}

pub fn diskInfo(idx: usize) ?DiskInfo {
    if (!build_options.has_disk) return null;
    return impl.diskInfo(idx);
}

/// It has no medium now, but may get one without anybody putting one in: the
/// hardware is still looking.
pub fn diskIsStarting(idx: usize) bool {
    if (!build_options.has_disk) return false;
    return if (@hasDecl(impl, "diskIsStarting")) impl.diskIsStarting(idx) else false;
}

pub fn diskIsComplete(idx: usize) bool {
    if (!build_options.has_disk) return true;
    return impl.diskIsComplete(idx);
}

pub fn diskReadSectors(idx: usize, lba: u64, count: usize, buf: []u8) DiskError!void {
    if (!build_options.has_disk) return error.InvalidDevice;
    return impl.diskReadSectors(idx, lba, count, buf);
}

pub fn diskWriteSectors(idx: usize, lba: u64, count: usize, buf: []const u8) DiskError!void {
    if (!build_options.has_disk) return error.InvalidDevice;
    return impl.diskWriteSectors(idx, lba, count, buf);
}

pub fn diskFlush(idx: usize) DiskError!void {
    if (!build_options.has_disk) return error.InvalidDevice;
    return impl.diskFlush(idx);
}

pub fn bootEntropy() u32 {
    return impl.bootEntropy();
}

/// 32 random bytes from the hardware, each time others. False: there are none now.
pub fn hardwareRandom(out: *[32]u8) bool {
    return if (build_options.has_rndmgr) impl.hardwareRandom(out) else false;
}

pub fn shutdown() noreturn {
    impl.shutdown();
}

pub fn panic(msg: []const u8, ret_addr: ?usize) noreturn {
    impl.panicHalt(msg, ret_addr);
}

pub fn mmuSetPageAllocator(alloc: PageAllocFn, free: PageFreeFn) void {
    impl.mmuSetPageAllocator(alloc, free);
}

/// Starts an address space with a program area of `tpa_size` bytes. The area
/// takes real memory only where it is touched.
pub fn mmuCreateUser(tpa_size: usize) !UserMmu {
    return try impl.mmuCreateUser(tpa_size);
}

/// The largest program area that this CPU's memory layout has room for.
pub fn mmuMaxTpaSize() usize {
    return impl.mmuMaxTpaSize();
}

pub fn mmuSwitchUser(mmu_ctx: ?UserMmu) void {
    impl.mmuSwitchUser(mmu_ctx);
}

pub fn mmuDestroyUser(mmu_ctx: *UserMmu) void {
    impl.mmuDestroyUser(mmu_ctx);
}

pub fn fpSave(state: *UserFpState) void {
    impl.fpSave(state);
}

pub fn fpRestore(state: *const UserFpState) void {
    impl.fpRestore(state);
}

pub fn fpClear() void {
    impl.fpClear();
}

pub fn getKernelRsp0() usize {
    return impl.getKernelRsp0();
}

pub fn setKernelRsp0(val: usize) void {
    impl.setKernelRsp0(val);
}

pub fn fenceI() void {
    impl.fenceI();
}

pub fn isValidUserRange(user_addr: usize, len: usize) bool {
    return impl.isValidUserRange(user_addr, len);
}

pub fn copyFromUser(dst: []u8, user_addr: usize) bool {
    return impl.copyFromUser(dst, user_addr);
}

pub fn copyToUser(user_addr: usize, src: []const u8) bool {
    return impl.copyToUser(user_addr, src);
}

/// Clears program memory, without giving it pages that it doesn't have yet.
pub fn zeroUser(user_addr: usize, len: usize) bool {
    return impl.zeroUser(user_addr, len);
}

/// True once after `copyFromUser` or `copyToUser` failed for lack of memory. A
/// program that was in a system call then is ended with `.no_memory`.
pub fn takeUserOutOfMemory() bool {
    return impl.takeUserOutOfMemory();
}

pub fn setSyscallHandler(handler: ?SyscallHandler) void {
    impl.setSyscallHandler(handler);
}

pub fn setUserTickHandler(handler: ?UserTickHandler) void {
    impl.setUserTickHandler(handler);
}

pub fn enterUser(entry: usize, user_sp: usize) UserExit {
    return impl.enterUser(entry, user_sp);
}

/// Runs a `.386` program: 32-bit code whose segments cover the first 2 MB of
/// the program area. `entry` and `user_sp` are offsets in those segments. Its
/// system calls arrive with `EAX` as the function and `EDX` as argument 0.
pub fn enterUser386(entry: usize, user_sp: usize) UserExit {
    if (!has_lod386) @compileError("enterUser386 needs LOD386 in the .GEN file");
    return impl.enterUser386(entry, user_sp);
}
