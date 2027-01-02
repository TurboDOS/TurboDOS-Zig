# Redirection and pipes: `>`, `>>`, `<` and `|`

The output of a command can go to a file or to another command, and its keyboard input can come
from one:

| Command line | What it does |
|---|---|
| `DIR > LIST.TXT` | Writes to the file what would be on the screen. A file of that name is replaced without a question |
| `DIR B: >> LIST.TXT` | Writes behind what is in the file. Makes the file if there is none |
| `DELETE *.BAK < ANSWERS.TXT` | The program reads the file instead of the keyboard |
| `DIR B: \| more` | The second program reads what the first one has written |

This is an addition: TurboDOS has nothing of the kind. It is in the kernel (module `CONRDR`, in the
`.GEN` file), so it works with every program: our own commands, C programs, `.386` and `.CMD`
programs. Without the module these characters are ordinary characters, as in TurboDOS.

## Rules

- `<` and `>` can be anywhere after the name of the command, each once, with or without spaces
  around it. They count for one command: in `VER > V.TXT\DIR` the output of `DIR` is on the screen.
- Between quotes they are ordinary characters. A file name with spaces takes quotes, as elsewhere:
  `DIR > "My list.txt"`. A name can have a drive, a directory and a user number
  (`> 7B:LIST.TXT`, `> B:/DOCS/LIST.TXT`).
- The program gets its command line without the files, and never learns their names.
- `DO X > LIST.TXT` has only what `DO` itself shows. Put the `>` into the do-file for its commands.
- The lines of `AUTOLOAD` and `BATCH` stay as they are typed. They are for later, and the files
  are opened when the commands run.
- If a file can't be opened, the program isn't started, and the rest of the line is cancelled. A
  file that is the input can't be the output too.
- The output file can't be written by others meanwhile, and it can be read.
- The files need drives that know files by handle: FAT, and the drives of a `tdfsd` with long names.
  A CP/M disk, or a server without `LONGNAME`, is refused.

## Pipes

`TYPE BIG.TXT | more` runs the programs one after the other, as MS-DOS did. The output of the first
one waits in memory until it has ended. So nothing is left on a disk, but a program that never ends
never gets to the second one: Ctrl-S Ctrl-C ends the line.

- Any number of programs can be in a line. The first one can have its input from a file, and the last
  one its output to a file: `PROG < IN.TXT | PROG2 > OUT.TXT`. A pipe and a file at once are
  refused.
- The kernel looks for all programs of the line, and for mistakes in it, before it starts the first
  one. Only the files of `<` and `>` are opened when their program starts.
- A program that is stopped, by Ctrl-C, a crash or an error of its input or output, ends the line. A
  program that ends with an error code doesn't.
- A program needn't read its input. What is left of it is thrown away.
- `PIPEMB` in the `.PAR` file is the most memory that the pipes of a line may take, 1 to 255 MB. Without
  it the limit is 4 MB on a 32-bit machine (so also on a Pano), and 64 MB on the others. At the limit,
  or if the machine has no more memory, the program is ended with a message, and so is the line. The
  memory comes back as the text is read.
- If a program of the line sends another command line (function 150), or activates a do-file as `DO`
  does, that runs after the whole line, and its output isn't in the pipe.

### `more`

`... | more` and `more name ...` show a page at a time. At `--More--` the space bar shows the next page,
RETURN one more line, and `q` or Ctrl-C ends it. The key comes from the keyboard, also in a do-file. If
its own output goes to a file, `more` doesn't ask. Patterns and quotes work as with `ls`.

### `cat`, `grep` and `sort`

| Command | What it does |
|---|---|
| `cat [name ...]` | Writes the files one after the other: `cat ONE.TXT TWO.TXT > BOTH.TXT` |
| `grep [-i] [-v] word [name ...]` | Writes the lines that have the word. `-i` ignores capitals (A to Z), `-v` gives the other lines. The word is plain text and not a pattern; with spaces it takes quotes. With several files, each line starts with the name of its file. The exit code is 1 if there is no line |
| `sort [-r] [name ...]` | Writes the lines in order, `-r` backwards. The order is that of `ls`: capitals don't count, and punctuation and digits come before letters |

- Without names they read the input, as in `DIR | grep TXT`. Without that they take what is typed, until
  a line with Ctrl-Z (or Ctrl-D): `cat > NOTE.TXT` writes a short text.
- They are for text. Every line they write ends with CR LF, also if the file has LF alone or no end
  in the last line. To copy a file as it is, use `cp` or `COPY`.
- `sort` keeps all lines in the memory of the program (`TPAMB`), and says so if that isn't enough. `grep` takes
  lines of up to 64 KB.
- `>` empties the file before the program starts, so `sort X.TXT > X.TXT` loses the text. `sort X.TXT | cat > X.TXT`
  works: its last program starts when `sort` has ended.

## What goes where

Everything a program writes with the console functions goes to the file. These stay on the screen:

- what the kernel itself writes: questions about a disk that isn't ready, the message of a program
  that is stopped, and the keys of Ctrl-S;
- the errors of our own commands, how to use them, and `stderr` in C programs;
- the questions of our own commands, such as `Ok to delete (y/n)?` and the `*`, with the answers, and how
  far `VERIFY`, `FORMAT` and others are.

So the file has the results: `COPY *.TXT B: ;N > LOG.TXT` lists what was copied, and a file that wasn't is on
the screen. `MOUNT` is an exception, because its source is shared with the Z80 and the 8086: all it writes goes
to the file. The same holds for the programs of other systems.

A program that stops after each screen of text does so here too, if it doesn't look at the status
below. Its question is then in the file, and a key goes on. `DIR`, `TYPE` and the others of this
repository don't stop.

If the output can't be written, because the disk is full or the server is gone, the program runs to
its end, what it still writes is lost, and then `The output is not complete` is shown with the
reason. The rest of the line is cancelled. What was written before stays in the file.

## Input from a file

- The end of a line (CR LF, or LF alone) is a RETURN. The file ends at its last byte or at a Ctrl-Z,
  as text files do in TurboDOS.
- The characters are not shown on the screen.
- After the end, a program that waits for a character gets Ctrl-Z, and one that reads a line gets an
  empty line. Our own commands take the end as a Ctrl-C at their question. A program that asks a
  hundred times after the end is stopped.
- A Ctrl-C in the file is an ordinary character. Ctrl-S Ctrl-C on the real keyboard stops the
  program, and so do the other keys of Ctrl-S.
- This is for text, also in 8-bit mode (`SETATTN RAW`): a program that wants a binary file unchanged
  has to open it itself. It holds for pipes too.

## For programs

A program need not know about any of this. One that wants to can ask the local T-41 module `CONCTL`
(base 16, see section 3.4 of `TURBODOS_ZIG_SESSIONS.md`):

- Function 0: byte 11 of the record is 0 for an ordinary console; 01h is set if the input comes
  from a file or a pipe, 02h if the output goes to one, and 04h once the input has ended.
- Function 4: writes up to 128 bytes of the record (the length is in `DX`) to the screen, also when
  the output goes to a file.
- Function 5: waits for a key and returns it in `AL`, also when the input comes from a file or a
  do-file.

In Zig these are `io.isRedirected`, `io.isInputRedirected`, `io.writeScreen`, `io.screenLine`,
`io.screenFmt` and `io.readKey` of `libtdos`. In C,
`isatty(0)` and `isatty(1)` say 0 for a file, and `stderr` is the screen. C programs find the end of
the input as `EOF`.

## In the kernel

`cmdint.zig` takes the files off the line, `conrdr.zig` opens, buffers and closes them, and the
console functions in `osntry.zig` go there first. A command with a redirection takes 8 KB of
memory while it runs, and a pipe what its text needs, others nothing. The output is written 1,024 bytes at a time, the input
is read in the same way. The handles belong to the session: the program can't close them, and a
program that is stopped or crashes still leaves a closed file with all it wrote.

Opening the same file twice in one session isn't refused by `tdfsd`, so the kernel compares input and
output itself before it empties the output. If name and size are the same, it makes the output one
byte longer for a moment and looks whether the input grows.

## Tests

`python3 tests/run_redirect.py [RV64 RV32 X64]` uses a `tdfsd` drive, a FAT32 and a FAT12 disk: our
commands, C and `.386` programs, quotes, user areas, errors, a full disk, Ctrl-S Ctrl-C, do-files, pipes,
`more`, `cat`, `grep` and `sort`, and the messages of the commands.
The rules for lines and characters have unit tests in `cmdint.zig` and `conrdr.zig`.
