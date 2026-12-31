//! Post-link `.tdos_par` ELF section patcher (`zig build par -- <in.elf> <new.par> -o <out.elf>`).
//!
//! Supports both ELF64 (`tdos-rv64.elf`) and ELF32 (`tdos-rv32.elf`) without rebuilding
//! the kernel. Preserves the kernel's compiled circuit driver binding (`CKTDRA`..`CKTDRD`)
//! from the existing `.tdos_par` block.

const std = @import("std");
const Io = std.Io;
const sysgen_par = @import("sysgen_par");

pub const PatchError = error{
    InvalidElf,
    UnsupportedElfEndian,
    UnsupportedElfClass,
    MissingShstrtab,
    MissingTdosParSection,
    InvalidTdosParSize,
    InvalidTdosParHeader,
    UnsupportedTargetArch,
};

pub fn patchElfBytes(
    elf_bytes: []u8,
    par_source: []const u8,
    diag: ?*sysgen_par.ParseDiagnostic,
) (PatchError || sysgen_par.ParseError)!sysgen_par.SysConfig {
    if (elf_bytes.len < std.elf.EI_NIDENT) return error.InvalidElf;
    if (!std.mem.eql(u8, elf_bytes[0..4], std.elf.MAGIC)) return error.InvalidElf;
    if (elf_bytes[std.elf.EI_DATA] != std.elf.ELFDATA2LSB) return error.UnsupportedElfEndian;
    if (elf_bytes[std.elf.EI_VERSION] != 1) return error.InvalidElf;

    return switch (elf_bytes[std.elf.EI_CLASS]) {
        std.elf.ELFCLASS64 => patchTyped(std.elf.Elf64.Ehdr, std.elf.Elf64.Shdr, elf_bytes, par_source, diag),
        std.elf.ELFCLASS32 => patchTyped(std.elf.Elf32.Ehdr, std.elf.Elf32.Shdr, elf_bytes, par_source, diag),
        else => error.UnsupportedElfClass,
    };
}

fn readStruct(comptime T: type, bytes: []const u8, offset: usize) PatchError!T {
    const end = std.math.add(usize, offset, @sizeOf(T)) catch return error.InvalidElf;
    if (end > bytes.len) return error.InvalidElf;
    var out: T = undefined;
    @memcpy(std.mem.asBytes(&out), bytes[offset..end]);
    return out;
}

fn sliceRange(bytes: []const u8, offset_u64: u64, size_u64: u64) PatchError!struct { start: usize, end: usize } {
    if (offset_u64 > std.math.maxInt(usize) or size_u64 > std.math.maxInt(usize)) {
        return error.InvalidElf;
    }
    const start: usize = @intCast(offset_u64);
    const len: usize = @intCast(size_u64);
    const end = std.math.add(usize, start, len) catch return error.InvalidElf;
    if (end > bytes.len) return error.InvalidElf;
    return .{ .start = start, .end = end };
}

fn cstrAt(strtab: []const u8, off: usize) []const u8 {
    if (off >= strtab.len) return "";
    const tail = strtab[off..];
    const nul = std.mem.indexOfScalar(u8, tail, 0) orelse tail.len;
    return tail[0..nul];
}

fn extractBindings(existing: *const sysgen_par.SysConfig) sysgen_par.GenDriverBindings {
    var bindings: sysgen_par.GenDriverBindings = .{};
    const count: usize = @min(@as(usize, existing.nmbckt), existing.cktast.len);
    for (0..count) |i| {
        const entry = existing.cktast[i];
        if (entry.driver == .none) continue;
        switch (entry.slot) {
            .cktdra => bindings.cktdra = entry.driver,
            .cktdrb => bindings.cktdrb = entry.driver,
            .cktdrc => bindings.cktdrc = entry.driver,
            .cktdrd => bindings.cktdrd = entry.driver,
            .none => {
                if (i == 0 and bindings.cktdra == .none) {
                    bindings.cktdra = entry.driver;
                }
            },
        }
    }
    // Ensure CKTDRA is populated if cktast[0] has a compiled driver.
    if (bindings.cktdra == .none and existing.cktast[0].driver != .none) {
        bindings.cktdra = existing.cktast[0].driver;
    }
    return bindings;
}

fn patchTyped(
    comptime Ehdr: type,
    comptime Shdr: type,
    elf_bytes: []u8,
    par_source: []const u8,
    diag: ?*sysgen_par.ParseDiagnostic,
) (PatchError || sysgen_par.ParseError)!sysgen_par.SysConfig {
    const ehdr = try readStruct(Ehdr, elf_bytes, 0);
    if (ehdr.version != 1 or ehdr.ehsize != @sizeOf(Ehdr)) return error.InvalidElf;
    switch (ehdr.machine) {
        std.elf.EM.RISCV, std.elf.EM.X86_64, std.elf.EM.AARCH64 => {},
        else => return error.UnsupportedTargetArch,
    }
    if (ehdr.shoff == 0 or ehdr.shnum == 0 or ehdr.shentsize != @sizeOf(Shdr)) {
        return error.InvalidElf;
    }
    if (ehdr.shstrndx == std.elf.SHN_UNDEF or ehdr.shstrndx >= ehdr.shnum) {
        return error.MissingShstrtab;
    }

    const sh_table_bytes = std.math.mul(u64, ehdr.shnum, @sizeOf(Shdr)) catch return error.InvalidElf;
    const sh_table_range = try sliceRange(elf_bytes, ehdr.shoff, sh_table_bytes);

    const str_shdr_off = sh_table_range.start + @as(usize, ehdr.shstrndx) * @sizeOf(Shdr);
    const str_shdr = try readStruct(Shdr, elf_bytes, str_shdr_off);
    if (str_shdr.type != std.elf.SHT.STRTAB) return error.MissingShstrtab;
    const str_range = try sliceRange(elf_bytes, str_shdr.offset, str_shdr.size);
    const shstrtab = elf_bytes[str_range.start..str_range.end];

    var found_shdr: ?Shdr = null;
    for (0..ehdr.shnum) |i| {
        const sh_off = sh_table_range.start + i * @sizeOf(Shdr);
        const sh = try readStruct(Shdr, elf_bytes, sh_off);
        const name = cstrAt(shstrtab, sh.name);
        if (std.mem.eql(u8, name, ".tdos_par")) {
            found_shdr = sh;
            break;
        }
    }

    const par_shdr = found_shdr orelse return error.MissingTdosParSection;
    if (par_shdr.type == std.elf.SHT.NOBITS) return error.InvalidTdosParSize;
    if (par_shdr.size != @sizeOf(sysgen_par.SysConfig)) return error.InvalidTdosParSize;

    const par_range = try sliceRange(elf_bytes, par_shdr.offset, par_shdr.size);
    var existing: sysgen_par.SysConfig = undefined;
    @memcpy(std.mem.asBytes(&existing), elf_bytes[par_range.start..par_range.end]);

    if (!std.mem.eql(u8, &existing.magic, &sysgen_par.MAGIC) or
        existing.version != sysgen_par.VERSION or
        existing.struct_size != @sizeOf(sysgen_par.SysConfig) or
        !existing.isValid())
    {
        return error.InvalidTdosParHeader;
    }

    var bindings = extractBindings(&existing);
    bindings.max_tpamb = if (Ehdr == std.elf.Elf32.Ehdr)
        sysgen_par.MAX_TPAMB_RV32
    else if (ehdr.machine == .X86_64)
        sysgen_par.MAX_TPAMB_X64
    else
        sysgen_par.MAX_TPAMB_RV64;
    const new_cfg = try sysgen_par.parsePar(par_source, bindings, diag);

    @memcpy(elf_bytes[par_range.start..par_range.end], std.mem.asBytes(&new_cfg));
    return new_cfg;
}

const CliArgs = struct {
    input_elf: []const u8,
    par_file: []const u8,
    output_elf: []const u8,
};

fn parseCliArgs(args: []const [:0]const u8) !CliArgs {
    var pos: [2][]const u8 = undefined;
    var pos_count: usize = 0;
    var output_elf: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i >= args.len) return error.MissingOutputPath;
            output_elf = args[i];
        } else if (std.mem.startsWith(u8, arg, "-o") and arg.len > 2) {
            output_elf = arg[2..];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownFlag;
        } else {
            if (pos_count >= 2) return error.TooManyArgs;
            pos[pos_count] = arg;
            pos_count += 1;
        }
    }

    if (pos_count != 2 or output_elf == null) return error.InvalidUsage;
    return .{
        .input_elf = pos[0],
        .par_file = pos[1],
        .output_elf = output_elf.?,
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    const cli = parseCliArgs(args) catch {
        std.process.fatal(
            "usage: zig build par -- <input.elf> <new.par> -o <output.elf>",
            .{},
        );
    };

    const elf_bytes = Io.Dir.cwd().readFileAlloc(
        init.io,
        cli.input_elf,
        arena,
        .limited(32 * 1024 * 1024),
    ) catch |err| {
        std.process.fatal("unable to read ELF '{s}': {s}", .{ cli.input_elf, @errorName(err) });
    };

    const par_source = Io.Dir.cwd().readFileAlloc(
        init.io,
        cli.par_file,
        arena,
        .limited(1024 * 1024),
    ) catch |err| {
        std.process.fatal("unable to read .PAR '{s}': {s}", .{ cli.par_file, @errorName(err) });
    };

    var diag: sysgen_par.ParseDiagnostic = .{};
    const new_cfg = patchElfBytes(elf_bytes, par_source, &diag) catch |err| {
        if (diag.line > 0) {
            std.process.fatal("{s}:{d}: {s} ({s}) near '{s}'", .{
                cli.par_file,
                diag.line,
                @errorName(err),
                diag.detail,
                diag.token,
            });
        }
        std.process.fatal("failed to patch '{s}': {s}", .{ cli.input_elf, @errorName(err) });
    };

    Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = cli.output_elf,
        .data = elf_bytes,
    }) catch |err| {
        std.process.fatal("unable to write '{s}': {s}", .{ cli.output_elf, @errorName(err) });
    };

    var out_buf: [256]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(init.io, &out_buf);
    const out = &stdout_writer.interface;
    try out.print(
        "Patched {s} -> {s}: DEFDID=0x{x:0>4} TPAMB={d} AUTUSR=0x{x:0>2} NMBCKT={d} CKTAST[0]=(0x{x:0>4}, {s})\n",
        .{
            cli.input_elf,
            cli.output_elf,
            new_cfg.defdid,
            new_cfg.tpamb,
            new_cfg.autusr,
            new_cfg.nmbckt,
            new_cfg.cktast[0].addr,
            @tagName(new_cfg.cktast[0].driver),
        },
    );
    try out.flush();
}

// --- Host unit tests ---

fn buildSyntheticElf(
    comptime Ehdr: type,
    comptime Shdr: type,
    elf_class: u8,
    include_par: bool,
    initial_cfg: sysgen_par.SysConfig,
) [1024]u8 {
    var buf: [1024]u8 = @splat(0);
    const shstrtab = "\x00.shstrtab\x00.tdos_par\x00";
    const str_off: usize = 64;
    const par_off: usize = 96;
    const sh_off: usize = 336;
    const shnum: u16 = if (include_par) 3 else 2;

    var ehdr: Ehdr = std.mem.zeroes(Ehdr);
    ehdr.ident = .{
        .magic = std.elf.MAGIC.*,
        .class = @enumFromInt(elf_class),
        .data = @enumFromInt(std.elf.ELFDATA2LSB),
        .version = 1,
        .osabi = .NONE,
        .abiversion = 0,
    };
    ehdr.type = std.elf.ET.EXEC;
    ehdr.machine = std.elf.EM.RISCV;
    ehdr.version = 1;
    ehdr.ehsize = @sizeOf(Ehdr);
    ehdr.shoff = sh_off;
    ehdr.shentsize = @sizeOf(Shdr);
    ehdr.shnum = shnum;
    ehdr.shstrndx = 1;
    @memcpy(buf[0..@sizeOf(Ehdr)], std.mem.asBytes(&ehdr));

    @memcpy(buf[str_off .. str_off + shstrtab.len], shstrtab);
    @memcpy(buf[par_off .. par_off + @sizeOf(sysgen_par.SysConfig)], std.mem.asBytes(&initial_cfg));

    // Section 0: SHT_NULL
    // Section 1: .shstrtab
    var sh_str: Shdr = std.mem.zeroes(Shdr);
    sh_str.name = 1;
    sh_str.type = std.elf.SHT.STRTAB;
    sh_str.offset = str_off;
    sh_str.size = shstrtab.len;
    @memcpy(buf[sh_off + @sizeOf(Shdr) .. sh_off + 2 * @sizeOf(Shdr)], std.mem.asBytes(&sh_str));

    if (include_par) {
        var sh_par: Shdr = std.mem.zeroes(Shdr);
        sh_par.name = 11; // ".tdos_par"
        sh_par.type = std.elf.SHT.PROGBITS;
        sh_par.offset = par_off;
        sh_par.size = @sizeOf(sysgen_par.SysConfig);
        @memcpy(buf[sh_off + 2 * @sizeOf(Shdr) .. sh_off + 3 * @sizeOf(Shdr)], std.mem.asBytes(&sh_par));
    }

    return buf;
}

test "par_tool stamps ELF64 and ELF32 .tdos_par and preserves driver binding" {
    var base_cfg = sysgen_par.SysConfig.defaultConfig();
    base_cfg.cktast[0] = .{ .addr = 0x0100, .driver = .cktvio, .slot = .cktdra };

    const new_par =
        \\AUTUSR = 0x82
        \\DEFDID = (0x0102)
        \\CKTAST = (0x0100),(CKTDRA)
        \\TPAMB = 12
    ;

    var elf64 = buildSyntheticElf(std.elf.Elf64.Ehdr, std.elf.Elf64.Shdr, std.elf.ELFCLASS64, true, base_cfg);
    const out64 = try patchElfBytes(&elf64, new_par, null);
    try std.testing.expectEqual(@as(u8, 0x82), out64.autusr);
    try std.testing.expectEqual(@as(u16, 0x0102), out64.defdid);
    try std.testing.expectEqual(@as(u16, 12), out64.tpamb);
    try std.testing.expectEqual(sysgen_par.CircuitDriver.cktvio, out64.cktast[0].driver);

    var stamped64: sysgen_par.SysConfig = undefined;
    @memcpy(std.mem.asBytes(&stamped64), elf64[96 .. 96 + @sizeOf(sysgen_par.SysConfig)]);
    try std.testing.expectEqual(@as(u8, 0x82), stamped64.autusr);
    try std.testing.expectEqual(@as(u16, 12), stamped64.tpamb);

    var elf32 = buildSyntheticElf(std.elf.Elf32.Ehdr, std.elf.Elf32.Shdr, std.elf.ELFCLASS32, true, base_cfg);
    const out32 = try patchElfBytes(&elf32, new_par, null);
    try std.testing.expectEqual(@as(u8, 0x82), out32.autusr);
    try std.testing.expectEqual(@as(u16, 12), out32.tpamb);
    try std.testing.expectEqual(sysgen_par.CircuitDriver.cktvio, out32.cktast[0].driver);
}

test "par_tool rejects missing section, bad magic, unknown key, and invalid TPAMB" {
    var base_cfg = sysgen_par.SysConfig.defaultConfig();
    base_cfg.cktast[0] = .{ .addr = 0x0100, .driver = .cktvio, .slot = .cktdra };

    const valid_par =
        \\CKTAST = (0x0100),(CKTDRA)
        \\TPAMB = 12
    ;

    var no_sec = buildSyntheticElf(std.elf.Elf64.Ehdr, std.elf.Elf64.Shdr, std.elf.ELFCLASS64, false, base_cfg);
    try std.testing.expectError(error.MissingTdosParSection, patchElfBytes(&no_sec, valid_par, null));

    var bad_magic_cfg = base_cfg;
    bad_magic_cfg.magic = .{ 'B', 'A', 'D', '!' };
    var bad_magic = buildSyntheticElf(std.elf.Elf64.Ehdr, std.elf.Elf64.Shdr, std.elf.ELFCLASS64, true, bad_magic_cfg);
    try std.testing.expectError(error.InvalidTdosParHeader, patchElfBytes(&bad_magic, valid_par, null));

    var elf_ok = buildSyntheticElf(std.elf.Elf64.Ehdr, std.elf.Elf64.Shdr, std.elf.ELFCLASS64, true, base_cfg);
    var diag: sysgen_par.ParseDiagnostic = .{};
    try std.testing.expectError(error.UnknownParKey, patchElfBytes(&elf_ok, "BOGUS = 1\n", &diag));
    try std.testing.expectEqualStrings("BOGUS", diag.token);

    try std.testing.expectError(error.InvalidTpamb, patchElfBytes(&elf_ok, "CKTAST = (0x0100),(CKTDRA)\nTPAMB = 2045\n", null));
}
