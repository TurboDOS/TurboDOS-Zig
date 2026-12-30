# TurboDOS-Zig

Portable multi-architecture TurboDOS kernel and slave operating system written in Zig (pinned to **Zig 0.17.1**), with minimal per-CPU assembly for boot, traps, and context switching.

## Plan & Architecture

See `docs/plans/PLAN_TURBODOS_ZIG.md` in [TurboDOS/TurboDOS86](https://github.com/TurboDOS/TurboDOS86) for the authoritative Phase 1–3 architecture, ABI, memory map, `.GEN`/`.PAR` system generation, and milestones.

- **Phase 1:** Diskless RISC-V slave OS targeting both `qemu-system-riscv64 -machine virt` (RV64) and `qemu-system-riscv32 -machine virt` (RV32) from one shared portable core (`src/kernel/`), talking to `tdfsd` over `virtio-net` (`EtherType 0x88B5`, Link Protocol v3).
- **Later Phases:** Local `FAT32`/`exFAT`, `NETSVC`/`ATTACH`, real RISC-V boards (VisionFive 2, Milk-V Duo S, RP2350), `TCC.R64`, and x86-64 `KER64` (TurboDOS 2.0).

## Quick Start

```sh
./fetch-zig.sh
.tools/zig build -Dgen=sys/RV64SLV.GEN
.tools/zig build -Dgen=sys/RV32SLV.GEN
TDFSD_BIN=/path/to/tdfsd ./tests/run_qemu.sh
```

`tests/run_qemu.sh` defaults `TDFSD_BIN` to `../tdfsd/tdfsd` (a `tdfsd` checkout beside `TurboDOS-Zig`) and accepts `SOAK_SECONDS` (default `15`) to control the keepalive soak duration.
