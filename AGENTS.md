# AGENTS.md: working on TurboDOS-Zig

Portable multi-architecture TurboDOS kernel and slave OS in Zig (pinned to Zig 0.17.1).
The authoritative plan is `docs/plans/PLAN_TURBODOS_ZIG.md` in `TurboDOS/TurboDOS86`.

## Git workflow (required)

These rules apply to every agent and every change, including one-line and
documentation changes. Only John can waive one, for the change at hand.

1. **Never commit or push to `main`.** Check with `git status -sb` before editing and before committing.
2. **Start from the current default branch** (or stacked step branch when explicitly working on a multi-step sequence): `git fetch origin`, then `git switch -c TOPIC origin/main`.
3. **One subject per branch.** Split large work into clean, buildable commits.
4. **Stage files by name** and inspect `git diff --cached` before committing. Never commit build outputs (`.zig-cache/`, `zig-out/`, `.tools/`, `*.elf`, `*.bin`).
5. **Push the branch and open a pull request.**
6. **Don't merge until John says so for that pull request.**
7. **Don't rewrite shared history.**

## Read the TurboDOS manuals first (required)

Read the relevant manuals before planning or implementing a module, and name the chapters in the pull request:

- `TurboDOS86/docs/manuals/8086-implementors-guide/` (`IIG1`, `IIG2`, `IIG4`, `IIG5`)
- `TurboDOS86/docs/manuals/8086-programmers-guide/`
- `TurboDOS86/NETREQ.A`, `NETMGR.A`, `MSGFMT.A`, `DSPCHR.A`, `LCLUSR.A`, `OSNTRY.A`, `CONMGR.A`
- `tdfsd/docs/link-protocol.md`

## Rules for Zig 0.17.1 & Architecture

- **Pinned toolchain:** `./fetch-zig.sh` installs Zig `0.17.1` to `.tools/zig`.
- **HAL boundary:** No file under `src/kernel/` may contain inline assembly, CSR/MSR access, MMIO addresses, or board-name checks.
- **User memory:** Access U-mode memory ONLY through `hal.copyFromUser` / `hal.copyToUser` (range-checked against `[0x1000, 0x2000)` and `[0x400000, 0x400000 + TPA)` with wraparound rejection and tight `sstatus.SUM`).
- **Structs:** Use `extern struct` + `comptime` size/offset checks for FCBs, wire frames, and headers (`u16 align(1)` in the 11-byte TurboDOS header). Use `packed struct` only for single-integer bitfields (e.g., PTEs).
- **Kernel build:** `-OReleaseSafe`, `.code_model = .medium` on RV64, `-d-f` (no FP in kernel; only the FP-clear routine uses `.option push`/`.option arch, +d`/`.option pop`).
- **Gating checks:** Build and test **both** RV64 (`-Dgen=sys/RV64SLV.GEN`) and RV32 (`-Dgen=sys/RV32SLV.GEN`) in every PR, reporting kernel binary sizes in the PR description.
- **Tests never use the running `turbodos-lab`:** `tests/run_qemu.sh` spawns its own temporary `tdfsd` with private directories and free ports.
