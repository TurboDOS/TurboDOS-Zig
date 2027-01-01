# Automatic loading: `COLDSTRT.AUT`, `WARMSTRT.AUT` and `AUTOLOAD`

The system can run commands by itself:

- `COLDSTRT.AUT` once, when the machine has started.
- `WARMSTRT.AUT` in every session, each time it would ask for a command. A menu program
  is the usual example.

It follows the module `AUTLOD`, the User's Guide (chapter 4 "Automatic Loading", chapter 5
`AUTOLOAD`) and T-function 17 of the 8086 Programmer's Guide. Programs that should run all
the time in the background belong in the services file (`TURBODOS_ZIG_SERVICES.md`).

## Setting it up

```
0A}AUTOLOAD DATE SET|MENU
Auto load file created
0A}RENAME AUTOLOAD.AUT COLDSTRT.AUT
```

`AUTOLOAD` writes the commands to `AUTOLOAD.AUT` on the current drive, with `\` for each
`|`. That is a text file, so an editor does as well: each line is one command, or several
with `\` between. It must be ASCII or UTF-8: with other bytes, and with the byte order mark of some
editors, the file is ignored. All together can have 1,023 characters. For more, let it run a do-file
(`DO START`), but then the programs also read their input from the do-file. After `AUTOLOAD`
they read the keyboard.

A program works too: copy it to `COLDSTRT.AUT` or `WARMSTRT.AUT`. It must be a program for
this kind of machine (`.R64`, `.R32` or `.X64`). For `.CMD` and `.386` programs write their
name into a text file.

The file must be on the current drive for the current user, or be Global in user 0. At the
start that is drive A and the user of `AUTUSR`.

**When machines of several kinds share drive A:** the Zig version ignores a file that is
neither a text nor a program for its own CPU, such as one for an 8086 or a Z80. Those
systems don't check that well, and would try to run a text as a program. Give the Zig
machines names of their own then, in the `.PAR` file:

| Line | Normal value | Meaning |
|---|---|---|
| `COLDFN` | `0,"COLDSTRT","AUT"` | Drive (0 = current, 1 = A) and name for the cold start |
| `WARMFN` | `0,"WARMSTRT","AUT"` | The same for the warm start |
| `LDCOLD` | `0xFF` | 0 turns the cold-start file off |
| `LDWARM` | `0xFF` | 0 turns the warm-start file off |

These are the patch points of the 8086 Implementor's Guide (chapter 2).

## The cold start

It runs in session 1 before the first prompt. It doesn't wait for the services, which start
at the same time. **Esc** during the start, until about a second after the file was read,
skips it, and the services as well.

With `AUTUSR = 0xFF` it runs before anybody has logged on, as user 31 without privileges. So
the file belongs in user 31 on drive A, beside `USERID.SYS`. `LOGON` comes after it. Two things
don't belong in the file then:

- `DO`: a do-file is ended before `LOGON`, with a message, so that `LOGON` doesn't read it.
- A program that lets a person start other programs. While nobody is logged on, any program can
  log a user on with T-function 14.

## The warm start

The file is looked for when a session has nothing else to do: no do-file and no rest of a
command line. After it has run, it runs again. If it isn't there, the session doesn't look
for it any more, so a new file works from the next session or log-on, or after T-function 17.

With `LOGON`, each user can have their own, in their user number on the drive they begin
with. It never runs before the log-on.

When one of its commands fails, or Ctrl-S Ctrl-C ends it, it waits for RETURN before it runs
again. Ctrl-C at this question brings a privileged user to the prompt, until the next log-on.
For other users it asks again.

The file is looked for on the current drive each time, as in the original. So a menu that ends
on another drive leads to the prompt. If users shouldn't leave it, name the drive:
`WARMFN = 1,"WARMSTRT","AUT"`. This is a convenience and not a protection: any program can turn
the file off with T-function 17.

## Function 269

This is T-function 17: `a0` = 0 turns the warm-start file off for this session, any other
value turns it on. In Zig it is `sys.tdosAutoload`. The kernel also answers T-function 17 of
`.CMD` programs, but `EMU86` doesn't pass it on yet.

## Differences from TurboDOS 1.43

- `AUTOLOAD.AUT` is a text and not a program, so that one file works for every CPU.
- After an error, the original runs `WARMSTRT.AUT` again at once.
- `WARMSTRT.AUT` in user 31 isn't needed for `LOGON`: the system runs that by itself.
- A log-on turns the warm-start file on again.

## Tests

`python3 tests/run_autoload.py` needs `mkfs.fat` and `mcopy`, and runs on all three CPUs.
