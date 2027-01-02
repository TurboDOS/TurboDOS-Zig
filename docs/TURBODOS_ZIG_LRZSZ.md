# RZ, SZ, RX, SX, RB, SB: file transfer on the console

These commands send and receive files on the session console, the way the
programs of GNU lrzsz use stdin and stdout. A terminal program on the other
end of that console can run `rz`, `sz` and the rest. The commands are native
TurboDOS-Zig programs (`.R32`, `.R64`, `.X64`).

GNU lrzsz is GPL. None of its source is used. The protocols are the ones
already in `MEX` (`src/user/cmd/mex/`): XMODEM, YMODEM and ZMODEM. `MEX` uses
a comm channel or a TCP call. These commands use the console.

## Setting it up

1. Put `RZ`, `SZ`, `RX`, `SX`, `RB` and `SB` on a drive the session can reach.
2. The other end of the console must speak the same protocol, 8 bits, no
   translation of the bytes. QEMU `-nographic` takes Ctrl-A as a monitor
   escape, and a packet can hold that byte: the test starts QEMU with the
   console on stdio and no monitor.
3. While a transfer runs, the console is raw. Progress text would mix with
   the protocol, so the command prints `rz ready` (or the same for the
   others) before it starts, and `rz done` or `rz failed` after it ends.

```
0A}RZ
0A}RZ -y
0A}SZ OUT.BIN
0A}SZ *.BIN
0A}RB -y
0A}SB FILE.TXT
0A}RX IN.BIN
0A}SX -k OUT.BIN
```

## Commands

| Command | Protocol | Names |
|---|---|---|
| `RZ` | ZMODEM receive | the sender gives the names |
| `SZ file ...` | ZMODEM send | one or more files or wildcards |
| `RB` | YMODEM receive | the sender gives the names |
| `SB file ...` | YMODEM send | one or more files or wildcards |
| `RX file` | XMODEM receive | the name to write |
| `SX file ...` | XMODEM send | one file after another |

A `/` path is allowed on a FAT or tdfsd drive. Lengths are the exact ones
from T-44 to T-49 where the drive has them.

## Options

Options start with `-`, as in lrzsz. Letters that lrzsz has and these
commands do not need (`-b`, `-c`, `-e`, `-v`) are accepted and ignored.

| Option | What it does |
|---|---|
| `-y` | replace a file that is already there |
| `-q` | no `ready`, `done` or `failed` line |
| `-k` | 1K packets (`SX`; `SB` already uses 1K) |
| `-h` | the usage line |

Without `-y`, an older file of that name stays. `RX` ends at once and says
so. `RZ` passes over the file, `RB` throws the new one away, and both say at the
end how many there were. A file that is still coming in has the type `.$$$`. If the transfer fails, that
`.$$$` file goes and the older file stays.

## The console

The command sets the console to raw 8-bit, with attention off, through
`CONCTL`. It reads with C-function 6 (`0xFE` / `0xFD`) and writes with
C-function 4, so a byte of the protocol is not taken as a command or as
Ctrl-C. When the command ends, the console mode of the session comes back.

Ctrl-C on this console is a protocol byte, so it does not end the transfer.
The other end can cancel with the protocol, and so can you: eight times Ctrl-X
ends every one of the six, also before the other end has started. Attention
still works if the session has it on; the command turns it off for the
transfer.

## Tests

`python3 tests/run_lrzsz.py`, on all three CPUs, against the host programs
`rz`, `sz`, `rx`, `sx`, `rb` and `sb` (Debian package `lrzsz`). Each transfer
is a file whose length is not a multiple of 128, with a 0 and a Ctrl-Z in
the middle. It also checks that nothing of a transfer is left for the command
line, that Ctrl-X ends each command, and what happens to an older file.

## The source

`src/user/cmd/mex/lrzsz.zig` reads the command line, sets the console, and
calls the protocol. `rz.zig` and the other five files in that directory are
the programs.
`src/user/cmd/mex/modem.zig` sends the protocol bytes to the console when
`console_line` is set. The manuals used are the User's Guide, chapters 1
and 5, and the 8086 Programmer's Guide, chapters 2, 3 and 5 (console I/O,
file lengths, T-functions 44 to 49).
