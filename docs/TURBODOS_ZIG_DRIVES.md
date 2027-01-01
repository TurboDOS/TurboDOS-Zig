# Drives, user areas and search drive of a session

Each session has its own copy of the 16 drives, of the user areas that a normal user may use,
and of the search drive. A program can change them while the system runs, without an effect on
the other sessions. This is what commands like `MOUNT`, and a log-on that limits what a user
can reach, need. Before, the drives and `SRHDRV` of the `.PAR` file held for the whole machine
until the next build.

The command is `MOUNT` (User's Guide, chapter 5, in TurboDOS86), and `DIR` shows where a drive
is. Both are C sources that the Z80 and the 8086 share, see `src/user/cmds/README.md`. `LOGON`
and `LOGOFF` don't use the module yet.

## How it works

- `DSKAST` in the `.PAR` file stays the table of the **machine**. The disks use it: buffers,
  `FORMAT`, `TDFDISK`.
- A session starts with a copy of that table, with `SRHDRV`, and with no other user area than
  that of its user. A log-off puts all three back, so nothing is left for the next user.
- A remote drive can become another one, go offline, or come from a letter without a drive. A
  **local drive can only go offline** in a session, and never in the machine's table. What a
  program has written to a drive that its session takes offline still reaches the disk.
- Only a privileged user can change something, or a program that runs while **nobody is logged
  on**: `LOGON`, and the commands of `COLDSTRT.AUT`. So `LOGON` sets the limits before it logs the user on, and the user
  can't take them back.
- A normal user can change to an allowed user area with `USER` or C-function 32, and back.

## The calls

The T-41 module `DRVTBL` has three functions. Look it up as any other (`BL` = 0 with the name
`"DRVTBL  "` in the record) and add the base. `BH` says what to do, and the record (the DMA
address) has the data.

| Function | `BH` | What it does | Record |
|---|---|---|---|
| base + 0 | 0 | reads the drives of this session | 16 x 3 bytes |
| | 1 | sets them | |
| | 2 | makes them those of the machine again | |
| | 3 | reads the machine's | |
| | 4 | sets the machine's, for sessions that start later | |
| | 5 | makes the machine's as they were at the start | |
| base + 1 | 0, 1 | reads, sets the allowed user areas | 32 bytes: the number of the area, or 0xFF |
| base + 2 | 0, 1 | reads, sets the search drive | 1 byte as `SRHDRV`: 0 none, 1 to 16, 0xFF as in `SRHDRV` |

A drive is a byte and a word as in `DSKAST`: 0x80 + the drive on the other machine, 0xFF for
offline, or else a local drive; then the node and circuit. A program reads the table, changes an
entry and sets it. Nothing changes if one entry is wrong.

| Answer | Meaning |
|---|---|
| 0 | done |
| 1 | the user isn't privileged |
| 3 | an entry that isn't possible, or another drive in the place of a local one |
| 4 | a do-file that is running is on that drive |
| 0xFF | no such function, or the program has just logged its user off |

The same module exists for TurboDOS on the 8086 and the Z80, with the same numbers, and a
program can use it on all three. There, 2 says that the call came from another machine, and 4
also that a print job is open. The functions go back to the System Manager of Lodden Technology
(1985), which kept the checks in its programs and had one table for the whole machine.

## Limits

- A program that changes a drive while it has a file open on it reads and writes the file of
  that name on the new drive from then on. The module only knows about do-files.
- The current directory of a drive that goes elsewhere is the root directory again.
- Programs that the service manager starts have a table of their own too, like a session.
- Printers and queues are still those of the whole machine.

## Tests

`python3 tests/run_drives.py` needs `mkfs.fat` and `mtype`. It runs on all three CPUs: two and
three sessions with different drives, entries that must be refused, a do-file on the drive, the
search drive, a user without privileges, the log-off, and a file that is still in the buffers
when its drive goes offline.
