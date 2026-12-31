# Telnet: `TELNETD`

`TELNETD` lets users work on the machine over the network. Each connection gets a session
of its own, which begins with `LOGON` (`TURBODOS_ZIG_LOGON.md`), also when `AUTUSR` opens
the machine's own console without a question.

**Nothing is encrypted.** Anyone who can listen on the network sees the passwords and
everything else. Use it only in a network that you trust. For others there is an SSH server,
`SSHD`, in the repository TurboDOS86 (`tools/sshd`), because it contains GPL code.

## Setting it up

1. The `.GEN` file needs the modules `SVCMGR`, `NETFRM`, `SOCMGR` and `PTYMGR`.
2. `TCPIP` must have an address: `TCPIP.CFG` (`TURBODOS_ZIG_TCPIP.md`).
3. `USERID.SYS`, `LOGON` and `LOGOFF` must be on drive A (`TURBODOS_ZIG_LOGON.md`). Without
   a right line in `USERID.SYS` nobody can log on. **Give every user a password:** without
   one, anybody on the network can log on under that user id.
4. In `SERVICES.SYS`:

   ```
   TCPIP,  RESTART READY,             TCPIP
   TELNET, RESTART READY AFTER=TCPIP, TELNETD
   ```

`TELNETD 2323` uses port 2323 instead of 23. `SERVICE LOG TELNET` shows who has logged on,
from where, and which connections have ended without a log-on. `TELNETD` also runs at the prompt, for a privileged user. Q ends it there.

## What the user sees

After `LOGON` the session is like one at the console. `LOGOFF` ends the session and the
connection.

- **Ctrl-S `D` disconnects** and leaves the session running, with whatever program is in it.
  The same happens when the connection breaks, or when `TELNETD` or `TCPIP` stops.
- **To come back,** connect and log on again with the same user id:

  ```
  Your session 11 still runs. Go back to it (y/n)?
  ```

  Y goes back to it, and N keeps the new session. With several, it asks for each. Nobody else
  is offered the session. The first thing to see is the line that it was left at. A
  full-screen program must be told to draw its screen again.
- Ctrl-S Ctrl-C ends a program, as at the console. Digits after Ctrl-S ring the bell.
- A session that nobody needs any more takes one of the places. `SESSION` lists the sessions,
  and `SESSION END n` ends one, for its user or a privileged user.

## Limits

- Each session has its own current directories. On tdfsd drives this needs a tdfsd that is
  as new as this. With an older one, `CD` in one session moves the others too.
- 8 sessions, with those that go on without a connection. After that:
  `All sessions are in use. Try again later.`
- Only 4 of them can be connections where nobody has logged on. They have two minutes, and
  five wrong answers. Strangers can still keep others from logging on by taking these four
  again and again.
- When a program doesn't read what is typed, 512 characters wait in the session. After 10
  seconds more ones are thrown away, with a bell, so that Ctrl-S Ctrl-C can get through.

## The protocol

RFC 854. `TELNETD` offers ECHO (857) and SUPPRESS-GO-AHEAD (858), asks for the size of the
window (1073), which programs get from `CONCTL`, and agrees to BINARY (856) in each direction
when the client asks for it. All others are refused. Return can be CR LF, CR NUL or CR. In
binary mode every byte goes through as it is. For a file transfer the program must also
switch the session to 8 bits (`SETATTN RAW` or `CONCTL`). AYT is answered with `[Yes]`.
Other commands, such as Break, do nothing.

## Tests

`python3 tests/run_telnet.py` needs what `run_sockets.py` needs, and uses the program `telnet`
if it is there. It runs on all three CPUs: logging on, the size of the window, a long
file, going back to a session after a disconnection, a break and a restart of the services,
all places taken, clients that don't read or send nonsense, and all 256 bytes in both directions.
`src/user/cmd/telnetd/protocol.zig` has tests of its own in `zig build test`.

## The source

`src/user/cmd/telnetd` has only the Telnet protocol. Sessions, going back to them, and the
limits are in `src/user/remote/server.zig`, for every server of this kind. Its first lines
say what a protocol must offer. `SSHD`, `ATTACHD` and `SERIALD` use it too, so run their tests after a change there.
