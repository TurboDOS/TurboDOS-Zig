# Pseudo terminals

A program can hold the terminal of a session: it reads what the session prints, and
types for it. A Telnet or SSH server works that way. So does any other program that
brings a session to a screen that is not the machine's own. The kernel module is
`PTYMGR`. The files for QEMU and the PC in `sys/` have it.

The Telnet server `TELNETD` uses this (`TURBODOS_ZIG_TELNET.md`), and the test program `PTYTST`.

## What the user sees

- **Numbers.** Sessions that a program starts have the numbers 11 to 18, so there can be
  eight of them beside the four sessions of the machine's own console. `SESSION` lists
  them all, and `SESSION END 11` ends one.
- **`FOCUS` in the list of `SESSION`:** `HELD` means that a program holds the terminal.
  `DET` is a session from 11 on that nobody holds now: it goes on, and can be taken up
  again.
- **Ctrl-S `D`** asks for the end of the connection. The program that holds the terminal
  decides what happens; the session itself goes on. On the machine's own console it only
  rings the bell.
- **Ctrl-S and a digit** doesn't switch in such a session, and no digit on the
  machine's own console leads to one. `SESSION SWITCH` and `SESSION NEW ;S` fail there
  too.
- **No output gets lost** while a program holds the terminal: when it doesn't read, the
  program in the session waits. Without a holder it runs on, and the last 511 bytes are
  kept.
- **Pictures** (`VIEW`, or any program that sends kitty's graphics protocol) go through as
  they are. Nothing of the kernel comes between the parts of a code, and each code has an
  end: see "Attention Keys for Sessions" in `TURBODOS_ZIG_SESSIONS.md`. Of a picture that
  nobody held, only whole codes among the last 511 bytes are kept.
- **A disk error** is asked in the session. Without an answer within 60 seconds, or
  when nobody holds the terminal any more, the answer is Abort, because the disk is
  blocked for others until then.
- **Without privileges,** a user in such a session can only end this one, and can't start
  others.

## Writing a program

`src/user/libtdos/terminal.zig` has the calls, and `src/user/libtdos/wait.zig` the one that
waits.

```zig
const t: terminal.Terminal = try .start(.{ .user = .{ .number = 5, .privileged = false }, .name = "JOHN" });
var items = [_]wait.Item{ .stop, .ofTerminal(t, .{ .readable = true }), .ofSocket(s, .{ .readable = true }) };
_ = try wait.wait(&items, wait.FOREVER);
const n = try t.read(&buf); // 0 = nothing now, error.Ended after the last output
const took = try t.write(keys); // 0 = no room now
t.release();
```

- Only a privileged user can start or claim a session.
- `start` without `user` begins as the user of `AUTUSR`, as on the machine's own console.
  That can be a privileged one. **A server for the network has to check who it is first,**
  or start the session with `.log_on = true`. Then `LOGON` asks, and the session ends if
  nobody logs on (`TURBODOS_ZIG_LOGON.md`).
- A session of a terminal ends when its user logs off.
- `name` is for the server: the kernel only keeps it. A server that was started again
  can see from it whose sessions are still there.
- `release` leaves the session running. `end` tells it to end: then read until `Ended`,
  and release it. A session that has ended keeps its number until then.
- When the holder ends, however it ends, its sessions go on without it.
- A session of the machine's own console can be claimed too, but only one that isn't on
  the screen. If the session on the screen ends and no other is left, the holder loses
  it (`NotHeld`).
  `share` (`op` 6) takes also the one on the screen, together with the screen.
- After `claim`, the first output is the line that the session was left at, such as the
  prompt. The screen of a full-screen program is not drawn again.

## Functions 245 to 247

They are those of TurboDOS 86 PC SMP (`PROGRAMMERS_GUIDE_386.md` there), with the number
of a session in place of that of an AP.

`245` takes a block of 32 bytes. It fills in all fields from offset 8 on, except after -4.

| Offset | Field | Meaning |
|---|---|---|
| 0 | `op`, 32 bits | 0 = status, 1 = claim, 2 = release, 3 = start a session, 4 = tell it to end, 5 = set the size, 6 = share |
| 4 | `number`, 32 bits | The session: 1 to 4, or 11 to 18. `op` 3 returns it |
| 8 | `owner`, 16 bits | The process that holds the terminal, or 0 |
| 10 | `ready`, 16 bits | 1 = the caller holds it |
| 12 | `up`, 16 bits | 1 = the session runs |
| 14 | `self`, 16 bits | The caller's own session |
| 16 | `user` | User number, 0 to 31 |
| 17 | `flags` | For `op` 3: 1 = begin as `user`, 2 = privileged, 4 = begin with `LOGON`. Otherwise 2 = the user is privileged, 4 = nobody is logged on |
| 18 | `cols`, 16 bits | For `op` 3 and 5, 0 = leave it. A program in the session gets the size from `CONCTL` |
| 20 | `rows`, 16 bits | |
| 22 | `leave` | 1 = the user has pressed Ctrl-S `D` |
| 23 | `attention` | The attention character of the session, or 0 while it has none |
| 24 | `name`, 8 characters | For `op` 3. After `LOGON`, the user id |

`246` (read) and `247` (write) take the number (32 bits), an address and a length
(32 bits). The address begins at offset 4 in 32-bit programs, and at offset 8 in 64-bit
ones. They return at once, with the number of bytes. 0 means that there is nothing to
read or no room.

| Result | Meaning |
|---|---|
| -1 | A system without `PTYMGR` |
| -2 | Another program holds it, or it is on the machine's own console |
| -3 | The caller doesn't hold it |
| -4 | Bad address, number, `op` or user, or the caller's own session |
| -6 | The session has ended, or doesn't run |
| -12 | All eight are in use |
| -13 | Only for privileged users |
| -14 | Not enough memory |

`op` 6 is as `op` 1, but the session can be on the machine's own console, stay there, or come
there with Ctrl-S and its number. Both sides see all output and type. `op` 5 does nothing for
it. Everything else in this document holds for it as well, except that `D` at the machine's
keyboard doesn't set `leave`.

What differs from PC SMP: `op` 3 to 6 and the block from offset 16 on are new. The program
needs no network card, but privileges. A claimed terminal is ready at once (PC SMP can
return -7). `.386` programs can't use these calls yet: they get -1.

## Function 265: waiting for several things

`265` takes the address of a list, the number of entries (1 to 40), and ticks of 20 ms
(0xFFFFFFFF for no limit). It returns how many entries are ready, 0 when the time is over.
An entry has 8 bytes:

| Offset | Field | Meaning |
|---|---|---|
| 0 | `handle`, 32 bits | The handle of a socket, the number of a session, or for comm channels a bit for each: bit n is channel n |
| 4 | `kind` | 1 = socket (`TURBODOS_ZIG_TCPIP.md`), 2 = terminal, 3 = the request to stop a service (no handle), 4 = a call from another machine (no handle, `TURBODOS_ZIG_ATTACH.md`), 5 = comm channels that the caller has claimed (`TURBODOS_ZIG_SERIAL.md`) |
| 5 | `want` | 1 = something to read, 2 = room to write |
| 6 | `got` | What is ready. Also 4 = failed or ended, and 8 = Ctrl-S `D`, even if not wanted |

- For a socket, "something to read" is also the end of the data, or a connection to accept.
- 4 comes after the last output of a session has been read.
- A stopped service notices it within a second.
- For comm channels, one that is ready is enough. An adapter that is taken out is not reported.
- 8 stays set until the terminal is released.

| Result | Meaning |
|---|---|
| -1 | A system without `SOCMGR`, `PTYMGR`, `COMUART` and `COMUSB` |
| -3 | A handle or terminal that isn't the caller's, or kind 4 without a module, or a channel it hasn't claimed |
| -4 | Bad address, number of entries or kind |

## `SESCTL`, changed

- The list has room for 7 sessions. `DX` says how many to leave out at the beginning, and
  byte 6 how many there are.
- Subfunction 36, which types into any session, is only for privileged users, and doesn't
  reach a session that a program holds.

## Tests

`python3 tests/run_terminals.py` needs `mkfs.fat` and `mcopy`. It runs on all three CPUs:
lost and held output, keys, users, sessions that end or hang, a holder that crashes, disk
errors, a service, and pictures with Ctrl-S, a crash or a switch in the middle. `ONLY=keys` runs only the tests with this word in their name.
