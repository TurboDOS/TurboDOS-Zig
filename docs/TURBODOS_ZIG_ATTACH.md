# ATTACH: `ATTACHD`, and calls from other machines

`ATTACHD` gives a Linux terminal a session on the machine, through tdfsd. The client is
`tdattach` from the tdfsd repository (`docs/attach.md` there), which is used unchanged. It
needs no TCP/IP on the TurboDOS machine: `tdattach` joins tdfsd as one more machine, and
calls the module `ATTACH` with T-function 41, as it does on TurboDOS 86 and Z80.

Unlike there, nobody gets the machine's own console without a question. Each `tdattach`
gets a session of its own, which begins with `LOGON`, as with Telnet
(`TURBODOS_ZIG_TELNET.md`). After that, a privileged user can join the machine's own console.

**Nothing is encrypted, and nobody checks who sends a message.** Any machine in the network
of tdfsd can call. It can see passwords that pass by, and with a false sender it can type
into a session where somebody has logged on. When a `tdattach` is killed, its session stays
open to its number in the network for up to 10 seconds, and the next client can get that
number. Use `ATTACHD` only in a network that you trust.
It runs only if the services file starts it.

## Setting it up

1. The `.GEN` file needs the modules `SVCMGR`, `PTYMGR` and `USRSUP`. The files for QEMU and
   the PC in `sys/` have them.
2. `USERID.SYS`, `LOGON` and `LOGOFF` must be on drive A (`TURBODOS_ZIG_LOGON.md`). **Give
   every user a password.**
3. In `SERVICES.SYS`:

   ```
   ATTACH, RESTART READY, ATTACHD
   ```

4. tdfsd must take TCP connections: `listen = 127.0.0.1:7010` in its configuration.

`SERVICE LOG ATTACH` shows who has logged on, from which machine, and which connections have
ended without a log-on. `ATTACHD` also runs at the prompt, for a privileged user. Q ends it
there.

## Using it

```sh
tdattach 0120                  # a session on machine 0120
tdattach -n 11 0120            # back to session 11, without the question
tdattach -n 1 0120             # join session 1, on the machine's own console
tdattach --new 0120            # a new session, without the question
tdattach --status 0120         # which sessions are free
tdattach -c joe -c 'DIR A:' 0120                          # for a user without a password
tdattach -p '[0-9]+[A-P]}|: ' -c ann -c secret -c DIR 0120  # with one
```

- After `LOGON` the session is like one at the console. `LOGOFF` ends it, and `tdattach` too.
- **Ctrl-] `D` or Ctrl-S `D` detaches.** The session goes on, with whatever program is in it.
  The same happens when `tdattach` is gone for 10 seconds, or when `ATTACHD` stops.
- **To come back,** start `tdattach` again and log on with the same user id. The question is
  that of Telnet, and sessions of `TELNETD`, `SSHD` and `ATTACHD` are offered by all three.
- Ctrl-] `A` types the attention character, and drops what still waits to be typed.
- `-n 11` to `-n 18` finds a session only after the log-on, and only one of the same user that nobody has.
  Otherwise it says so and asks as usual. A privileged user can go back to it also when the
  user number there has been changed.

### Joining the machine's own console

`tdattach -n 1` joins session 1 after the log-on of a **privileged** user, and `-n 2` to
`-n 4` the others that `SESSION NEW` has started. Whoever sits at the machine keeps the
session: both see all output, and both type. It begins with the line that the session was
left at.

- The user of the session doesn't change. You work there as whoever is logged on there.
- Ctrl-S `D` or Ctrl-] `D` in `tdattach` leaves the console as it is. At the machine's
  keyboard, `D` only rings the bell.
- Ctrl-S and a digit at the machine's keyboard shows another session there, as always.
  `tdattach` stays with its own. In `tdattach`, digits ring the bell.
- Programs wait until `tdattach` has fetched the output. When it hangs, that holds up the
  console for 10 seconds at most.
- Only one `tdattach` can join a session.
- `SERVICE LOG ATTACH` shows who has joined which session. The console itself doesn't show it.

### What is different from other machines


- `-f` doesn't take a session from somebody else. For that there is `SESSION END n`.
- `--as` has no effect: the user id of `LOGON` counts.
- `--status` shows no names, because nobody has logged on for it. A session that somebody has
  left is "in use".
- After `LOGOFF` or Ctrl-S `D`, a `tdattach` from before 2027 says `the machine ended the
  session`, and its exit code is 1. A newer one ends without a word.
- After `tdattach` was stopped for more than 10 seconds (Ctrl-Z, a computer that sleeps), you
  must log on again.
- When a user has gone back to an older session, `Session 11 goes on` from an old `tdattach`
  can show the wrong number.

The limits are those of Telnet: 8 sessions, 4 strangers, 2 minutes to log on.

## Function 268: calls from other machines

In TurboDOS 86, modules behind T-function 41 are in the operating system (`USRFCN`,
Implementor's Guide, chapter 4). `USRSUP` there gives each a name and a range of function
numbers, and `NETSVC` serves the calls of other machines. Here the kernel module `USRSUP`
lets a program be such a module, for other machines only. The kernel's own modules
(`SESCTL`, `SVCCTL`, `CONCTL`, `DISKIO`) can't be called from outside. All other requests
from outside are refused as before.

`268` takes an operation and the address of a block. A program has one module, until it ends.

| Operation | Block | What it does |
|---|---|---|
| 1 | name (8 characters), number of functions (1 to 32) | The program is this module now. For privileged users |
| 2 | a call, below | Gets the next call. Returns 1, or 0 when there is none |
| 3 | the same call | Sends the answer: `result` and the record |
| 4 | 32 bits | Milliseconds since the start of the system |

| Offset | Field | Meaning |
|---|---|---|
| 0 | `id`, 32 bits | Leave it as it is |
| 4 | `node`, 16 bits | The machine that calls, as the message says. Nobody checks it |
| 6 | `process` | The process there |
| 7 | `function` | From 0 on |
| 8 | `argument` | Register BH |
| 9 | `result` | Register AL of the answer |
| 16 | `record`, 128 bytes | Goes to the program and back |

| Result | Meaning |
|---|---|
| -1 | A system without `USRSUP` |
| -2 | Another program has this name, or this program has a module |
| -3 | The program has no module, or not this call |
| -4 | Bad address, operation or number of functions |
| -12 | There are 4 modules already |
| -13 | Only for privileged users |

16 calls can wait. More are refused, as if there were no module (AL = FF). When the program
ends, all open calls get FF. To wait for a call, use kind 4 of function 265
(`TURBODOS_ZIG_TERMINALS.md`). In Zig: `src/user/libtdos/calls.zig`.

## The protocol

Version 3 of `ATTACH`, 6 functions, from `docs/attach.md` in tdfsd. Clients of version 1 and
2 work as well. A client is its machine and process, from the message. What the record says
after `FROM` about the machine is not used.

When a session has ended, or the user has left it with Ctrl-S `D`, function 1 brings the last
output, and then FF with `END` at the start of the record. For everybody else who is not
attached, the record is empty.

## Tests

`python3 tests/run_attach.py` runs the real `tdattach` through tdfsd on all three CPUs:
logging on, a long file, the attention keys, commands without a terminal, coming back, a
client that sleeps, joining the machine's console, a restart of the service, all places taken, a client of version 1, two
processes of one machine, and random calls. `src/kernel/usrsup.zig` has tests of its own in
`zig build test`.
