# TurboDOS-Zig Multi-Session & 8-Bit Passthrough Architecture (`TURBODOS_ZIG_SESSIONS`)

**Repository:** `TurboDOS/TurboDOS-Zig`  
**Related Plans:** `TurboDOS86/docs/plans/PLAN_TURBODOS_ZIG.md`, `TurboDOS86/docs/plans/PLAN_MULTITASKING_TCPIP.md`, `docs/TURBODOS_ZIG_COMMANDS.md`  
**References Studied:** `TurboDOS86/docs/manuals/8086-implementors-guide/` (IIG1 "Process Level", IIG4 "Console Driver", IIG5 "User-Defined Functions" / `T-41`), `TurboDOS86/tools/tcpip386/telnet.c`, `TurboDOS86/pcsmp/CONVC.A`, `TurboDOS86/CONMGR.A`, `MJW-TDOS-Sources/src/{CONMDMPL.MAC,SETATTN.MAC,XM.MAC}`, `MJW-TDOS-Sources/16Bit/CONDRV.A`, QNX Neutrino, OpenVMS (`TTDRIVER`/`VTAn:`), LiberNT/NT  
**Status:** Steps S1, S2, and S3 (8-bit passthrough, per-process `SessionCtx`, and concurrent multi-session execution with per-process MMU/FP/RSP0 switching, PTY/UART focus switching, `T-41 SESCTL`, and `SESSION`) implemented; of Step S4 (Telnet/SSH integration), the pseudo terminals are implemented (`docs/TURBODOS_ZIG_TERMINALS.md`), Telnet and SSH come next.

---

## 1. Problem Statement

Today's Phase 1 `TurboDOS-Zig` kernel is **single-session**:
- `src/kernel/conmgr.zig`, `src/kernel/osntry.zig` (`osntry.state`), `src/kernel/cmdint.zig`, and `hal.mmuCreateUser()` all assume **one** local user process and **one** console (`uart16550`).
- `ATNCHR` (`0x13`, `Ctrl-S`) is always intercepted in both the UART ISR (`uart16550.zig`) and `conmgr.zig`. There is no way to switch a session into an **8-bit clean passthrough mode** for binary file transfers (XMODEM, YMODEM, ZMODEM, Kermit) or binary terminal protocols.

As `TurboDOS-Zig` moves into Phase 2/3 (multiple local consoles, serial ports, Telnet/SSH, `ATTACH`, `CAPTURE`, `BATCH`, and `KER64` on x86-64), we want **first-class multi-session support** and **clean 8-bit passthrough** built into the portable core from the ground up — without repeating the 16-bit hardware workarounds that `pcsmp` and Z80 TurboDOS needed.

---

## 2. Prior Art & Lessons Learned

### 2.1 `TurboDOS86/pcsmp` Multi-Session (`TCPIP.386` + `CONVC.A` + `MON32`)
- **How it works:** Each session is an AP (or future `vslave`) running a 1 MB V86 `OSSLAVES.SYS`. `TCPIP.386` calls `INT 0x30` `245..247` (`TDOS_CON_CTL` claim/release, `CON_READ`, `CON_WRITE`) to hijack an AP's shared console ring from local `CONVC` (`Alt-F1..F11`).
- **What works well:**
  - **Detach / reconnect:** When a TCP connection drops, the AP keeps running while `TCPIP.386` drains and discards output and tracks `owner[ap]` so the same user (or a privileged user) can reconnect or release it.
  - **Backpressure:** When the AP stops reading input, `telnet.c` stops draining `rx` (closing the TCP window); when the client stops reading output, `telnet.c` stops draining the AP console ring (blocking the AP).
- **Limits to overcome in `TurboDOS-Zig`:**
  - **Not 8-bit clean on Telnet:** `telnet.c` negotiates only `OPT_ECHO (1)` and `OPT_SGA (3)` — not `OPT_BINARY (0)` (RFC 856) — and inserts `NUL` after bare `\r` on output (`CR -> CR NUL`) while stripping `\n`/`\0` after `\r` on input.
  - **1-CPU / 1-VM per session:** Tying every session to a full V86 AP/vslave slice is necessary for 16-bit compatibility on `pcsmp`, but unnecessary in `TurboDOS-Zig`, where sessions can be lightweight kernel-scheduled `dspchr` processes sharing one or more CPUs.

### 2.2 `MJW-TDOS-Sources` Attention Disable (`CONMDM`, `SETATTN`, `XM`, `CONDRV.A`)
- Michael J. Winter solved binary file transfer (`XMODEM`) over TurboDOS consoles in 1991 with a **`T-41` user-defined module `"CONMDM  "`** (7 subfunctions) used both manually (`SETATTN OFF` / `SETATTN ON` / status query) and automatically by `XM.MAC` around every transfer:
  - **Disabling attention required two layers:**
    1. **`CONMGR` layer:** disabling `CKATTN` and `CONIN` attention checks (on Z80 1.43, he had to self-patch `RET` (`0xC9`) over `CKATTN` and `CONIN+3`!).
    2. **Driver ISR layer:** clearing **bit 7** of the serial driver's baud/mode byte (`CONBR` / `MODBR`, `AND 0x7F` to disable ISR-level `ATNCHR`/`RSTCHR` detection; `OR 0x80` to restore).
  - **Formfeed (`^L`) passthrough:** Subfunction `+2` (`STGTFF`) disabled `CONFF` substitution so `0x0C` bytes passed unmodified.
  - **Status query (`H = 0xFF`):** Non-mutating read returning `{attn_on, modem_on, ATNCHR, RSTCHR, CONFF, CONCLS}`.
- **Takeaway:** Never use self-modifying code in `TurboDOS-Zig`, and **always disable attention at both the driver ISR and `conmgr` layers** from one single per-console flag — with **automatic restore on program exit/fault** so a crashed transfer program can never leave a session without `ATNCHR`.

### 2.3 Architectural Ideas from QNX, OpenVMS, and LiberNT

| System | Relevant Concept | How It Applies to `TurboDOS-Zig` |
|---|---|---|
| **QNX Neutrino** | **Closest spiritual cousin to TurboDOS:** tiny microkernel + synchronous `MsgSend`/`MsgReceive`/`MsgReply` + transparent **Qnet** network messaging, plus separate out-of-band `devctl()` control on `devc-*` character drivers. | Model every session console (UART, VGA VC, PTY/Telnet/SSH, `ATTACH`) as a uniform **console endpoint** with an out-of-band `ctl()` path (`RAW_8BIT`, `ATN_ENABLE`, `DETACH`, `DRAIN`) completely separate from the byte stream. Keep `dspchr`/`memmgr`/`hal` minimal. |
| **OpenVMS** | **`TTDRIVER` `TT2$M_PASTHRU`** (true 8-bit passthrough disabling `^S`/`^Q` flow control, `^C`/`^Y` ASTs, and character translation, **auto-restored on image rundown**), **Virtual Terminals (`VTAn:`)** that outlive disconnect and support `DISCONNECT`/`CONNECT`, and per-session **Logical Names** (`SYS$INPUT`/`SYS$OUTPUT`). | Borrow `PASTHRU` semantics + automatic rundown restore (modernizing MJW's `SETATTN`), detachable virtual-terminal endpoints (`VTA`-style) for Telnet/SSH/serial, and per-session console indirection (`CAPTURE`, `ATTACH`, `DO` become clean filters on the endpoint). |
| **LiberNT / Windows NT** | Portable 64-bit HAL across `x86_64`/`aarch64`/`riscv64`, strict **Session 0 (services) vs Sessions `1..N` (interactive users)** isolation, and per-process handle tables. | Keep our strict HAL boundary and adopt clean **Session IDs** (`Session 0` = `NETMGR`/`NETSVC`/`SPOOLR`/daemons; `Sessions 1..N` = interactive/batch user shells), while **avoiding** NT's massive subsystem bloat (Win32/Registry/COM). |

---

## 3. Proposed Multi-Session Design for `TurboDOS-Zig`

### 3.1 Session Model (`SessionCtx`)
Introduce a first-class `SessionCtx` owned by each user shell process (stored in a process-local pointer on `dspchr.Process` so every syscall finds its own session in O(1) with zero global singletons):

```zig
pub const SessionId = u16; // 0 = kernel/service session, 1..N = user sessions

pub const SessionCtx = struct {
    id: SessionId,
    owner_user_id: [16]u8,        // authenticated user (for detach/reconnect checks)
    privileged: bool,

    // TurboDOS shell & syscall state (moved out of global osntry.state / netreq)
    user_num: u8,                 // current C-32 user (0..31)
    saved_user: u8,               // USRSAV restored on program exit
    current_drive: u8,            // current C-14 drive (0..15)
    user_dma_addr: usize,
    dma_buf: [128]u8,
    string_delim: u8,
    return_code: u16,
    last_lock_count_m1: u8,
    pending_cli_buf: [160]u8,
    pending_cli_len: usize,

    // Network session state (each session has its own server list / T-0 scope)
    net_session: netreq.Session,

    // Per-session console / virtual terminal endpoint (VMS VTA-style)
    vterm: *VTerm,

    // Per-session user address space & saved FP/SSE context (when running a program)
    mmu_ctx: ?hal.UserMmu,
    fp_state: hal.UserFpState,
    in_user_mode: bool,
};
```

**Why this matters:**
- **Zero interference between sessions (including `tdfsd`):** Each session's `dspchr` process owns a distinct non-zero TurboDOS process ID (`MSGPID` / `MSGOPR`, already allocated uniquely in `dspchr.zig`) and its own `netreq.Session` server list. On the wire, `tdfsd` keys open files and record locks by `(node, pid)`, so a `T-0` (`resetSession`) or fault in Session 2 closes **only** Session 2's open files and locks; Session 1 and `Session 0` services keep running untouched. *(Verification gate for Step S3: two concurrent sessions holding independent `C-42` record locks — aborting or ending Session 2 must release Session 2's lock while keeping Session 1's lock intact.)*
- **Scales cleanly:** Creating a new session allocates one `dspchr` process + `SessionCtx` + `VTerm` (~12 KB kernel RAM) — not a 1 MB VM. User TPA memory is allocated only while a program is actually running (or kept per active user program).
- **Multi-CPU ready (Phase 2/3):** Because session state is per-process rather than global, adding SMP cores only requires locking shared `dspchr` queues, `memmgr`, and `netmgr` — not rewriting `osntry`/`conmgr`/`cmdint`.

### 3.2 Virtual Terminal (`VTerm`) & Pluggable Transports (VMS `VTA` + QNX `devc`)
Separate the **session's terminal state** (`VTerm`, owned by the session) from the **physical/network transport** (`ConsoleTransport`, attached/detached dynamically):

```text
  [Session 1: CMDINT / Program]
               |
          conmgr.zig (per-session)
               |
         [ VTerm #1 ]  <--- modes: ATN_ENABLE, RAW_8BIT, FF_TRANSLATE, ECHO, ...
               |            buffers: rx_ring, tx_ring, detach_policy
               |  (attach / detach / reattach at runtime!)
       +-------+--------+----------+------------+
       |                |          |            |
  [UART0/COM1]     [VGA VC k]  [PTY/Telnet/  [Remote ATTACH
                                   SSH]       or Detached Sink]
```

- **Local console (`uart16550` / PC VGA `Alt-F1..Fn`):** Transport attaches directly to `VTerm #1..#k`.
- **Telnet / SSH (`TCPIP` / native Zig TCP):** Listener spawns (or reattaches to) a `VTerm` via a **PTY ring transport** (no `MON32` hardware console hijack required!).
  - When a client disconnects, `VTerm` switches its transport to `.detached` (optionally keeping a small scrollback ring or draining output like `pcsmp`, configurable idle timeout, reconnectable by `owner_user_id` or privileged user).
- **`CAPTURE ON/OFF` & `ATTACH`:** Become thin tee/proxy transports attached to a `VTerm` — no driver patching!

### 3.3 8-Bit Passthrough & Attention Control (`PASTHRU` + MJW `CONMDM` Semantics)

Each `VTerm` maintains two mode masks:
- `session_mode: ConsoleMode` — persistent mode set by session commands (e.g., `SETATTN OFF`)
- `program_mode: ?ConsoleMode` — temporary override set by the currently running program, **automatically cleared in `endProgramCleanup()`** on normal exit, fault, or abort!

```zig
pub const ConsoleMode = packed struct(u32) {
    atn_enable: bool = true,       // Intercept ATNCHR (0x13) in ISR & conmgr
    raw_8bit: bool = false,        // 8-bit clean RX/TX: no CR/LF/NUL/bit-7 mangling
    ff_translate: bool = false,    // Expand CONFF (^L) to CLSSTR
    echo_ctl: bool = true,         // Standard cooked line-editing behavior
    _reserved: u28 = 0,
};
```

**How `atn_enable == false` & `raw_8bit == true` behave end-to-end:**
1. **Driver / ISR layer (`uart16550.zig` / PTY):**
   - When `effective_mode.atn_enable == false`, the ISR does **NOT** flag or swallow `ATNCHR` (`0x13`) — every byte `0x00..0xFF` enters `rx_ring` verbatim (the clean equivalent of clearing bit 7 of `CONBR` in MJW's `CONDRV.A`).
   - When `effective_mode.raw_8bit == true`, no parity/bit-7 stripping, no `\r`→`\r\0` stuffing, and no `CONFF` substitution occur on either RX or TX.
2. **`conmgr.zig` layer:**
   - `checkAttention()` is a no-op when `atn_enable == false` (no self-patching `RET`!).
   - `C-6` (`C_RAWIO`, `DL = 0xFF/0xFE/0xFD` input, `0x00..0xFC` output) and `C-3`/`C-4` (`RCIFCN`/`RCOFCN`) pass all 256 byte values (`0x00..0xFF`) unmodified.
   - Note: `C-6` with `DL = 0xFD..0xFF` is already reserved as input subfunctions in CP/M 3 / TurboDOS, so binary TX of bytes `0x00..0xFF` uses **`C-4` (`RCOFCN` Raw Console Output)**, which passes straight to the driver in `CONMGR.A`. Leave **`C-2` (`C_WRITE`) unchanged** so its semantics never vary with console mode.
3. **Network transport layer (Telnet / SSH):**
   - **SSH:** Already 8-bit clean on the channel; toggling `atn_enable = false, raw_8bit = true` is immediately sufficient for XMODEM/YMODEM/ZMODEM/Kermit over SSH!
   - **Telnet:** When `raw_8bit` transitions `false -> true`, the Telnet transport negotiates **RFC 856 `IAC WILL BINARY` + `IAC DO BINARY`** (still escaping literal `0xFF` as `IAC IAC` on the wire per Telnet framing, and disabling `CR -> CR NUL` / `CR LF -> CR` conversions!). When `raw_8bit` returns `true -> false`, it restores NVT ASCII mode cleanly.
4. **Crash / abort safety & escape path while attention is off (OpenVMS rundown rule):**
   - A file-transfer program (`XMODEM`, `ZMODEM`, `KERMIT`) calls `T-41` to enter `raw_8bit = true, atn_enable = false` with `scope = program` (default).
   - If the program exits normally, faults, or its transport disconnects, `endProgramCleanup()` automatically resets `program_mode = null`, immediately restoring `ATNCHR` detection!
   - **Disk error prompt safety in raw mode:** When the running program has set `raw_8bit = true` via `program_mode`, incoming console bytes belong to the binary transfer stream rather than a human operator. In that state `conmgr.diskErrorPrompt()` prints the disk error message, auto-aborts (`'A'`), and drains incoming RX until the line has been quiet for 1 second (50 ticks) so binary payload bytes can neither answer `'I'`/`'R'` nor be executed as shell commands after abort. When `SETATTN OFF` or `SETATTN RAW` is set at `session_mode` with no `program_mode` override, a person is at the keyboard and the interactive `[Retry, Ignore, Abort]` prompt stays active.
   - **Escape path if a program hangs while `atn_enable == false`:** Because the session's own console cannot deliver `ATNCHR` while passthrough is active, recovery must always have an out-of-band path:
     1. **Transport disconnect / hangup** (TCP close, SSH EOF, or serial carrier drop) notifies the `VTerm` out-of-band, restores `atn_enable = true`, and aborts the hung program (or detaches if configured).
     2. **Cross-session control** (from another local VC, serial console, or privileged session via `RESET` / session kill) can abort or reset the hung session directly.
     3. **Optional inactivity/watchdog timeout** on `program_mode` (when requested by the caller or configured on a remote session) automatically restores `atn_enable = true` if no I/O progresses.
     - *Partially resolved in Step S3 (background sessions):* Another session can abort and terminate a hung raw-mode program in a background/unfocused session via `SESSION END <id>` (or `T-41 "SESCTL  "` subfunction `35`), which sets `exiting` + `abort_requested` (checked before `effectiveAttentionChar() == null` in `conmgr.checkAttention()` and `readRawByte()`), wakes blocked console/delay waiters, and runs full `endProgramCleanup()` + `session.destroy()`. On a **single serial console**, a hung raw-mode program in the session that currently holds UART focus still cannot be escaped over that same serial byte stream because every byte goes to the program; escaping a focused raw-mode session (other than with Alt-F2 on a PC or a Pano, see 3.5) requires an out-of-band signal (e.g. serial BREAK, a second console, or remote transport hangup) in Step S4.
   - A manual `SETATTN OFF` / `SETATTN ON` command (matching MJW's utility) uses `scope = session` so a user can run legacy 8-bit/16-bit tools that don't know about `T-41`.

### 3.4 Programmatic Interface (`T-41` Local Module `"CONCTL  "`)
Rather than inventing ad-hoc syscalls outside `ROADMAP.md` §3.3, expose per-session console control through a standard **local `T-41` module** (`route_ch = 0x00`, lookup `"CONCTL  "`):

| `BL = base +` | Function | Input | Output |
|---|---|---|---|
| `0` | **Get status / mode** | — | 128B record: `{ effective_mode, session_mode, has_program_override, atn_char, session_id, transport_kind, cols, rows, redirected }`. `redirected` (byte 11): `01h` input from a file, `02h` output to a file, `04h` the input has ended |
| `1` | **Set program mode** *(auto-restored on exit)* | `flags` in record (`atn_enable`, `raw_8bit`, `ff_translate`) | `AL = 0` ok |
| `2` | **Set session mode** *(persists across commands, for `SETATTN`)* | `flags` in record | `AL = 0` ok |
| `3` | **Set attention char** *(persists at session scope after program exit)* | `DL = new atn_char` (`0` = disabled) | `AL = 0` ok |
| `4` | **Write to the screen**, also when the output goes to a file (`TURBODOS_ZIG_REDIRECTION.md`) | `DX` = length, up to 128; the text in the record | `AL = 0` ok |
| `5` | **Read a key**, also when the input comes from a file or a do-file | — | `AL` = the key |

*(Note: we can also alias `"CONMDM  "` subfunctions `+5`/`+6` onto the same `VTerm` flags if legacy MJW tools ever run under `EMU86`/`TZ80` in Phase 3!)*

### 3.5 Attention Keys for Sessions (John, 2026-12-31)

After the attention character (`ATNCHR`, Ctrl-S) the program is suspended and the bell rings (UG1 and IPG3, "Attention Requests"). Besides the keys of the manuals (Ctrl-Q, Ctrl-C, Ctrl-P, Ctrl-L), the kernel then accepts:

| Key | What it does |
|---|---|
| `1` to `4` | Goes to that session. The program that is left runs on; it doesn't stay suspended. A serial console shows `[Session n]`, the unfinished line the session was left at (such as the prompt), and the last 511 bytes it has written since. |
| `L` (or `l`) | Lists the sessions: number, user, drive, state, `*` for this one. The program stays suspended, so a digit or Ctrl-Q can follow. After Ctrl-Q the unfinished line is shown again. |
| the session's own number | The program runs on, as after Ctrl-Q. |
| the number of a session that doesn't exist | Shows `[No session n]`, and the program runs on. The same with `[Can't go to session n]` when the switch isn't possible now. |
| any other key | Rings the bell. The request stays open. |

- **Numbers:** a new session gets the lowest free number, so one digit always reaches it.
- **Alt-F1 to Alt-F4** (John, 2027-01-01) go to sessions 1 to 4 on a keyboard that the kernel reads itself (`KBDPS2`, `KBDUSB`): a PC or a Pano. They are keys of their own, not characters, so they also work in raw 8-bit mode, after `SETATTN OFF`, and while a Ctrl-S waits for its key. What is typed after one goes to the new session. The own session's key does nothing; the other answers are those of the digits. F1 to F4 alone are for the program. On a serial console or in `tdattach` a terminal sends characters for Alt-F1, and those go to the program.
- **Alt-F5 to Alt-F8** (John, 2027-01-02) go to sessions 1 to 4 of a Pano's second core. Alt-F5 starts that core if it is stopped. There is `[No session n on CPU 2]` for a session that doesn't exist. The same keys lead there from each session of both cores.
- **The last line of a Pano's screen** names the sessions of both cores with their keys, after `CONVC.A` of PC SMP. The one in front is highlighted and stands at the right too, `*` marks new output. Programs have the 29 lines above it.
- **Ctrl still down:** a 2 then comes as the code 0 from a PC's keyboard, and counts as the 2. (John, 2027-01-01: the number after the list must work without a Ctrl-C.)
- **At any time:** a kernel process of its own (`session.attentionProc`) answers the attention keys, not the session's process. So the keys also work while a program computes, loads, or waits for a disk or a server.
- **Typed-ahead input** stays with the session it was typed in. If more is typed ahead than the session's buffer holds (255 bytes), a digit doesn't switch.
- **At a disk error prompt** (`[Retry, Ignore, Abort]`) a digit doesn't switch: answer the prompt first.
- **Ctrl-S doesn't switch in raw 8-bit mode or after `SETATTN OFF`:** it goes to the program then.
- **Each session has its own screen** on a PC and a Pano (`CONVGA`): characters, colours, cursor and terminal modes, and pictures (`docs/TURBODOS_ZIG_PICTURES.md`). What a session writes while another one is in front goes to its own screen, so a full-screen program is back as it was, and nothing but the switch is needed. The screen shows no `[Session n]` then. Sessions 1 to 4 have one; it starts empty.
- **A serial console isn't redrawn:** the table above holds there, and a full-screen program has to redraw the screen itself. The same on COM1 of a PC with a screen.
- **In the middle of a picture** (an escape code that holds a string: `ESC _`, `ESC P`, `ESC ]`, `ESC X` or `ESC ^`, up to `ESC \`) the bell, the list and a switch wait for the end of that code, as a terminal would show the rest as letters. They wait for at most 8192 bytes, or one second without output. Then the kernel ends the code itself, and drops what the program still writes of it. A session behind another one writes its codes to its own screen without waiting.
- **A program that ends inside such a code** has it ended by the kernel, so that the terminal shows the prompt. What a session keeps without a terminal never begins inside one.
- **`D`** (John, 2026-12-31) disconnects a session that a program holds, such as an SSH or Telnet server. On the machine's own console it rings the bell.
- **Sessions from 11 on** (`docs/TURBODOS_ZIG_TERMINALS.md`) are in the list, but no digit leads to them, and in them a digit doesn't switch.

---

## 4. Concurrent User Processes (MMU & FP Context Switching)

Right now (`PLAN_TURBODOS_ZIG.md` §4.1), Phase 1 has **one** user address space and does not save/restore user FP registers across `dspchr` context switches. Supporting **N concurrent user sessions** requires two small HAL additions:
1. **`hal.mmuSwitchUser(mmu_ctx: ?*hal.UserMmu)`:** Called by `dspchr` when switching to a process that owns a user address space (switching `satp` on RISC-V with ASID or `sfence.vma`, or `CR3` on x86-64). Kernel-only processes (`NETMGR`, `idle`, `NETSVC`) stay on the kernel page table (zero switch cost on x86-64 high-half kernel; lightweight on RISC-V).
2. **`hal.fpSave(state)` / `hal.fpRestore(state)`:** On every switch from one user-mode session to another, **save** the outgoing session's `f0..f31` + `fcsr` (RISC-V, inside `.option arch, +d`, skipping save only if `sstatus.FS != Dirty`) or `FXSAVE` (x86-64), and **always load** the incoming session's saved FP/SSE state (or load the clean zero/initial state if the incoming session has not used FP yet) so one session can never observe another session's floating-point register values. Switches between a user session and kernel-only processes remain zero-cost because the kernel is compiled without FP/SSE.

---

## 5. Phased Implementation Plan

1. **Step S1 — `VTerm` & 8-bit passthrough for single session (Implemented):**
   - Add `ConsoleMode` (`atn_enable`, `raw_8bit`, `ff_translate`), `VTerm` struct, `T-41 CONCTL  ` module, auto-restore in `endProgramCleanup()`, and `SETATTN` Zig utility.
   - Test: transmit all 256 byte values (`0x00..0xFF`, specifically including `ATNCHR = 0x13`, `0x03`, `0x04`, `0x0C`, `0x0D`, `0x0A`, `0xFF`) loopback/echo through `C-4` / `C-6` in raw mode, verify `0x13` does NOT pause/abort, then verify `ATNCHR` automatically resumes after program exit or fault!
2. **Step S2 — Refactor globals into `SessionCtx` (Implemented):**
   - Move `osntry.state`, `conmgr` state, `cmdint.LineState`, `domgr.DoManager`, `fat_fs.SessionFsState` (+ `OpenHandle.owner_session`), and `netreq` session into `SessionCtx` attached to `dspchr.Process`.
   - Keep single-session UART behavior 100% identical on RV64, RV32, and x86-64.
3. **Step S3 — Multi-session MMU/FP switching + PTY transport (Implemented):**
   - Per-process `hal.UserMmu`, RISC-V/x86-64 `hal.UserFpState`, and x86-64 `TSS.rsp0` switching inside `dspchr.dispatchLocked()` / `dspchr_process_exit()`.
   - Per-session 512-byte circular PTY TX ring + runtime UART focus switching (`conmgr.switchUart`, `ptyFeedRx`, `ptyReadTx`, `setAbortFor`), session lifecycle (`session.spawn`, `switchFocus`, `requestEnd`, `shutdownAll`), local `T-41 "SESCTL  "` module (`route_ch = 0x00`, base `32`, subfunctions `32..36`), and pure-Zig `SESSION` utility (`LIST`, `NEW [SWITCH | ;S]`, `SWITCH <id>`, `END <id>`).
   - Cooperative `vfs.zig` FAT concurrency mutex, TurboDOS open modes (`f5`/`f6` exclusive/shared/read-only/permissive + `T-44` sharing vector, `COMPAT` bit 7 permissive, bit 4 mixed mode, bit 3 logical lock positioning; `COMPAT` bit 6 suspend-until-unlocked wait deferred — returns error `8` immediately), permissive first-writer write locks (`AL = 8`), cross-session `DELETE`/`RENAME`/`ATTRIB` refusal, local FAT32 `C-42`/`C-43` per-handle/per-session record locking (shared opens only, conflict returns `8`, auto-released on handle close or session end without touching other sessions' locks), and per-session dirty-cache isolation (disk-error abort never silently drops another session's data; unreadable foreign handles are marked damaged so reads, writes, and `close` return `0xFF`).
   - Background disk errors auto-abort (`A (background session)`) without blocking or holding `fat_fs_mutex`; device IRQs arriving from user mode immediately reschedule I/O-woken processes ahead of compute-bound user loops (`dspchr.preempt_queue` / `yieldUser()`).
   - Verified across RV64, RV32, and x86-64 (`tests/run_sessions.py` + `SESTST`): concurrent U-mode MMU + FP/SSE isolation, interactive UART focus switching with independent user/drive/FAT32 CWD/`SETATTN`, remote `tdfsd` (`A:`) & local FAT32 (`B:`) open-file and `C-42` lock survival across `SESSION END` and U-mode fault, local FAT open-mode/write-lock/`DELETE`/`RENAME` isolation, RV64 `blkdebug` disk-error abort isolation & background non-freeze, `SESSION END` race resilience during rapid program loads, responsiveness beside `SPIN`, hung raw-mode recovery via `SESSION END`, and clean `fsck.fat -n -v`.
   - Services (`docs/TURBODOS_ZIG_SERVICES.md`) run in sessions of their own without a terminal, numbered from 101. They are not among the sessions 1 to 4, and no key, `SESSION` command or `SESCTL` call reaches them.
4. **Step S4 — Telnet (`RFC 856 BINARY`) & SSH integration:**
   - Wire PTY sessions into the future TCP/IP stack (and/or `pcsmp` Telnet binary-option support) with VMS-style detach/reconnect and clean 8-bit XMODEM/ZMODEM over both SSH and Telnet.
   - **Implemented:** the terminals for it (`PTYMGR`, functions 245 to 247 and 265): `docs/TURBODOS_ZIG_TERMINALS.md`. This includes the attention key `D`, and sessions that go on when their holder ends. In such a session the digits don't switch.
   - **Implemented:** the Telnet server `TELNETD`, with `BINARY` and with sessions to come back to: `docs/TURBODOS_ZIG_TELNET.md`. The SSH server `SSHD` is in TurboDOS86 (`tools/sshd`).
   - **Implemented:** `ATTACHD`, the same for `tdattach` through tdfsd: `docs/TURBODOS_ZIG_ATTACH.md`.

---

## 6. Decisions & Review Status

1. **Module name & ABI:** **Decided (John, 2026-12-30):** Local `T-41` module `"CONCTL  "` (`route_ch = 0x00`, base `16`, subfunctions `0..3`; optional `"CONMDM  "` compatibility later for `EMU86`/`TZ80`).
2. **Auto-restore default:** **Decided (John, 2026-12-30):** Always auto-restore `program_mode` on normal exit, fault, and abort; only explicit `SETATTN` (`session_mode`) persists across commands (`CONCTL` subfunction `3` attention-char changes also persist at session scope).
3. **Binary TX syscall:** **Decided (John, 2026-12-30):** Use `C-4` (`RCOFCN` Raw Console Output) for 8-bit clean output (`0x00..0xFF`), keeping `C-2` (`C_WRITE`) unchanged so one call never changes meaning with console mode.
4. **Telnet `RFC 856 BINARY` in `pcsmp`:** **Decided (John, 2026-12-30):** 8-bit transfers wait until the local disks work; `pcsmp`'s Telnet stays as-is for now.
5. **Sequencing:** **Decided (John, 2026-12-30):** After PR #24 (FAT12/16/32 writing) merged, proceed one PR per step: Step S1 (8-bit transfers for one session) → Step S2 (`SessionCtx` refactor, zero user-visible change) → Step S3 (two or more concurrent sessions with open-file/lock isolation).
