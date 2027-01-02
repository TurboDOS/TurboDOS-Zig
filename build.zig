const std = @import("std");
const Io = std.Io;
const sysgen_par = @import("src/kernel/sysgen_par.zig");

pub const Arch = enum {
    rv64,
    rv32,
    x86_64,
};

pub const Platform = enum {
    qemu_riscv_virt,
    pc,
    pano_g1,
};

const GenConfig = struct {
    arch: ?Arch = null,
    platform: ?Platform = null,
    has_stdslave: bool = false,
    has_stdsingl: bool = false,
    has_conuart: bool = false,
    has_convga: bool = false,
    has_conpic: bool = false,
    has_usbisp: bool = false,
    has_usbxhc: bool = false,
    has_usbmgr: bool = false,
    has_kbdusb: bool = false,
    has_kbdps2: bool = false,
    has_dskusb: bool = false,
    has_comusb: bool = false,
    has_comuart: bool = false,
    has_cktvio: bool = false,
    has_cktpan: bool = false,
    has_flspan: bool = false,
    has_cpupan: bool = false,
    has_concpu: bool = false,
    has_ckte1k: bool = false,
    has_loddrv: bool = false,
    has_cktusb: bool = false,
    has_disk_virtio: bool = false,
    has_vfs_fat32: bool = false,
    has_lod386: bool = false,
    has_emu86: bool = false,
    has_svcmgr: bool = false,
    has_netfrm: bool = false,
    has_socmgr: bool = false,
    has_ptymgr: bool = false,
    has_rndmgr: bool = false,
    has_conrdr: bool = false,
    has_usrsup: bool = false,
    bindings: sysgen_par.GenDriverBindings = .{},
};

const planned_unbuilt_modules = [_][]const u8{
    "NETSVC",
    "VFS_EXFAT",
    "STDMASTR",
    "STDSPOOL",
    "STDSLAVX",
    "STDLOADR",
    "CONREM",
    "CKTSER",
    "RTCDRV",
    "ARCH_AARCH64",
    "PLAT_VF2",
    "PLAT_DUOS",
    "PLAT_RP2350",
    "SPOOLR",
    "QUEMGR",
    "NETFWD",
    "FLUSHR",
    "CPMSUP",
    "MPMSUP",
};

fn isPlannedUnbuilt(tok: []const u8) bool {
    for (planned_unbuilt_modules) |name| {
        if (std.ascii.eqlIgnoreCase(tok, name)) return true;
    }
    return false;
}

fn readBuildInputFile(b: *std.Build, file_path: []const u8) []const u8 {
    // Re-run the fast configure phase on every `zig build` so edits, in-place
    // replacements, or older-mtime restores of `.GEN`/`.PAR` files are always
    // picked up; Zig's per-step compilation cache still skips unchanged objects.
    b.graph.poisonCache();
    if (std.fs.path.isAbsolute(file_path)) {
        return Io.Dir.cwd().readFileAlloc(b.graph.io, file_path, b.allocator, .limited(1024 * 1024)) catch |err| {
            std.process.fatal("unable to read '{s}': {s}", .{ file_path, @errorName(err) });
        };
    } else {
        const p = b.root.join(b.allocator, file_path) catch @panic("OOM");
        return p.root_dir.handle.readFileAlloc(b.graph.io, p.sub_path, b.allocator, .limited(1024 * 1024)) catch |err| {
            std.process.fatal("unable to read '{s}': {s}", .{ file_path, @errorName(err) });
        };
    }
}

fn deriveParPath(allocator: std.mem.Allocator, gen_path: []const u8) []const u8 {
    if (gen_path.len >= 4 and std.ascii.eqlIgnoreCase(gen_path[gen_path.len - 4 ..], ".gen")) {
        const stem = gen_path[0 .. gen_path.len - 4];
        return std.fmt.allocPrint(allocator, "{s}.PAR", .{stem}) catch @panic("OOM");
    }
    std.process.fatal("-Dgen path '{s}' must end with .GEN", .{gen_path});
}

/// `COMDRA` is the first comm driver in the file, `COMDRB` the second.
fn bindComm(bindings: *sysgen_par.GenDriverBindings, driver: sysgen_par.ComDriver) void {
    for (&bindings.comdr) |*slot| {
        if (slot.* == driver) return;
        if (slot.* == .none) {
            slot.* = driver;
            return;
        }
    }
}

fn parseGen(source: []const u8, gen_path: []const u8) GenConfig {
    var cfg: GenConfig = .{};

    var lines = std.mem.splitScalar(u8, source, '\n');
    var line_no: usize = 0;
    while (lines.next()) |raw_line| {
        line_no += 1;
        const no_comment = if (std.mem.indexOfScalar(u8, raw_line, ';')) |idx| raw_line[0..idx] else raw_line;
        const clean = std.mem.trim(u8, no_comment, " \t\r");
        if (clean.len == 0) continue;

        var toks = std.mem.tokenizeAny(u8, clean, " \t,");
        while (toks.next()) |tok| {
            if (std.ascii.eqlIgnoreCase(tok, "ARCH_RV64")) {
                if (cfg.arch != null and cfg.arch.? != .rv64) {
                    std.process.fatal("{s}:{d}: conflicting architecture module '{s}'", .{ gen_path, line_no, tok });
                }
                cfg.arch = .rv64;
            } else if (std.ascii.eqlIgnoreCase(tok, "ARCH_RV32")) {
                if (cfg.arch != null and cfg.arch.? != .rv32) {
                    std.process.fatal("{s}:{d}: conflicting architecture module '{s}'", .{ gen_path, line_no, tok });
                }
                cfg.arch = .rv32;
            } else if (std.ascii.eqlIgnoreCase(tok, "ARCH_X86_64")) {
                if (cfg.arch != null and cfg.arch.? != .x86_64) {
                    std.process.fatal("{s}:{d}: conflicting architecture module '{s}'", .{ gen_path, line_no, tok });
                }
                cfg.arch = .x86_64;
            } else if (std.ascii.eqlIgnoreCase(tok, "PLAT_QEMU_VIRT")) {
                cfg.platform = .qemu_riscv_virt;
            } else if (std.ascii.eqlIgnoreCase(tok, "PLAT_PANO_G1")) {
                cfg.platform = .pano_g1;
            } else if (std.ascii.eqlIgnoreCase(tok, "PLAT_PC")) {
                cfg.platform = .pc;
            } else if (std.ascii.eqlIgnoreCase(tok, "STDSLAVE")) {
                cfg.has_stdslave = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "STDSINGL")) {
                cfg.has_stdsingl = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "CONUART")) {
                cfg.has_conuart = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "CONVGA")) {
                cfg.has_convga = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "CONPIC")) {
                cfg.has_conpic = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "USBISP")) {
                cfg.has_usbisp = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "USBXHC")) {
                cfg.has_usbxhc = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "USBMGR")) {
                cfg.has_usbmgr = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "KBDUSB")) {
                cfg.has_kbdusb = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "KBDPS2")) {
                cfg.has_kbdps2 = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "DSKUSB")) {
                cfg.has_dskusb = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "COMUSB")) {
                cfg.has_comusb = true;
                bindComm(&cfg.bindings, .comusb);
            } else if (std.ascii.eqlIgnoreCase(tok, "COMUART")) {
                cfg.has_comuart = true;
                bindComm(&cfg.bindings, .comuart);
            } else if (std.ascii.eqlIgnoreCase(tok, "CKTVIO")) {
                cfg.has_cktvio = true;
                cfg.bindings.cktdra = .cktvio;
            } else if (std.ascii.eqlIgnoreCase(tok, "CKTPAN")) {
                cfg.has_cktpan = true;
                cfg.bindings.cktdra = .cktpan;
            } else if (std.ascii.eqlIgnoreCase(tok, "FLSPAN")) {
                cfg.has_flspan = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "CPUPAN")) {
                cfg.has_cpupan = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "CONCPU")) {
                cfg.has_concpu = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "CKTE1K")) {
                cfg.has_ckte1k = true;
                cfg.bindings.cktdra = .ckte1k;
            } else if (std.ascii.eqlIgnoreCase(tok, "CKTUSB")) {
                cfg.has_cktusb = true;
                if (!cfg.has_ckte1k) cfg.bindings.cktdra = .cktusb;
            } else if (std.ascii.eqlIgnoreCase(tok, "LODDRV")) {
                cfg.has_loddrv = true;
                if (cfg.bindings.cktdra == .none) cfg.bindings.cktdra = .loddrv;
            } else if (std.ascii.eqlIgnoreCase(tok, "DISK_VIRTIO")) {
                cfg.has_disk_virtio = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "VFS_FAT32")) {
                cfg.has_vfs_fat32 = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "LOD386")) {
                cfg.has_lod386 = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "EMU86")) {
                cfg.has_emu86 = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "SVCMGR")) {
                cfg.has_svcmgr = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "NETFRM")) {
                cfg.has_netfrm = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "SOCMGR")) {
                cfg.has_socmgr = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "PTYMGR")) {
                cfg.has_ptymgr = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "RNDMGR")) {
                cfg.has_rndmgr = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "CONRDR")) {
                cfg.has_conrdr = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "USRSUP")) {
                cfg.has_usrsup = true;
            } else if (isPlannedUnbuilt(tok)) {
                std.process.fatal("{s}:{d}: module '{s}' is planned but not built in Phase 1", .{ gen_path, line_no, tok });
            } else {
                std.process.fatal("{s}:{d}: unknown module '{s}' in .GEN file", .{ gen_path, line_no, tok });
            }
        }
    }

    if (cfg.arch == null) std.process.fatal("{s}: missing ARCH_RV64, ARCH_RV32 or ARCH_X86_64", .{gen_path});
    if (cfg.platform == null) std.process.fatal("{s}: missing PLAT_QEMU_VIRT, PLAT_PC or PLAT_PANO_G1", .{gen_path});
    if ((cfg.arch.? == .x86_64) != (cfg.platform.? == .pc)) std.process.fatal("{s}: ARCH_X86_64 and PLAT_PC go together", .{gen_path});
    if (cfg.has_lod386 and cfg.arch.? != .x86_64) std.process.fatal("{s}: LOD386 needs ARCH_X86_64", .{gen_path});
    if (cfg.has_socmgr and !cfg.has_netfrm) std.process.fatal("{s}: SOCMGR needs NETFRM", .{gen_path});
    if (cfg.has_usbmgr != (cfg.has_usbisp or cfg.has_usbxhc)) std.process.fatal("{s}: USBMGR and a host controller, USBISP or USBXHC, go together", .{gen_path});
    if (cfg.has_usbxhc and cfg.platform.? != .pc) std.process.fatal("{s}: USBXHC needs PLAT_PC", .{gen_path});
    if (cfg.has_dskusb and cfg.has_disk_virtio) std.process.fatal("{s}: DSKUSB and DISK_VIRTIO don't go together yet", .{gen_path});
    if (cfg.has_comusb and !cfg.has_usbmgr) std.process.fatal("{s}: COMUSB needs USBMGR", .{gen_path});
    if (cfg.platform.? == .pano_g1 and cfg.has_comuart != cfg.has_cpupan) std.process.fatal("{s}: with PLAT_PANO_G1, CPUPAN and COMUART go together", .{gen_path});
    if (cfg.has_concpu and (cfg.platform.? != .pano_g1 or cfg.has_convga or cfg.has_cpupan)) std.process.fatal("{s}: CONCPU needs PLAT_PANO_G1, and is for the core without CONVGA and CPUPAN", .{gen_path});
    if (cfg.has_dskusb and !cfg.has_usbmgr) std.process.fatal("{s}: DSKUSB needs USBMGR", .{gen_path});
    if (cfg.has_kbdusb and !cfg.has_usbmgr) std.process.fatal("{s}: KBDUSB needs USBMGR", .{gen_path});
    if (cfg.has_stdslave == cfg.has_stdsingl) std.process.fatal("{s}: needs STDSLAVE or STDSINGL", .{gen_path});
    const has_circuit = cfg.has_cktvio or cfg.has_cktpan or cfg.has_ckte1k or cfg.has_cktusb or cfg.has_loddrv;
    if (cfg.has_stdsingl) {
        if (has_circuit or cfg.has_netfrm or cfg.has_usrsup) std.process.fatal("{s}: STDSINGL has no network: no circuit driver, LODDRV, NETFRM or USRSUP", .{gen_path});
        if (!cfg.has_vfs_fat32 or !(cfg.has_dskusb or cfg.has_disk_virtio)) std.process.fatal("{s}: STDSINGL needs a local disk: VFS_FAT32 and DSKUSB or DISK_VIRTIO", .{gen_path});
    }
    if (!cfg.has_conuart) std.process.fatal("{s}: missing CONUART", .{gen_path});
    if (cfg.platform.? == .pano_g1) {
        if (cfg.arch.? != .rv32) std.process.fatal("{s}: PLAT_PANO_G1 needs ARCH_RV32", .{gen_path});
        if (cfg.has_stdslave and !cfg.has_cktpan) std.process.fatal("{s}: missing CKTPAN", .{gen_path});
        if (cfg.has_cktvio or cfg.has_disk_virtio) std.process.fatal("{s}: PLAT_PANO_G1 has no virtio devices", .{gen_path});
        if (cfg.has_netfrm) std.process.fatal("{s}: PLAT_PANO_G1 doesn't support NETFRM yet", .{gen_path});
        if (cfg.has_rndmgr) std.process.fatal("{s}: PLAT_PANO_G1 has no source for RNDMGR yet", .{gen_path});
    } else {
        if (cfg.has_usbisp) std.process.fatal("{s}: USBISP needs PLAT_PANO_G1", .{gen_path});
        if (cfg.has_cktpan) std.process.fatal("{s}: CKTPAN needs PLAT_PANO_G1", .{gen_path});
        if (cfg.has_flspan) std.process.fatal("{s}: FLSPAN needs PLAT_PANO_G1", .{gen_path});
        if (cfg.has_cpupan) std.process.fatal("{s}: CPUPAN needs PLAT_PANO_G1", .{gen_path});
        if (cfg.platform.? != .pc) {
            if (cfg.has_convga) std.process.fatal("{s}: CONVGA needs PLAT_PC or PLAT_PANO_G1", .{gen_path});
            if (cfg.has_ckte1k) std.process.fatal("{s}: CKTE1K needs PLAT_PC", .{gen_path});
        }
        // CKTE1K and CKTUSB are two cards for one circuit: the one that the PC has.
        // LODDRV is for a third one, whose driver is a file.
        if (cfg.has_stdslave and cfg.has_cktvio == (cfg.has_ckte1k or cfg.has_cktusb or cfg.has_loddrv)) std.process.fatal("{s}: needs a circuit driver, CKTVIO or, on a PC, CKTE1K, CKTUSB or LODDRV or several of these", .{gen_path});
    }
    if (cfg.has_loddrv) {
        if (cfg.platform.? != .pc) std.process.fatal("{s}: LODDRV needs PLAT_PC", .{gen_path});
        if (!cfg.has_svcmgr or !cfg.has_dskusb or !cfg.has_vfs_fat32) std.process.fatal("{s}: LODDRV needs SVCMGR, DSKUSB and VFS_FAT32", .{gen_path});
    }
    if (cfg.has_cktusb and !cfg.has_usbxhc) std.process.fatal("{s}: CKTUSB needs USBXHC", .{gen_path});
    if (cfg.has_conpic and (cfg.platform.? != .pc or !cfg.has_convga)) std.process.fatal("{s}: CONPIC needs PLAT_PC and CONVGA", .{gen_path});
    if (cfg.has_kbdps2 and cfg.platform.? != .pc) std.process.fatal("{s}: KBDPS2 needs PLAT_PC", .{gen_path});

    return cfg;
}

/// `zig build drivers`: the drivers as files, for a system with LODDRV. They don't
/// depend on the `.GEN` file, and work with every later kernel.
fn addDrivers(b: *std.Build, target: std.Build.ResolvedTarget, update: *Update) void {
    const mkdriver = b.addExecutable(.{
        .name = "mkdriver",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mkdriver.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    mkdriver.root_module.addAnonymousImport("driver_file", .{ .root_source_file = b.path("src/drivers/driver_file.zig") });
    const step = b.step("drivers", "Make the drivers that a PC can load from a file (.DRV)");
    const drivers = [_]struct { []const u8, []const u8 }{
        .{ "CKTE1K", "src/drivers/intel_eth.zig" },
        .{ "CKTASX", "src/drivers/asix_eth.zig" },
        .{ "CKTRTL", "src/drivers/realtek_eth.zig" },
    };
    for (drivers) |d| {
        const root = b.createModule(.{
            .root_source_file = b.path("src/drivers/driver_root.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .pic = true,
            // An interrupt uses the stack right below the stack pointer.
            .red_zone = false,
            .strip = true,
        });
        root.addAnonymousImport("driver", .{ .root_source_file = b.path(d[1]) });
        const exe = b.addExecutable(.{ .name = d[0], .root_module = root });
        exe.pie = true;
        exe.entry = .{ .symbol_name = "driver_info" };
        exe.link_z_max_page_size = 4096;
        const run = b.addRunArtifact(mkdriver);
        run.addArtifactArg(exe);
        const name = b.fmt("{s}.DRV", .{d[0]});
        const file = run.addOutputFileArg(name);
        update.add(b.fmt("DRIVERS/{s}", .{name}), file);
        const install = b.addInstallBinFile(file, name);
        step.dependOn(&install.step);
        b.getInstallStep().dependOn(&install.step);
    }
}

/// `zig build pano-setup`: the program of the Pano G1 that chooses where the system starts
/// from. It goes into the FPGA's flash, `tools/mkimage.py` of the FPGA project puts it there.
fn addPanoSetup(b: *std.Build) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/pano_setup.zig"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .riscv32,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
            .cpu_features_add = std.Target.riscv.featureSet(&.{ .m, .a, .c, .zicsr, .zifencei }),
        }),
        .optimize = .ReleaseSmall,
        .strip = true,
        .single_threaded = true,
    });
    mod.addIncludePath(b.path("src/arch/riscv"));
    mod.addAssemblyFile(b.path("src/arch/riscv/switch.S"));
    const exe = b.addExecutable(.{ .name = "pano-setup.elf", .root_module = mod });
    exe.setLinkerScript(b.path("src/platform/pano_g1/setup.ld"));
    exe.entry = .{ .symbol_name = "setup_entry" };
    const bin = b.addObjCopy(exe.getEmittedBin(), .{ .format = .binary });
    b.step("pano-setup", "Make pano-setup.bin, the setup program for the flash of a Pano G1")
        .dependOn(&b.addInstallBinFile(bin.getOutput(), "pano-setup.bin").step);
}

/// `zig build stick`: the image of a USB stick that starts this kernel on a PC
/// with a BIOS or a UEFI.
fn addStick(b: *std.Build, kernel: *std.Build.Step.Compile, update: *Update) void {
    const loader_mod = b.createModule(.{
        .target = b.resolveTargetQuery(.{ .cpu_arch = .x86, .os_tag = .freestanding, .abi = .none }),
        .optimize = .ReleaseSmall,
    });
    loader_mod.addAssemblyFile(b.path("src/platform/pc/stickboot.S"));
    const loader = b.addExecutable(.{ .name = "stickboot.elf", .root_module = loader_mod });
    loader.setLinkerScript(b.path("src/platform/pc/stickboot.ld"));
    const uefi_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/pc/uefiboot.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .uefi }),
        .optimize = .ReleaseSmall,
        .strip = true,
    });
    uefi_mod.addAnonymousImport("framebuffer", .{ .root_source_file = b.path("src/drivers/framebuffer.zig") });
    uefi_mod.addAnonymousImport("font_small", .{ .root_source_file = b.path("third_party/spleen/cp437-8x16.fnt") });
    uefi_mod.addAnonymousImport("font_big", .{ .root_source_file = b.path("third_party/spleen/cp437-16x32.fnt") });
    const uefi_loader = b.addExecutable(.{ .name = "BOOTX64", .root_module = uefi_mod });
    const mkstick = b.addExecutable(.{
        .name = "mkstick",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mkstick.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const run = b.addRunArtifact(mkstick);
    run.addArtifactArg(loader);
    run.addArtifactArg(uefi_loader);
    run.addArtifactArg(kernel);
    run.addFileArg(b.path("tools/biosboot.cmd"));
    run.addFileArg(b.path("tools/biosboot.py"));
    const system = run.addOutputFileArg("OSMASTER.SYS");
    const image = run.addOutputFileArg("tdos-pc.img");
    const on_windows = run.addOutputFileArg("BIOSBOOT.CMD");
    const on_linux = run.addOutputFileArg("biosboot.py");
    const step = b.step("stick", "Make OSMASTER.SYS, the PC kernel as a file, and tdos-pc.img, a USB stick that starts it");
    step.dependOn(&b.addInstallBinFile(system, "OSMASTER.SYS").step);
    step.dependOn(&b.addInstallBinFile(image, "tdos-pc.img").step);
    step.dependOn(&b.addInstallBinFile(on_windows, "BIOSBOOT.CMD").step);
    step.dependOn(&b.addInstallBinFile(on_linux, "biosboot.py").step);
    step.dependOn(&b.addInstallBinFile(uefi_loader.getEmittedBin(), "BOOTX64.EFI").step);
    update.add("OSMASTER.SYS", system);
    update.add("EFI/BOOT/BOOTX64.EFI", uefi_loader.getEmittedBin());
}

/// `zig build update`: the directory `STICK`, from which the command `UPDATE` renews a
/// stick. It is for the root of the server's drive A. The files take their places on the
/// stick in the order in which they are added.
const Update = struct {
    list: *std.Build.Step.Run,
    step: *std.Build.Step,

    fn init(b: *std.Build) Update {
        const list = b.addRunArtifact(b.addExecutable(.{
            .name = "mkupdate",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/mkupdate.zig"),
                .target = b.graph.host,
                .optimize = .ReleaseSafe,
            }),
        }));
        const step = b.step("update", "Make STICK, the directory from which UPDATE renews a stick");
        step.dependOn(&b.addInstallFile(list.addOutputFileArg("STICK.LST"), "STICK/STICK.LST").step);
        return .{ .list = list, .step = step };
    }

    fn add(u: *Update, path: []const u8, file: std.Build.LazyPath) void {
        const b = u.step.owner;
        u.list.addArg(path);
        u.list.addFileArg(file);
        u.step.dependOn(&b.addInstallFile(file, b.fmt("STICK/{s}", .{path})).step);
    }
};

pub fn build(b: *std.Build) void {
    const gen_path = b.option([]const u8, "gen", "Path to TurboDOS .GEN file (default: sys/RV64SLV.GEN)") orelse
        "sys/RV64SLV.GEN";
    const test_dspchr = b.option(bool, "test_dspchr", "Build Step 1.2 dispatcher self-test kernel") orelse false;
    const test_link = b.option(bool, "test_link", "Build Step 1.3 link_v3/virtio-net self-test kernel") orelse false;
    const test_netreq = b.option(bool, "test_netreq", "Build Step 1.4 network request self-test kernel") orelse false;
    const test_blk = b.option(bool, "test_blk", "Build Phase 2a VirtIO block self-test kernel") orelse false;

    const trace_usb = b.option(bool, "trace_usb", "PC: show each step of the USB start, and a heartbeat in the corner of the screen") orelse false;

    const gen_src = readBuildInputFile(b, gen_path);
    const gen_cfg = parseGen(gen_src, gen_path);
    if (test_blk and !gen_cfg.has_disk_virtio) {
        std.process.fatal("{s}: -Dtest_blk=true requires DISK_VIRTIO in .GEN", .{gen_path});
    }
    if (gen_cfg.has_vfs_fat32 and !gen_cfg.has_disk_virtio and !gen_cfg.has_dskusb) {
        std.process.fatal("{s}: VFS_FAT32 requires DISK_VIRTIO or DSKUSB in .GEN", .{gen_path});
    }

    const par_path = deriveParPath(b.allocator, gen_path);
    const par_src = readBuildInputFile(b, par_path);

    var diag: sysgen_par.ParseDiagnostic = .{};
    var bindings = gen_cfg.bindings;
    bindings.max_tpamb = switch (gen_cfg.arch.?) {
        .rv32 => sysgen_par.MAX_TPAMB_RV32,
        .rv64 => sysgen_par.MAX_TPAMB_RV64,
        .x86_64 => sysgen_par.MAX_TPAMB_X64,
    };
    const par_cfg = sysgen_par.parsePar(par_src, bindings, &diag) catch |err| {
        std.process.fatal("{s}:{d}: {s} ({s}) near '{s}'", .{
            par_path,
            diag.line,
            @errorName(err),
            diag.detail,
            diag.token,
        });
    };
    if ((par_cfg.nmbckt == 0) != gen_cfg.has_stdsingl) std.process.fatal("{s}: NMBCKT = 0 and STDSINGL go together", .{par_path});
    if (gen_cfg.has_stdsingl) for (par_cfg.dskast ++ par_cfg.ptrast ++ par_cfg.queast) |entry| {
        if (entry.flag & 0x80 != 0 and entry.flag != 0xFF) std.process.fatal("{s}: a remote drive, printer or queue, but STDSINGL has no network", .{par_path});
    };

    const arch = gen_cfg.arch.?;
    const target_query: std.Target.Query = switch (arch) {
        .rv64 => .{
            .cpu_arch = .riscv64,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_model = .{ .explicit = &std.Target.riscv.cpu.baseline_rv64 },
            .cpu_features_sub = std.Target.riscv.featureSet(&.{ .d, .f }),
        },
        .rv32 => .{
            .cpu_arch = .riscv32,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_model = .{ .explicit = &std.Target.riscv.cpu.baseline_rv32 },
            .cpu_features_sub = std.Target.riscv.featureSet(&.{ .d, .f }),
        },
        // No x87, MMX or SSE in the kernel: those registers belong to the program.
        .x86_64 => .{
            .cpu_arch = .x86_64,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64 },
            .cpu_features_add = std.Target.x86.featureSet(&.{.soft_float}),
            .cpu_features_sub = std.Target.x86.featureSet(&.{ .x87, .mmx, .sse, .sse2 }),
        },
    };
    const code_model: std.builtin.CodeModel = switch (arch) {
        .rv64 => .medium,
        .rv32 => .default,
        .x86_64 => .kernel,
    };
    // An interrupt in the kernel uses the stack right below the stack pointer.
    const red_zone: ?bool = if (arch == .x86_64) false else null;
    const target = b.resolveTargetQuery(target_query);
    const optimize: std.builtin.OptimizeMode = .ReleaseSafe;

    const opts = b.addOptions();
    opts.addOption(Arch, "arch", arch);
    opts.addOption(Platform, "platform", gen_cfg.platform.?);
    opts.addOption([@sizeOf(sysgen_par.SysConfig)]u8, "sys_config_bytes", std.mem.asBytes(&par_cfg).*);
    opts.addOption(bool, "has_network", gen_cfg.has_stdslave);
    opts.addOption(bool, "has_conuart", gen_cfg.has_conuart);
    opts.addOption(bool, "has_convga", gen_cfg.has_convga);
    opts.addOption(bool, "has_conpic", gen_cfg.has_conpic);
    opts.addOption(bool, "has_usbmgr", gen_cfg.has_usbmgr);
    opts.addOption(bool, "has_kbdusb", gen_cfg.has_kbdusb);
    opts.addOption(bool, "has_kbdps2", gen_cfg.has_kbdps2);
    opts.addOption(bool, "has_cktvio", gen_cfg.has_cktvio);
    opts.addOption(bool, "has_circuit", gen_cfg.has_cktvio or gen_cfg.has_cktpan or gen_cfg.has_ckte1k or gen_cfg.has_cktusb or gen_cfg.has_loddrv);
    opts.addOption(bool, "has_flspan", gen_cfg.has_flspan);
    opts.addOption(bool, "has_cpupan", gen_cfg.has_cpupan);
    opts.addOption(bool, "has_concpu", gen_cfg.has_concpu);
    opts.addOption(bool, "has_cktusb", gen_cfg.has_cktusb);
    opts.addOption(bool, "has_ckte1k", gen_cfg.has_ckte1k);
    opts.addOption(bool, "has_loddrv", gen_cfg.has_loddrv);
    opts.addOption(bool, "has_comusb", gen_cfg.has_comusb);
    opts.addOption(bool, "has_comuart", gen_cfg.has_comuart);
    opts.addOption(bool, "has_comm", gen_cfg.has_comusb or gen_cfg.has_comuart);
    opts.addOption(bool, "has_dskusb", gen_cfg.has_dskusb);
    opts.addOption(bool, "has_disk", gen_cfg.has_disk_virtio or gen_cfg.has_dskusb);
    opts.addOption(bool, "has_disk_virtio", gen_cfg.has_disk_virtio);
    opts.addOption(bool, "has_vfs_fat32", gen_cfg.has_vfs_fat32);
    opts.addOption(bool, "has_lod386", gen_cfg.has_lod386);
    opts.addOption(bool, "has_emu86", gen_cfg.has_emu86);
    opts.addOption(bool, "has_svcmgr", gen_cfg.has_svcmgr);
    opts.addOption(bool, "has_netfrm", gen_cfg.has_netfrm);
    opts.addOption(bool, "has_socmgr", gen_cfg.has_socmgr);
    opts.addOption(bool, "has_ptymgr", gen_cfg.has_ptymgr);
    opts.addOption(bool, "has_rndmgr", gen_cfg.has_rndmgr);
    opts.addOption(bool, "has_conrdr", gen_cfg.has_conrdr);
    opts.addOption(bool, "has_usrsup", gen_cfg.has_usrsup);
    opts.addOption(bool, "test_dspchr", test_dspchr);
    opts.addOption(bool, "trace_usb", trace_usb);
    opts.addOption(bool, "test_link", test_link);
    opts.addOption(bool, "test_netreq", test_netreq);
    opts.addOption(bool, "test_blk", test_blk);

    const opts_mod = opts.createModule();

    const hal_mod = b.createModule(.{
        .root_source_file = b.path("src/hal.zig"),
        .target = target,
        .optimize = optimize,
        .code_model = code_model,
        .red_zone = red_zone,
    });
    hal_mod.addImport("build_options", opts_mod);

    const kernel_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/main.zig"),
        .target = target,
        .optimize = optimize,
        .code_model = code_model,
        .red_zone = red_zone,
    });
    kernel_mod.addImport("build_options", opts_mod);
    kernel_mod.addImport("hal", hal_mod);
    if (arch == .x86_64) {
        kernel_mod.addAssemblyFile(b.path("src/arch/x86_64/boot.S"));
        kernel_mod.addAssemblyFile(b.path("src/arch/x86_64/trap.S"));
        kernel_mod.addAssemblyFile(b.path("src/arch/x86_64/switch.S"));
    } else {
        // The Pano's CPU has no floating point registers to clear or save.
        if (gen_cfg.platform.? == .pano_g1) kernel_mod.addCMacro("TDOS_NO_FPU", "1");
        kernel_mod.addIncludePath(b.path("src/arch/riscv"));
        kernel_mod.addAssemblyFile(b.path("src/arch/riscv/boot.S"));
        kernel_mod.addAssemblyFile(b.path("src/arch/riscv/trap.S"));
        kernel_mod.addAssemblyFile(b.path("src/arch/riscv/switch.S"));
        kernel_mod.addAssemblyFile(b.path("src/arch/riscv/user_enter.S"));
    }

    const exe_name = if (gen_cfg.platform.? == .pano_g1) "tdos-pano-g1.elf" else switch (arch) {
        .rv64 => "tdos-rv64.elf",
        .rv32 => "tdos-rv32.elf",
        .x86_64 => "tdos-x64.elf",
    };
    const linker_script = if (gen_cfg.platform.? == .pano_g1) b.path("src/platform/pano_g1/kernel.ld") else switch (arch) {
        .rv64 => b.path("src/platform/qemu_riscv_virt/kernel_rv64.ld"),
        .rv32 => b.path("src/platform/qemu_riscv_virt/kernel_rv32.ld"),
        .x86_64 => b.path("src/platform/pc/kernel.ld"),
    };

    const exe = b.addExecutable(.{
        .name = exe_name,
        .root_module = kernel_mod,
    });
    exe.setLinkerScript(linker_script);
    b.installArtifact(exe);

    if (gen_cfg.platform.? == .pc) {
        var update: Update = .init(b);
        addStick(b, exe, &update);
        addDrivers(b, target, &update);
    }

    addPanoSetup(b);

    const cmds_step = b.step("cmds", "Build Wave 1 external pure-Zig commands (.R64/.R32/.X64)");

    // Step 1.6 user-mode test programs and Wave 1 external utilities (.R64 / .R32 / .X64).
    if (!test_dspchr and !test_link and !test_netreq and !test_blk) {
        const user_target_query: std.Target.Query = switch (arch) {
            .rv64 => .{
                .cpu_arch = .riscv64,
                .os_tag = .freestanding,
                .abi = .none,
                .cpu_model = .{ .explicit = &std.Target.riscv.cpu.baseline_rv64 },
            },
            .rv32 => .{
                .cpu_arch = .riscv32,
                .os_tag = .freestanding,
                .abi = .none,
                .cpu_model = .{ .explicit = &std.Target.riscv.cpu.baseline_rv32 },
            },
            .x86_64 => .{
                .cpu_arch = .x86_64,
                .os_tag = .freestanding,
                .abi = .none,
                .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64 },
            },
        };
        const user_target = b.resolveTargetQuery(user_target_query);
        const user_ext = switch (arch) {
            .rv64 => "R64",
            .rv32 => "R32",
            .x86_64 => "X64",
        };
        const sys_mod = b.createModule(.{
            .root_source_file = b.path("src/user/libtdos/sys.zig"),
            .target = user_target,
            .optimize = .ReleaseSafe,
        });
        const libtdos_mod = b.createModule(.{
            .root_source_file = b.path("src/user/libtdos/libtdos.zig"),
            .target = user_target,
            .optimize = .ReleaseSmall,
        });

        const TestProg = struct {
            name: []const u8,
            src: []const u8,
        };
        const test_progs = [_]TestProg{
            .{ .name = "HELLO", .src = "src/user/test_progs/hello.zig" },
            .{ .name = "FPCHECK", .src = "src/user/test_progs/fpcheck.zig" },
            .{ .name = "NULLFLT", .src = "src/user/test_progs/nullflt.zig" },
            .{ .name = "SPIN", .src = "src/user/test_progs/spin.zig" },
            .{ .name = "WAITKEY", .src = "src/user/test_progs/waitkey.zig" },
            .{ .name = "OPENFILE", .src = "src/user/test_progs/openfile.zig" },
            .{ .name = "BADPTR", .src = "src/user/test_progs/badptr.zig" },
            .{ .name = "EOFCHECK", .src = "src/user/test_progs/eofcheck.zig" },
            .{ .name = "USRCHK", .src = "src/user/test_progs/usrchk.zig" },
            .{ .name = "OPENEXIT", .src = "src/user/test_progs/openexit.zig" },
            .{ .name = "OPENFLT", .src = "src/user/test_progs/openflt.zig" },
            .{ .name = "CMPTEST", .src = "src/user/test_progs/cmptest.zig" },
            .{ .name = "FILDAT", .src = "src/user/test_progs/fildat.zig" },
            .{ .name = "FATTEST", .src = "src/user/test_progs/fattest.zig" },
            .{ .name = "RAW8TST", .src = "src/user/test_progs/raw8tst.zig" },
            .{ .name = "SESTST", .src = "src/user/test_progs/sestst.zig" },
            .{ .name = "SVCTST", .src = "src/user/test_progs/svctst.zig" },
            .{ .name = "MEMTST", .src = "src/user/test_progs/memtst.zig" },
            .{ .name = "NETTST", .src = "src/user/test_progs/nettst.zig" },
            .{ .name = "SOCTST", .src = "src/user/test_progs/soctst.zig" },
            .{ .name = "RNDTST", .src = "src/user/test_progs/rndtst.zig" },
            .{ .name = "COMTST", .src = "src/user/test_progs/comtst.zig" },
            .{ .name = "PTYTST", .src = "src/user/test_progs/ptytst.zig" },
            .{ .name = "DRVTST", .src = "src/user/test_progs/drvtst.zig" },
            .{ .name = "FILETST", .src = "src/user/test_progs/filetst.zig" },
        };

        for (test_progs) |tp| {
            const prog_mod = b.createModule(.{
                .root_source_file = b.path(tp.src),
                .target = user_target,
                .optimize = .ReleaseSafe,
            });
            prog_mod.addImport("sys", sys_mod);
            prog_mod.addImport("libtdos", libtdos_mod);
            if (arch == .x86_64) {
                prog_mod.addAssemblyFile(b.path("src/user/x86_64/crt0.S"));
            } else {
                prog_mod.addIncludePath(b.path("src/arch/riscv"));
                prog_mod.addAssemblyFile(b.path("src/user/crt0.S"));
            }

            const prog_name = std.fmt.allocPrint(b.allocator, "{s}.{s}", .{ tp.name, user_ext }) catch @panic("OOM");
            const prog_exe = b.addExecutable(.{
                .name = prog_name,
                .root_module = prog_mod,
            });
            prog_exe.setLinkerScript(b.path(if (arch == .x86_64) "src/user/x86_64/user.ld" else "src/user/user.ld"));
            b.installArtifact(prog_exe);
        }

        // The C library, and programs that test it.
        const base_c_flags = [_][]const u8{
            "-ffreestanding",
            "-nostdinc",
            "-fno-builtin",
            "-std=c11",
            "-O2",
            "-Wall",
            "-Wextra",
        };
        const c_flags: []const []const u8 = switch (arch) {
            .rv64 => &(.{"-mabi=lp64d"} ++ base_c_flags),
            .rv32 => &(.{"-mabi=ilp32d"} ++ base_c_flags),
            .x86_64 => &base_c_flags,
        };
        for ([_]TestProg{
            .{ .name = "STRESRV", .src = "test_progs/stresrv.c" },
            .{ .name = "CLONG", .src = "test_progs/clong.c" },
        }) |prog| {
            const c_mod = b.createModule(.{
                .target = user_target,
                .optimize = .ReleaseSafe,
                .strip = true,
            });
            c_mod.addIncludePath(b.path("src/user/libtdos/include"));
            if (arch == .x86_64) {
                c_mod.addAssemblyFile(b.path("src/user/x86_64/crt0_c.S"));
                c_mod.addAssemblyFile(b.path("src/user/libtdos/c/setjmp_x64.S"));
            } else {
                c_mod.addIncludePath(b.path("src/arch/riscv"));
                c_mod.addAssemblyFile(b.path("src/user/crt0_c.S"));
                c_mod.addAssemblyFile(b.path("src/user/libtdos/c/setjmp.S"));
            }
            c_mod.addCSourceFiles(.{
                .root = b.path("src/user"),
                .files = &.{
                    "libtdos/c/crt_init.c",
                    "libtdos/c/ctype.c",
                    "libtdos/c/string.c",
                    "libtdos/c/stdlib.c",
                    "libtdos/c/malloc.c",
                    "libtdos/c/io.c",
                    "libtdos/c/stdio.c",
                    prog.src,
                },
                .flags = c_flags,
            });

            const c_exe = b.addExecutable(.{
                .name = std.fmt.allocPrint(b.allocator, "{s}.{s}", .{ prog.name, user_ext }) catch @panic("OOM"),
                .root_module = c_mod,
            });
            c_exe.setLinkerScript(b.path(if (arch == .x86_64) "src/user/x86_64/user.ld" else "src/user/user.ld"));
            b.installArtifact(c_exe);
        }

        const wave1_cmds = [_]TestProg{
            .{ .name = "VER", .src = "src/user/cmd/ver.zig" },
            .{ .name = "SHUTDOWN", .src = "src/user/cmd/shutdown.zig" },
            .{ .name = "USER", .src = "src/user/cmd/user.zig" },
            .{ .name = "DRIVE", .src = "src/user/cmd/drive.zig" },
            .{ .name = "CD", .src = "src/user/cmd/cd.zig" },
            .{ .name = "MKDIR", .src = "src/user/cmd/mkdir.zig" },
            .{ .name = "RMDIR", .src = "src/user/cmd/rmdir.zig" },
            .{ .name = "DATE", .src = "src/user/cmd/date.zig" },
            .{ .name = "TYPE", .src = "src/user/cmd/type.zig" },
            .{ .name = "DELETE", .src = "src/user/cmd/delete.zig" },
            .{ .name = "RENAME", .src = "src/user/cmd/rename.zig" },
            .{ .name = "COPY", .src = "src/user/cmd/copy.zig" },
            .{ .name = "LS", .src = "src/user/cmd/ls.zig" },
            .{ .name = "CP", .src = "src/user/cmd/cp.zig" },
            .{ .name = "RM", .src = "src/user/cmd/rm.zig" },
            .{ .name = "MORE", .src = "src/user/cmd/more.zig" },
            .{ .name = "CAT", .src = "src/user/cmd/cat.zig" },
            .{ .name = "GREP", .src = "src/user/cmd/grep.zig" },
            .{ .name = "SORT", .src = "src/user/cmd/sort.zig" },
            .{ .name = "SET", .src = "src/user/cmd/set.zig" },
            .{ .name = "SHOW", .src = "src/user/cmd/show.zig" },
            .{ .name = "DUMP", .src = "src/user/cmd/dump.zig" },
            .{ .name = "LABEL", .src = "src/user/cmd/label.zig" },
            .{ .name = "DO", .src = "src/user/cmd/do.zig" },
            .{ .name = "SETATTN", .src = "src/user/cmd/setattn.zig" },
            .{ .name = "SESSION", .src = "src/user/cmd/session.zig" },
            .{ .name = "TDFDISK", .src = "src/user/cmd/tdfdisk.zig" },
            .{ .name = "FORMAT", .src = "src/user/cmd/format.zig" },
            .{ .name = "VERIFY", .src = "src/user/cmd/verify.zig" },
            .{ .name = "CHANGE", .src = "src/user/cmd/change.zig" },
            .{ .name = "FIXDIR", .src = "src/user/cmd/fixdir.zig" },
            .{ .name = "FIXMAP", .src = "src/user/cmd/fixmap.zig" },
            .{ .name = "SERVICE", .src = "src/user/cmd/service.zig" },
            .{ .name = "LOGON", .src = "src/user/cmd/logon.zig" },
            .{ .name = "LOGOFF", .src = "src/user/cmd/logoff.zig" },
            .{ .name = "AUTOLOAD", .src = "src/user/cmd/autoload.zig" },
            .{ .name = "UPDATE", .src = "src/user/cmd/update.zig" },
            .{ .name = "FPGAUPD", .src = "src/user/cmd/fpgaupd.zig" },
            .{ .name = "CPU2", .src = "src/user/cmd/cpu2.zig" },
            .{ .name = "VIEW", .src = "src/user/cmd/view.zig" },
            .{ .name = "ECHOD", .src = "src/user/cmd/echod.zig" },
            .{ .name = "TELNETD", .src = "src/user/cmd/telnetd/telnetd.zig" },
            .{ .name = "ATTACHD", .src = "src/user/cmd/attachd.zig" },
            .{ .name = "SERIALD", .src = "src/user/cmd/seriald.zig" },
            .{ .name = "MEX", .src = "src/user/cmd/mex/mex.zig" },
            .{ .name = "RZ", .src = "src/user/cmd/mex/rz.zig" },
            .{ .name = "SZ", .src = "src/user/cmd/mex/sz.zig" },
            .{ .name = "RX", .src = "src/user/cmd/mex/rx.zig" },
            .{ .name = "SX", .src = "src/user/cmd/mex/sx.zig" },
            .{ .name = "RB", .src = "src/user/cmd/mex/rb.zig" },
            .{ .name = "SB", .src = "src/user/cmd/mex/sb.zig" },
        };

        // The commands that are one C source for the Z80, the 8086 and here (src/user/cmds/README.md).
        const CCommand = struct { name: []const u8, src: []const u8, long: ?[]const u8 = null };
        for ([_]CCommand{
            .{ .name = "DIR", .src = "dir.c", .long = "src/user/cmds/longdir.zig" },
            .{ .name = "MOUNT", .src = "mount.c" },
        }) |prog| {
            const mod = b.createModule(.{
                .root_source_file = if (prog.long) |path| b.path(path) else null,
                .target = user_target,
                .optimize = .ReleaseSmall,
                .strip = true,
            });
            if (prog.long != null) mod.addImport("libtdos", libtdos_mod);
            mod.addIncludePath(b.path("src/user/cmds"));
            mod.addIncludePath(b.path("src/user/libtdos/include"));
            mod.addCSourceFiles(.{
                .root = b.path("src/user/cmds"),
                .files = &.{ "crt.c", prog.src },
                .flags = &.{
                    "-ffreestanding",
                    "-fno-builtin",
                    "-std=c11",
                    "-Oz",
                    "-Wall",
                    "-Werror",
                    "-Wno-unused-function",
                    "-fno-stack-protector",
                    "-fno-asynchronous-unwind-tables",
                    "-ffunction-sections",
                    "-fdata-sections",
                    if (prog.long != null) "-DLONGDIR" else "-ULONGDIR",
                },
            });
            const c_exe = b.addExecutable(.{
                .name = std.fmt.allocPrint(b.allocator, "{s}.{s}", .{ prog.name, user_ext }) catch @panic("OOM"),
                .root_module = mod,
            });
            c_exe.link_gc_sections = true;
            c_exe.setLinkerScript(b.path(if (arch == .x86_64) "src/user/x86_64/user.ld" else "src/user/user.ld"));
            const install = b.addInstallArtifact(c_exe, .{});
            b.getInstallStep().dependOn(&install.step);
            cmds_step.dependOn(&install.step);
        }

        // What the servers for sessions over the network share.
        const remote_mod = b.createModule(.{
            .root_source_file = b.path("src/user/remote/server.zig"),
            .target = user_target,
            .optimize = .ReleaseSmall,
            .strip = true,
        });
        remote_mod.addImport("libtdos", libtdos_mod);

        for (wave1_cmds) |cmd_prog| {
            const cmd_mod = b.createModule(.{
                .root_source_file = b.path(cmd_prog.src),
                .target = user_target,
                .optimize = .ReleaseSmall,
                .strip = true,
            });
            cmd_mod.addImport("libtdos", libtdos_mod);
            for ([_][]const u8{ "TELNETD", "ATTACHD", "SERIALD" }) |name| {
                if (std.mem.eql(u8, cmd_prog.name, name)) cmd_mod.addImport("remote", remote_mod);
            }
            if (arch == .x86_64) {
                cmd_mod.addAssemblyFile(b.path("src/user/x86_64/crt0.S"));
            } else {
                cmd_mod.addIncludePath(b.path("src/arch/riscv"));
                cmd_mod.addAssemblyFile(b.path("src/user/crt0.S"));
            }

            const cmd_name = std.fmt.allocPrint(b.allocator, "{s}.{s}", .{ cmd_prog.name, user_ext }) catch @panic("OOM");
            const cmd_exe = b.addExecutable(.{
                .name = cmd_name,
                .root_module = cmd_mod,
            });
            cmd_exe.setLinkerScript(b.path(if (arch == .x86_64) "src/user/x86_64/user.ld" else "src/user/user.ld"));
            const install_cmd = b.addInstallArtifact(cmd_exe, .{});
            b.getInstallStep().dependOn(&install_cmd.step);
            cmds_step.dependOn(&install_cmd.step);
        }

        // TCPIP checks what comes from the network, so it keeps its safety checks.
        const zmoltcp_mod = b.createModule(.{
            .root_source_file = b.path("third_party/zmoltcp/src/root.zig"),
            .target = user_target,
            .optimize = .ReleaseSafe,
        });
        zmoltcp_mod.addAnonymousImport("zv", .{ .root_source_file = b.path("src/user/cmd/tcpip/zv.zig") });
        const tcpip_mod = b.createModule(.{
            .root_source_file = b.path("src/user/cmd/tcpip/tcpip.zig"),
            .target = user_target,
            .optimize = .ReleaseSafe,
            .strip = true,
        });
        tcpip_mod.addImport("libtdos", libtdos_mod);
        tcpip_mod.addImport("zmoltcp", zmoltcp_mod);
        if (arch == .x86_64) {
            tcpip_mod.addAssemblyFile(b.path("src/user/x86_64/crt0.S"));
        } else {
            tcpip_mod.addIncludePath(b.path("src/arch/riscv"));
            tcpip_mod.addAssemblyFile(b.path("src/user/crt0.S"));
        }
        const tcpip_exe = b.addExecutable(.{
            .name = std.fmt.allocPrint(b.allocator, "TCPIP.{s}", .{user_ext}) catch @panic("OOM"),
            .root_module = tcpip_mod,
        });
        tcpip_exe.setLinkerScript(b.path(if (arch == .x86_64) "src/user/x86_64/user.ld" else "src/user/user.ld"));
        const install_tcpip = b.addInstallArtifact(tcpip_exe, .{});
        b.getInstallStep().dependOn(&install_tcpip.step);
        cmds_step.dependOn(&install_tcpip.step);
    }

    // Step 1.7 post-link `.tdos_par` ELF stamping tool (`zig build par -- <in.elf> <new.par> -o <out.elf>`).
    const sysgen_par_host_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/sysgen_par.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const par_tool_mod = b.createModule(.{
        .root_source_file = b.path("tools/par_tool.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    par_tool_mod.addImport("sysgen_par", sysgen_par_host_mod);
    const par_tool_exe = b.addExecutable(.{
        .name = "par_tool",
        .root_module = par_tool_mod,
    });
    const run_par_tool = b.addRunArtifact(par_tool_exe);
    run_par_tool.addPassthruArgs();
    const par_step = b.step("par", "Patch .tdos_par section in a built kernel ELF");
    par_step.dependOn(&run_par_tool.step);

    // Host unit tests for `.PAR` parser, `SysConfig` layout, `memmgr`, `link_v3`,
    // `msgfmt`, `netmgr`, `netreq`, `vfs`, and `cmdint`.
    const par_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/sysgen_par.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const par_tests = b.addTest(.{
        .root_module = par_test_mod,
    });
    const mem_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/memmgr.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const mem_tests = b.addTest(.{
        .root_module = mem_test_mod,
    });
    const link_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/link_v3.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const link_tests = b.addTest(.{
        .root_module = link_test_mod,
    });
    const msgfmt_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/msgfmt.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const msgfmt_tests = b.addTest(.{
        .root_module = msgfmt_test_mod,
    });
    const netmgr_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/netmgr.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const netmgr_tests = b.addTest(.{
        .root_module = netmgr_test_mod,
    });
    const netreq_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/netreq.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const netreq_tests = b.addTest(.{
        .root_module = netreq_test_mod,
    });
    const vfs_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/vfs.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const vfs_tests = b.addTest(.{
        .root_module = vfs_test_mod,
    });
    const vterm_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/vterm.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const vterm_tests = b.addTest(.{
        .root_module = vterm_test_mod,
    });
    const uart_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/uart16550.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const vt100_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/vt100.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const vga_text_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/vga_text.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const vga_text_options = b.addOptions();
    vga_text_options.addOption(bool, "has_conpic", true);
    vga_text_tests.root_module.addImport("build_options", vga_text_options.createModule());
    const pano_vga_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/pano_vga.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const pano_far_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/pano_far.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const pano_cpu2_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/pano_cpu2.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const usb_msc_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/usb_msc.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const xhci_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/xhci.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const i8042_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/i8042.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const usb_serial_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/usb_serial.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const uart_comm_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/uart_comm.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const driver_file_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/driver_file.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const net_port_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/net_port.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const pci_serial_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/pci_serial.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const commgr_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel/commgr.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    // Both also run the tests of usb_bus.zig, and usb_kbd.zig those of hid_keys.zig.
    const isp1760_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/isp1760.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const usb_kbd_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/drivers/usb_kbd.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const osntry_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/osntry.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const osntry_tests = b.addTest(.{
        .root_module = osntry_test_mod,
    });
    const cmdint_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/cmdint.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const cmdint_tests = b.addTest(.{
        .root_module = cmdint_test_mod,
    });
    const domgr_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/domgr.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const domgr_tests = b.addTest(.{
        .root_module = domgr_test_mod,
    });
    const session_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/session.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const session_tests = b.addTest(.{
        .root_module = session_test_mod,
    });
    const user_mem_test_mod = b.createModule(.{
        .root_source_file = b.path("src/arch/riscv/user_mem.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const user_mem_tests = b.addTest(.{
        .root_module = user_mem_test_mod,
    });
    const user_mem_x64_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/arch/x86_64/user_mem.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const elf_load_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/elf_load.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const elf_load_tests = b.addTest(.{
        .root_module = elf_load_test_mod,
    });
    const lod386_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel/lod386.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const cpmsup_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel/cpmsup.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const autlod_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel/autlod.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const svctab_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel/svctab.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const telnet_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/user/cmd/telnetd/protocol.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const mex_telnet_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/user/cmd/mex/telnet.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const logon_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel/logon.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const users_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/user/libtdos/users.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const user_logon_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/user/libtdos/logon.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const netfrm_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel/netfrm.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const conrdr_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel/conrdr.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const random_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel/random.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const usrsup_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel/usrsup.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const socmgr_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel/socmgr.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const tcpip_config_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/user/cmd/tcpip/config.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const lazy_user_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/arch/lazy_user.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const emu86_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel/emu86.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const par_tool_test_mod = b.createModule(.{
        .root_source_file = b.path("tools/par_tool.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    par_tool_test_mod.addImport("sysgen_par", sysgen_par_host_mod);
    const par_tool_tests = b.addTest(.{
        .root_module = par_tool_test_mod,
    });
    const path_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/user/libtdos/path.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const args_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/user/libtdos/args.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const wildcard_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/user/libtdos/wildcard.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const date_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/user/libtdos/date.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const blkdev_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel/blkdev.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const blkdev_tests = b.addTest(.{
        .root_module = blkdev_test_mod,
    });
    const virtio_blk_test_mod = b.createModule(.{
        .root_source_file = b.path("src/drivers/virtio_blk.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const virtio_blk_tests = b.addTest(.{
        .root_module = virtio_blk_test_mod,
    });
    const prompt_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/user/libtdos/prompt.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const mbr_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/user/libtdos/mbr.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const libtdos_host_mod = b.createModule(.{
        .root_source_file = b.path("src/user/libtdos/libtdos.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const delete_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/delete.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    delete_test_mod.addImport("libtdos", libtdos_host_mod);
    const delete_tests = b.addTest(.{ .root_module = delete_test_mod });
    const rename_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/rename.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    rename_test_mod.addImport("libtdos", libtdos_host_mod);
    const rename_tests = b.addTest(.{ .root_module = rename_test_mod });
    const copy_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/copy.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    copy_test_mod.addImport("libtdos", libtdos_host_mod);
    const copy_tests = b.addTest(.{ .root_module = copy_test_mod });

    const ls_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/ls.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    ls_test_mod.addImport("libtdos", libtdos_host_mod);
    const ls_tests = b.addTest(.{ .root_module = ls_test_mod });

    const cp_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/cp.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    cp_test_mod.addImport("libtdos", libtdos_host_mod);
    const cp_tests = b.addTest(.{ .root_module = cp_test_mod });

    const rm_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/rm.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    rm_test_mod.addImport("libtdos", libtdos_host_mod);
    const rm_tests = b.addTest(.{ .root_module = rm_test_mod });
    const more_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/more.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    more_test_mod.addImport("libtdos", libtdos_host_mod);
    const more_tests = b.addTest(.{ .root_module = more_test_mod });
    const cat_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/cat.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    cat_test_mod.addImport("libtdos", libtdos_host_mod);
    const cat_tests = b.addTest(.{ .root_module = cat_test_mod });
    const grep_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/grep.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    grep_test_mod.addImport("libtdos", libtdos_host_mod);
    const grep_tests = b.addTest(.{ .root_module = grep_test_mod });
    const sort_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/sort.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    sort_test_mod.addImport("libtdos", libtdos_host_mod);
    const sort_tests = b.addTest(.{ .root_module = sort_test_mod });
    const set_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/set.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    set_test_mod.addImport("libtdos", libtdos_host_mod);
    const set_tests = b.addTest(.{ .root_module = set_test_mod });
    const show_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/show.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    show_test_mod.addImport("libtdos", libtdos_host_mod);
    const show_tests = b.addTest(.{ .root_module = show_test_mod });
    const label_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/label.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    label_test_mod.addImport("libtdos", libtdos_host_mod);
    const label_tests = b.addTest(.{ .root_module = label_test_mod });
    const do_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/do.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    do_test_mod.addImport("libtdos", libtdos_host_mod);
    const do_tests = b.addTest(.{ .root_module = do_test_mod });
    const format_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/format.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    format_test_mod.addImport("libtdos", libtdos_host_mod);
    const format_tests = b.addTest(.{ .root_module = format_test_mod });
    const update_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/update.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    update_test_mod.addImport("libtdos", libtdos_host_mod);
    const update_tests = b.addTest(.{ .root_module = update_test_mod });
    const fpgaupd_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/fpgaupd.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    fpgaupd_test_mod.addImport("libtdos", libtdos_host_mod);
    const fpgaupd_tests = b.addTest(.{ .root_module = fpgaupd_test_mod });
    const cpu2_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/cpu2.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    cpu2_test_mod.addImport("libtdos", libtdos_host_mod);
    const cpu2_tests = b.addTest(.{ .root_module = cpu2_test_mod });
    const view_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/view.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    view_test_mod.addImport("libtdos", libtdos_host_mod);
    const view_tests = b.addTest(.{ .root_module = view_test_mod });
    const verify_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/verify.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    verify_test_mod.addImport("libtdos", libtdos_host_mod);
    const verify_tests = b.addTest(.{ .root_module = verify_test_mod });
    const change_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/change.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    change_test_mod.addImport("libtdos", libtdos_host_mod);
    const change_tests = b.addTest(.{ .root_module = change_test_mod });
    const fixdir_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/fixdir.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    fixdir_test_mod.addImport("libtdos", libtdos_host_mod);
    const fixdir_tests = b.addTest(.{ .root_module = fixdir_test_mod });
    const fixmap_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user/cmd/fixmap.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    fixmap_test_mod.addImport("libtdos", libtdos_host_mod);
    const fixmap_tests = b.addTest(.{ .root_module = fixmap_test_mod });
    const run_par_tests = b.addRunArtifact(par_tests);
    const run_mem_tests = b.addRunArtifact(mem_tests);
    const run_link_tests = b.addRunArtifact(link_tests);
    const run_msgfmt_tests = b.addRunArtifact(msgfmt_tests);
    const run_netmgr_tests = b.addRunArtifact(netmgr_tests);
    const run_netreq_tests = b.addRunArtifact(netreq_tests);
    const run_vfs_tests = b.addRunArtifact(vfs_tests);
    const run_vterm_tests = b.addRunArtifact(vterm_tests);
    const run_uart_tests = b.addRunArtifact(uart_tests);
    const run_vt100_tests = b.addRunArtifact(vt100_tests);
    const run_isp1760_tests = b.addRunArtifact(isp1760_tests);
    const run_usb_msc_tests = b.addRunArtifact(usb_msc_tests);
    const run_usb_kbd_tests = b.addRunArtifact(usb_kbd_tests);
    const run_osntry_tests = b.addRunArtifact(osntry_tests);
    const run_cmdint_tests = b.addRunArtifact(cmdint_tests);
    const run_domgr_tests = b.addRunArtifact(domgr_tests);
    const run_session_tests = b.addRunArtifact(session_tests);
    const run_user_mem_tests = b.addRunArtifact(user_mem_tests);
    const run_elf_load_tests = b.addRunArtifact(elf_load_tests);
    const run_par_tool_tests = b.addRunArtifact(par_tool_tests);
    const run_path_tests = b.addRunArtifact(path_tests);
    const run_args_tests = b.addRunArtifact(args_tests);
    const run_wildcard_tests = b.addRunArtifact(wildcard_tests);
    const run_date_tests = b.addRunArtifact(date_tests);
    const run_blkdev_tests = b.addRunArtifact(blkdev_tests);
    const run_virtio_blk_tests = b.addRunArtifact(virtio_blk_tests);
    const run_prompt_tests = b.addRunArtifact(prompt_tests);
    const run_mbr_tests = b.addRunArtifact(mbr_tests);
    const run_delete_tests = b.addRunArtifact(delete_tests);
    const run_rename_tests = b.addRunArtifact(rename_tests);
    const run_copy_tests = b.addRunArtifact(copy_tests);
    const run_ls_tests = b.addRunArtifact(ls_tests);
    const run_cp_tests = b.addRunArtifact(cp_tests);
    const run_rm_tests = b.addRunArtifact(rm_tests);
    const run_more_tests = b.addRunArtifact(more_tests);
    const run_cat_tests = b.addRunArtifact(cat_tests);
    const run_grep_tests = b.addRunArtifact(grep_tests);
    const run_sort_tests = b.addRunArtifact(sort_tests);
    const run_set_tests = b.addRunArtifact(set_tests);
    const run_show_tests = b.addRunArtifact(show_tests);
    const run_label_tests = b.addRunArtifact(label_tests);
    const run_do_tests = b.addRunArtifact(do_tests);
    const run_format_tests = b.addRunArtifact(format_tests);
    const run_verify_tests = b.addRunArtifact(verify_tests);
    const run_change_tests = b.addRunArtifact(change_tests);
    const run_fixdir_tests = b.addRunArtifact(fixdir_tests);
    const run_fixmap_tests = b.addRunArtifact(fixmap_tests);
    const test_step = b.step("test", "Run host unit tests for sysgen_par, memmgr, link_v3, msgfmt, netmgr, netreq, vfs, cmdint, domgr, user_mem, elf_load, par_tool, libtdos, blkdev, and virtio_blk");
    test_step.dependOn(&run_par_tests.step);
    const fat_read_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/platform/pano_g1/fat_read.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    }) });
    test_step.dependOn(&b.addRunArtifact(fat_read_tests).step);
    test_step.dependOn(&run_mem_tests.step);
    test_step.dependOn(&run_link_tests.step);
    test_step.dependOn(&run_msgfmt_tests.step);
    test_step.dependOn(&run_netmgr_tests.step);
    test_step.dependOn(&run_netreq_tests.step);
    test_step.dependOn(&run_vfs_tests.step);
    test_step.dependOn(&run_vterm_tests.step);
    test_step.dependOn(&run_uart_tests.step);
    test_step.dependOn(&run_vt100_tests.step);
    test_step.dependOn(&b.addRunArtifact(vga_text_tests).step);
    test_step.dependOn(&b.addRunArtifact(pano_vga_tests).step);
    test_step.dependOn(&b.addRunArtifact(pano_cpu2_tests).step);
    test_step.dependOn(&b.addRunArtifact(pano_far_tests).step);
    test_step.dependOn(&b.addRunArtifact(i8042_tests).step);
    test_step.dependOn(&run_isp1760_tests.step);
    test_step.dependOn(&run_usb_msc_tests.step);
    test_step.dependOn(&b.addRunArtifact(xhci_tests).step);
    const usb_eth_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/drivers/usb_eth.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(usb_eth_tests).step);
    const usb_port_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/drivers/usb_port.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(usb_port_tests).step);
    const asix_eth_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/drivers/asix_eth.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(asix_eth_tests).step);
    const realtek_eth_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/drivers/realtek_eth.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(realtek_eth_tests).step);
    const framebuffer_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/drivers/framebuffer.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(framebuffer_tests).step);
    const conpic_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/drivers/conpic.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(conpic_tests).step);
    const ehci_off_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/drivers/ehci_off.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(ehci_off_tests).step);
    test_step.dependOn(&b.addRunArtifact(usb_serial_tests).step);
    test_step.dependOn(&b.addRunArtifact(uart_comm_tests).step);
    test_step.dependOn(&b.addRunArtifact(pci_serial_tests).step);
    test_step.dependOn(&b.addRunArtifact(driver_file_tests).step);
    test_step.dependOn(&b.addRunArtifact(net_port_tests).step);
    test_step.dependOn(&b.addRunArtifact(commgr_tests).step);
    test_step.dependOn(&run_usb_kbd_tests.step);
    test_step.dependOn(&run_osntry_tests.step);
    test_step.dependOn(&run_cmdint_tests.step);
    test_step.dependOn(&run_domgr_tests.step);
    test_step.dependOn(&run_session_tests.step);
    test_step.dependOn(&run_user_mem_tests.step);
    if (b.graph.host.result.cpu.arch == .x86_64) {
        test_step.dependOn(&b.addRunArtifact(user_mem_x64_tests).step);
    }
    test_step.dependOn(&run_elf_load_tests.step);
    test_step.dependOn(&b.addRunArtifact(lod386_tests).step);
    test_step.dependOn(&b.addRunArtifact(cpmsup_tests).step);
    test_step.dependOn(&b.addRunArtifact(emu86_tests).step);
    test_step.dependOn(&b.addRunArtifact(autlod_tests).step);
    test_step.dependOn(&b.addRunArtifact(svctab_tests).step);
    test_step.dependOn(&b.addRunArtifact(logon_tests).step);
    test_step.dependOn(&b.addRunArtifact(telnet_tests).step);
    test_step.dependOn(&b.addRunArtifact(mex_telnet_tests).step);
    test_step.dependOn(&b.addRunArtifact(users_tests).step);
    test_step.dependOn(&b.addRunArtifact(user_logon_tests).step);
    test_step.dependOn(&b.addRunArtifact(lazy_user_tests).step);
    test_step.dependOn(&b.addRunArtifact(netfrm_tests).step);
    test_step.dependOn(&b.addRunArtifact(conrdr_tests).step);
    test_step.dependOn(&b.addRunArtifact(random_tests).step);
    test_step.dependOn(&b.addRunArtifact(usrsup_tests).step);
    test_step.dependOn(&b.addRunArtifact(socmgr_tests).step);
    test_step.dependOn(&b.addRunArtifact(tcpip_config_tests).step);
    test_step.dependOn(&run_par_tool_tests.step);
    test_step.dependOn(&run_path_tests.step);
    test_step.dependOn(&run_args_tests.step);
    test_step.dependOn(&run_wildcard_tests.step);
    test_step.dependOn(&run_date_tests.step);
    test_step.dependOn(&run_blkdev_tests.step);
    test_step.dependOn(&run_virtio_blk_tests.step);
    test_step.dependOn(&run_prompt_tests.step);
    test_step.dependOn(&run_mbr_tests.step);
    test_step.dependOn(&run_delete_tests.step);
    test_step.dependOn(&run_rename_tests.step);
    test_step.dependOn(&run_copy_tests.step);
    test_step.dependOn(&run_ls_tests.step);
    test_step.dependOn(&run_cp_tests.step);
    test_step.dependOn(&run_rm_tests.step);
    test_step.dependOn(&run_more_tests.step);
    test_step.dependOn(&run_cat_tests.step);
    test_step.dependOn(&run_grep_tests.step);
    test_step.dependOn(&run_sort_tests.step);
    test_step.dependOn(&run_set_tests.step);
    test_step.dependOn(&run_show_tests.step);
    test_step.dependOn(&run_label_tests.step);
    test_step.dependOn(&run_do_tests.step);
    test_step.dependOn(&run_format_tests.step);
    test_step.dependOn(&b.addRunArtifact(update_tests).step);
    test_step.dependOn(&b.addRunArtifact(fpgaupd_tests).step);
    test_step.dependOn(&b.addRunArtifact(cpu2_tests).step);
    test_step.dependOn(&b.addRunArtifact(view_tests).step);
    test_step.dependOn(&run_verify_tests.step);
    test_step.dependOn(&run_change_tests.step);
    test_step.dependOn(&run_fixdir_tests.step);
    test_step.dependOn(&run_fixmap_tests.step);
}
