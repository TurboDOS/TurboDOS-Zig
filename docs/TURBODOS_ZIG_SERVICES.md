# Services

A service is a program that the system starts by itself and keeps running, such
as a network server. The kernel module `SVCMGR` reads a services file when the
system starts, runs the commands in it, starts them again when they end, and
stops them before `SHUTDOWN`. The command `SERVICE` shows and controls them.

The original TurboDOS has nothing like it. The nearest things are the cold-start
commands (User's Guide ch. 4 "Automatic Loading", patch point `COLDFN` in the
Implementor's Guide ch. 2), which run once and on the console, and resident
processes (ch. 4), which are part of the system image.

## Turning it on

1. The `.GEN` file needs the module `SVCMGR`. All files in `sys/` have it.
2. The `.PAR` file names the services file, in the form of `COLDFN`: drive (0 is
   the drive the system was started from, `SYSDSK`, and 1 is A), name and type.

   ```
   SVCFN = 0,"SERVICES","SYS"
   ```

   Without this line the system starts no services. In `sys/` it is a comment.
   Systems that share a drive can each have their own file name.
   `SYSDSK` is the stick when a PC was started from one, by a BIOS or a UEFI, and
   drive A otherwise. `SERVICE LOG` says which drive it is. It is also drive A when
   the stick is in a plug that the system has no driver for (after 10 seconds), and
   when the stick has an older loader, which doesn't tell. So each PC can have
   its own services on its own stick, or with `1` share those on drive A.
3. Put the file in user 0. It is read once, at the start of the system.

The commands run privileged, in user 0. **Anyone who can change the services
file, or a program it names, controls the system.** Protect both.

## The services file

One line for each service, up to 8: `name, options, command`.

```
; servers of this machine
TCPIP,   RESTART READY MEM=4,   TCPIP
TELNET,  RESTART AFTER=TCPIP,   TELNETD 23
NIGHTLY, OFF,                   DO NIGHTLY
```

(For `TCPIP` see `TURBODOS_ZIG_TCPIP.md`. For `TELNETD` see `TURBODOS_ZIG_TELNET.md`. For
sessions on serial ports see `TURBODOS_ZIG_SERIAL.md`.)

- **Name:** 1 to 8 letters or digits.
- **Options:** any of these with spaces between them, or nothing.
- **Command:** the rest of the line, up to 96 characters, as at the prompt. It
  can be a do-file (`DO`) and can hold several commands with `\` between them.
- The lines `DRIVERS = K:/TEST` and `DRIVER name = OFF` are not services: they are about
  the drivers in files (`TURBODOS_ZIG_DRIVERS.md`).
- An empty line, or one that starts with `;`, does nothing. A line with a mistake
  is skipped, and `SERVICE LOG` says why.

| Option | Meaning |
|---|---|
| `RESTART` | Start it again whenever it ends, also when it ends without an error |
| `READY` | It is `starting` until the program reports that it is ready |
| `AFTER=name` | Wait until that service, from an earlier line, is `running` or has `ended`. It matters only for the start: if the other one stops later, this one goes on |
| `MEM=n` | The most memory the program may use, in MB (1 to 65535), in place of `TPAMB`. Not for `.386` programs |
| `OFF` | Don't start it with the system, only with `SERVICE START` |

With `RESTART`, a service that ends starts again after 1, 5 and 15 seconds. If it
ends once more it has `failed`, and stays so until `SERVICE START`. After running
for 5 minutes it has all three tries again. Ends while the file server is away
don't count, and nothing is started until the server is back.

**Esc** during the start, until about a second after the file was read, starts
none of the services, loads no drivers from files, and skips `COLDSTRT.AUT` (`TURBODOS_ZIG_AUTOLOAD.md`). Use it when a service keeps the machine from working.
`SERVICE START` still starts them one by one.

## The command `SERVICE`

| Command | What it does |
|---|---|
| `SERVICE` | Lists the services, and the drivers in files if the system has looked for any |
| `SERVICE START name` | Starts one |
| `SERVICE STOP name` | Stops one, and waits until it has ended |
| `SERVICE RESTART name` | Stops and starts it |
| `SERVICE LOG name` | The last 4 KB that it wrote, and when it started and ended |
| `SERVICE LOG` | What the service manager did, for all services |

Everyone can use the list and the logs. The others need a privileged user.

```
NAME      STATE          TIME  RESTARTS  LAST END                COMMAND
UP        running     0:00:03         0                          SVCTST READY 10
AFTR      running     0:00:01         0                          SVCTST SLEEP
CRASH     pausing     0:00:01         2  program fault           SVCTST FAULT
NIGHTLY   off                         0                          DO TWICE
```

`TIME` counts from the start, or from the end if it isn't running.

| State | Meaning |
|---|---|
| `off` | Not started, because of `OFF` or Esc |
| `waiting` | For the service of `AFTER=`, or for the file server |
| `starting` | It runs, but hasn't reported that it is ready |
| `running` | |
| `stopping` | It was told to stop |
| `pausing` | It ended and will be started again |
| `ended` | It finished without an error |
| `stopped` | By `SERVICE STOP` |
| `failed` | It ended with an error or can't be started, and will not be started again |

A new failure shows `Service problem: type SERVICE or SERVICE LOG` once, before
the next prompt of a privileged user.

## How a service runs

Each service has a session of its own, with its own user, drive, open files,
locks and memory. It isn't one of the user sessions 1 to 4, so no key and no
`SESSION` command reaches it. A crash ends only the program.

It has no terminal. Its output goes to its log. A program that reads the keyboard
is ended, and the service has failed: give everything on the command line, or in
a do-file. The log is in memory and is lost at a restart of the system.

The memory of all programs comes from the same machine. A service takes only what
it uses, up to `MEM=` or `TPAMB`, and gives it back when it ends. If the machine
has no more, the program that asks for it is ended: a service fails with
`not enough memory`. `MEM=` keeps a faulty service from taking everything.

## Writing a program for a service

Any program works. Three calls in `src/user/libtdos/service.zig` make it work
better. In a program started at the prompt the first two do nothing.

- `reportReady()`: call it once, when other programs can use this one. For
  services with the option `READY`.
- `shouldStop()`: ask at least once a second. When it returns true, finish and
  end. A program that has asked once gets 5 seconds after `SERVICE STOP` and
  `SHUTDOWN`. One that never asks is ended at once.
- `isService()`: true in a service, which has no keyboard.

A program that ends with a return code other than 0 has failed. The return code
is what `main` returns, or what C-function 108 set.

### `T-41 "SVCCTL  "`

A local module (`route_ch = 0x00`) with base 64 and a buffer of 128 bytes.

| Function | Input | Result |
|---|---|---|
| base + 0 | `dx` = service, from 0 | The entry in the buffer (`SvcEntry` in `src/kernel/svcmgr.zig`) |
| base + 1 | `bh` = 0 start, 1 stop, 2 restart; `dx` = service | `al`: 0 done, 1 not privileged, 2 not ended yet, 3 already so |
| base + 2 | `bh` = service, or 0xFF for the manager's log; position in bytes 0 to 3 | Next position in bytes 0 to 3, length in byte 4, then up to 123 bytes |
| base + 3 | `bh` = 1 ready, 0 only ask | `bx` = 1 when the service should stop |

`al` is 0xFF when there is no such service or function.

## Tests

`python3 tests/run_services.py` runs the kernel with services that work, crash,
hang, need too much memory or read the keyboard, on RV64, RV32 and x86-64. The
rules without the kernel are in `src/kernel/svctab.zig` (`zig build test`).
