# Logging on: `LOGON`, `LOGOFF` and T-function 14

With `AUTUSR = 0xFF` in the `.PAR` file, nobody can use the machine before `LOGON` has
asked who they are. `AUTUSR = 0x80` (user 0, privileged), as in `sys/*.PAR`, keeps every
console open without a question. Sessions of pseudo terminals (`TURBODOS_ZIG_TERMINALS.md`)
can begin with `LOGON` in both cases. This is what Telnet needs.

It follows the User's Guide (chapter 1 "Log On", chapter 5 `LOGON` and `LOGOFF`) and
T-function 14 of the 8086 Programmer's Guide.

## Setting it up

1. Write `USERID.SYS`, a text file with one line for each user:

   ```
   BARBARA,SHAZAM,5,B:
   JOHN,secret,0P
   CAROL,PW,7,,DIR
   ```

   They are the user id (up to 8 characters), the password (up to 8, or none), the user
   number with `P` for a privileged user, the drive to begin on, and a command line to
   run. The last two can be left out. Capitals and small letters are the same, also in the
   password. A line that is not right is as good as none, and `;` begins a comment.
2. Put it on drive A in the library of user 31, on a FAT disk in the root directory.
   **There it must not have the Global attribute** (`SYSTEM` on FAT). Give user number 0
   only with `P`: the files of the system are there.
3. Put `LOGOFF` on drive A in user 0. It and all other commands for users other than 0
   need the Global attribute. Put `LOGON` in user 31, or in user 0 without the Global
   attribute: it runs with privileges, so nobody else may be able to change it.
4. For a log, make an empty file `SYSLOG.SYS` beside `USERID.SYS`.
5. Set `AUTUSR = 0xFF` and build the system.

The passwords are readable text in the file, as in the original. Anybody who can read the
directory of drive A on the file server can read them.

## What the user sees

```
System log on

Enter user id: barbara
Enter password:
Enter activity: Payroll
5B}
```

`Enter activity` comes only when there is a `SYSLOG.SYS`. `LOGOFF` ends the work: the
rest of its command line and of a do-file doesn't run any more, and the next user is asked.
A line of the log has 64 characters, as in the original:

```
15 Apr 8414:25:30BARBARA 05 ON Payroll
15 Apr 8417:02:11        05 OFF--------   LOG  OFF   ---------
```

After five wrong answers, or Ctrl-C, `LOGON` ends, and `Press RETURN to log on:` waits for
the next try. The session of a pseudo terminal ends then, and also after `LOGOFF`.

## Differences from TurboDOS 1.43

- Nobody sees a prompt before the log-on. There, `LOGON` is a command that a user without
  a library types, or that `WARMSTRT.AUT` starts. Here the command interpreter runs
  `A:LOGON` by itself.
- The password isn't shown, a wrong answer costs a second, and there are five tries.
- `LOGON` doesn't ask for the date, which comes from the file server.
- After the log-off, a program can still open `SYSLOG.SYS`, but no other file. In the
  original it is in the library of user 31 then, where it could read the passwords.

`COLDSTRT.AUT` runs before the first log-on, as user 31 without privileges, and
`WARMSTRT.AUT` only after one: see `TURBODOS_ZIG_AUTOLOAD.md`.

## What a user without privileges can't do

- Use another user number: `USER 0` and `0A:` answer `Privileged users only`, and `COPY`,
  `DELETE` and `RENAME` stop at a name with another user number. A program can allow some
  before the log-on (`TURBODOS_ZIG_DRIVES.md`); `LOGON` doesn't.
- Make, remove or rename directories, unless they are user 0. The directories belong to
  user 0.
- Shut the machine down, control services, start sessions of terminals, or end sessions of
  others.

Whoever sits at the machine's own console can go to all its sessions with Ctrl-S and a
digit. The user numbers are a protection between the users of a machine, and not one
against somebody with access to the network of the file server: tdfsd believes the machines.

## Function 266

This is T-function 14. `a0` is `DX`:

- `0xFFFF` logs off.
- Otherwise the low byte is the user number, with bit 7 for a privileged user, and the high
  byte is the drive, or `0xFF` to stay on this one. `a1` points to a name of 8 characters
  for the status of the session, or is 0.

The result is 0, or `0xFF` if somebody is logged on already (log-on), nobody is (log-off),
or the drive doesn't exist. The same program can't log off and on again. The kernel
also answers T-function 14 of `.CMD` programs, but `EMU86` doesn't pass it on yet.

As in the original, the kernel doesn't check a password: `LOGON` does. That is safe because
a log-on is possible only while nobody is logged on, and then only `A:LOGON` and the
commands of `COLDSTRT.AUT` run, from user 31 or user 0. So only trusted users may write to these two.

Function 230 (T-12) tells at offset 6 if somebody is logged on. In Zig, `libtdos/logon.zig`
has the calls and `libtdos/users.zig` the check of `USERID.SYS`.

## For a server

`terminal.Terminal.start(.{ .log_on = true })` starts a session with `LOGON`. In its status,
flag 4 says that nobody is logged on yet, and later the user and the name are there. A
server that has checked the user itself, such as SSH, gives `user` and `name` instead.

## Tests

`python3 tests/run_logon.py` needs `mkfs.fat`, `mcopy` and `mattrib`. It runs on all three
CPUs: wrong answers, a missing `LOGON` or `USERID.SYS`, what a user without privileges can
do, the log, sessions of terminals, and everything on a FAT disk.
