# MEX: the Modem Executive

`MEX` is a terminal and file-transfer program for a comm channel or a TCP connection.
It follows the command set of Ron Fowler's MEX and MEX+ 1.65: terminal mode, Hayes
dialling, a phone library, READ files, and the transfer protocols XMODEM, MODEM7,
YMODEM, ZMODEM, Kermit and CompuServe B. The original 8080 sources of the main program
were never released. This one is a native TurboDOS-Zig program (`.R32`, `.R64`, `.X64`).

Modem I/O is T-functions 34 to 40, the same calls the TurboDOS overlay `MXH-TD40` used.
The 8080 overlays themselves are not loaded: the channel code and the Hayes dialler are
built in. See `docs/TURBODOS_ZIG_SERIAL.md` for the ports. A `CALL` to an address uses
TCP through `TCPIP` (`docs/TURBODOS_ZIG_TCPIP.md`).

## Setting it up

1. The `.GEN` file needs `COMUART` or `COMUSB` for a modem, and `NETFRM` and `SOCMGR`
   for TCP. The files in `sys/` have all of these.
2. Put `MEX.R32`, `MEX.R64` or `MEX.X64` on a drive the session can reach.
3. The channel must be free. `SERIALD` claims the ports it gives sessions, so stop that
   service, or use a channel `SERIALD` does not hold.
4. Always 8 bits, no parity, 1 stop bit. That is what the comm-channel drivers provide.
5. For TCP, `TCPIP` must run and have an address. There are no names: `CALL` takes
   `a.b.c.d` or `a.b.c.d:port`.

```
0A}MEX
0A}MEX 1
0A}MEX 1 SET BAUD 9600
```

Without a number, `MEX` uses channel 0. A number after `MEX` is the channel. Words after
that run as MEX commands, then the prompt comes.

`MEX.INI` on the current drive runs at the start, unless `STAT INITFILE OFF`.
`MEX.HLP` or `HELP.MEX` is the help file for `HELP`. `FONE.PHN` is the usual phone library.

## What the user sees

```
MEX+ (Modem EXecutive) V1.65  TurboDOS-Zig
NightOwl Software / Ron Fowler command set
For TurboDOS, Comm Channel 0, 9600 baud
(for aid, type HELP or "?")
[MEX] A0>>
```

The prompt is the id, the current drive and the user area. `CPM`, `BYE`, `EXIT`, `SYSTEM`
and `DOS` leave MEX. `HELP` or `?` lists the topics in `MEX.HLP`. `HELP CALL` shows one
topic.

A line can hold several commands, separated by `;` (`STAT SEP`). A line that starts with
`;` is a comment. A line that starts with `*` runs the rest as a command.

## Terminal mode

`T` is terminal mode: keys go to the channel, and what comes back is shown. `E` is the
same with remote echo. `L` echoes locally.

```
[MEX] A0>>T
[MEX] A0>>T LOG.TXT
[MEX] A0>>TA LOG.TXT
```

A filename after `T`, `E` or `L` starts a capture file. `A` appends to one that is
already there.

The escape character is Ctrl-J (`STAT ESC`). After it:

| Key | What it does |
|---|---|
| `E` | leaves terminal mode |
| `?` | lists these keys |
| `S` | starts capture |
| `U` | pauses capture |
| `T` | asks for a file and sends it as ASCII |
| `P` | turns printer echo on or off |

Any other key after the escape goes to the channel after the escape character itself.
While terminal mode is on, the console is in 8-bit mode and attention is off, so a
transfer or a full-screen host can use every byte. Leaving terminal mode puts the
console back.

`STAT CIS ON` (the default) watches for CompuServe B: DLE or ENQ from the host starts a
download or upload. `STAT FILTER ON` keeps control characters other than CR, LF, BS and
TAB off the screen. `STAT DEBUG ON` shows each received byte in hex.

## Dialling

`CALL` (or `CAL`) dials a Hayes modem and, after `CONNECT`, enters terminal mode. `DIAL`
dials and stays at the prompt. `DSC` (or `DISC`) sends `+++` and `ATH`, then drops DTR.
A TCP call is closed the same way.

```
[MEX] A0>>SET BAUD 9600
[MEX] A0>>CALL 5551234
[MEX] A0>>CALL NITEOWL CIS #
[MEX] A0>>DIAL NITEOWL
[MEX] A0>>CALL 10.99.0.1:23
[MEX] A0>>DIAL 10.99.0.1:2000
[MEX] A0>>DSC
```

The dial string is `ATDT` and the number. `SSET DIAL P` uses `ATDP`. `SSET INIT` sends a
Hayes init string. Spaces, dashes and parentheses in the number are skipped. A `/` starts
a comment.

A number that is an IPv4 address is a TCP call, not a Hayes number. Without a port, the
port is 23. Port 23 is Telnet: MEX asks for binary both ways, accepts the server's echo
and suppress-go-ahead, and doubles 255. Any other port is raw bytes. `TCPIP` must run.
A machine cannot call its own address. After `CONNECT`, `T`, `S` and `R` use the
connection. A closed connection is a lost carrier. `STAT` shows the peer.

A name from the phone library can stand in for the number. Several names on one `CALL`
are tried in turn. `#` redials until a connection, or `# 5` for five rounds. Ctrl-C stops
the wait. The modem answers `CONNECT`, `BUSY`, `NO CARRIER`, `NO ANSWER` or `NO DIALTONE`,
or carrier detect counts as `CONNECT`.

## Phone library and keys

A phone file has one entry a line:

```
NITEOWL = 5551234/the board
CIS = 5559876 1200
OFFICE = 10.99.0.1:23
```

The form is `NAME = NUMBER`, or `NAME NUMBER`, and an optional baud rate. `LOAD FONE.PHN`
reads a library. `SAVE FONE.PHN` writes the one in memory. `PHONE` lists it. `PHONE NAME`
lists matching names. `PHONE NAME = NUMBER` adds or changes an entry.

`KEY` lists the keystrings. `KEY A=ATZ^M` sets one: in terminal mode that key sends the
string. `^M` is RETURN. `LOAD KEYS.KEY` and `SAVE KEYS.KEY` read and write them.

## File transfer

`S` sends and `R` receives. The default protocol is MODEM7 (`PROTO M`). `PROTO K`,
`PROTO Y` and `PROTO Z` change the default for later `S` and `R`.

| Command | Protocol |
|---|---|
| `S file` / `R file` | XMODEM, checksum or CRC (`STAT CRC`) |
| `SB files` / `RB` | MODEM7 batch |
| `KS files` / `KR` | Kermit |
| `YS files` / `YR` | YMODEM batch |
| `ZS files` / `ZR` | ZMODEM batch |
| `MS` / `MR` | MODEM7, whatever `PROTO` is |

Wildcards on `S` (`S *.TXT`) use batch for MODEM7, and always for YMODEM and ZMODEM.
`R` without a name is a batch receive: the sender gives the names.

Secondary options sit between the command letter and the name, as in `STQ FILE.TXT`:

| Option | Used with | What it does |
|---|---|---|
| `A` | `T` `E` `L` | append to the capture file |
| `B` | `R` `S` | MODEM7 batch |
| `D` | `R` `S` | disconnect after the transfer |
| `E` | `R` `S` | terminal mode with echo after the transfer |
| `K` | `S` | 1K packets (XMODEM and YMODEM) |
| `L` | `T` `E` | local echo |
| `Q` | `R` `S` | quiet: no progress dots |
| `R` | `R` `S` | view received characters |
| `S` | `R` `S` | view sent characters |
| `T` | `R` `S` | terminal mode after the transfer |
| `V` | `R` `S` | view the transfer as ASCII |
| `X` | `R` `S` | disconnect and leave MEX after the transfer |

`GLOBAL KQ` sets defaults for those options.

A file that is being received has the type `.$$$`. When it is complete, it gets its own
name and takes the place of an older file. `STAT BAKFILE ON` keeps the older one as
`.BAK`. With `BAKFILE` off, YMODEM receive follows `YM.COM`: it renames the older file to
a free `.$J`, `x$` or `xy$` name, or leaves the new file as `.$$$`. When a transfer
fails, the `.$$$` file goes and the older file stays. One Ctrl-C ends a transfer.

XMODEM waits for NAK or `C`, sends 128-byte blocks (1K with `K`), and pads the last
block with Ctrl-Z. MODEM7 sends each name a character at a time before the file.
YMODEM sends block 0 with the name and the length, then the file, and a null block 0
at the end. ZMODEM streams with CRC-16 or CRC-32 and can restart from a receiver's
`ZRPOS`. Kermit uses classic packets, and `&` before characters over 127 if the other
end knows that. `KGET`, `KPUT`, `KBYE`, `KFIN` and `KLOG` talk to
a Kermit server. `KSET` shows its argument.

`STAT RTIME` is the wait, in seconds, for a transfer reply. `STAT CRC OFF` or
`STAT CHECKSUM ON` starts XMODEM with a checksum.

A transfer needs the other end to be ready: `R` on one machine and `S` on the other, or
`rb`/`sb`, `rz`/`sz`, or a host that speaks the same protocol.

## Capture, ASCII send, and the disk

`TERM file` opens a capture file and writes to it as characters arrive. `TERMA file`
appends. `WRT` closes it. `DEL` closes it and deletes it. `VIEW` shows the last 16,384
bytes. `STAT BUFFER` shows how many bytes have been written. `STAT TSTAMP ON` puts the
date and time in the capture when terminal mode starts.

`TRANSMIT file` sends a file as ASCII. `TRANSMIT file S` waits between characters
(`STAT WCHAR`). `SENDOUT text` sends a string, then waits `STAT REPLY` seconds for a
reply, up to `STAT RETRY` times. `PREFIX` and `SUFFIX` wrap that string. The default
suffix is RETURN.

Inside MEX, `DIR`, `ERA`, `TYPE`, `REN old new`, `LOG` and a drive/user such as `B:` or
`5A:` work on the current drive. On a FAT or tdfsd drive a name can have a `/` path,
as in `TYPE SUB/FILE.TXT` or `YS SUB/FILE.TXT`. The length of a file is the exact one
where the drive has T-44 to T-49. `TYPE file P` turns paging off. `ALT` remembers the
drive and user for `STAT SEARCH`. `CLS` sends Ctrl-Z to the console.

## STAT, SET and SSET

`STAT` shows the switches, characters and values. `STAT ?` lists the names. `STAT CRC ON`
sets one.

| Name | What it is |
|---|---|
| `CRC` / `CHECKSUM` | XMODEM error check |
| `CIS` | CompuServe B in terminal mode |
| `BAKFILE` | keep the old file as `.BAK` |
| `FILTER` | hide control characters in terminal mode |
| `DEBUG` | hex dump in terminal mode |
| `SILENT` | READ without echoing the commands |
| `EXTEND` | an unknown command is a READ file |
| `INITFILE` | run `MEX.INI` at the start |
| `BELL` | bell after a late connect |
| `HEX` / `DECIMAL` | radix of `STAT` numbers |
| `ESC` | terminal escape, default Ctrl-J |
| `SEP` | command separator, default `;` |
| `RTIME` | transfer timeout, seconds |
| `REPLY` / `RETRY` | `SENDOUT` wait and tries |
| `PAGE` | `TYPE` page length |
| `WCHAR` / `WLINE` | ASCII send delays |
| `SEARCH` | where `READ` and `LOAD` look |
| `CHANNEL` / `BAUD` | the comm channel; after a TCP call, `STAT` shows the peer |

`SET BAUD 9600` and `SET CHANNEL 1` change the rate and the channel. `SET ?` shows both.
Rates are those of T-37, from 300 to 115200. `SSET` is the Hayes overlay: `INIT` and
`DIAL T` or `P`.

`CLONE` writes `MEX.CFG` with the channel, baud, CIS and CRC. `CLONE name` uses that
file. `ID name` changes the prompt. `COLD` clears the phone library and the keys.
`INSTALL` reports that the optional MEX modules are built in.

## READ files

`READ name` runs a file of MEX commands. Without a type, the name gets `.MEX`.
`READ name arg1 arg2` fills `{1}`, `{2}`, and `{1:default}` when an argument is missing.
`;` starts a comment. `SILENT ON` hides the commands as they run. `SKIPIF` skips the
next command when the last `VALUE`, `CALL` or `SENDOUT` result matches. `STOP` ends the
READ. `VALUE`, `PUSH` and `POP` keep that result. READ files can nest four deep.

```
; CALLN.MEX
STAT SILENT ON
CALL {1}
SKIPIF = 0
BELL 3
T
```

`WAIT TIME 14:30` waits until that time. `SLEEP n` waits n seconds. `TIME` shows the
clock. `BELL n` rings the console.

## Limits

- One channel at a time. `SET CHANNEL` releases the old one and claims the new one.
- One TCP call at a time. `DSC` closes it. SSH is later.
- `VIEW` shows the last 16,384 bytes of the capture. The file itself has every byte.
- Phone library: 36 entries. Keys: one string for each character.
- File names are 8.3. A FAT or tdfsd drive can also take a `/` path.
- `.CMD` MEX under `TZ80` is the original 8080 program. This `MEX` is the native one.

## Tests

`python3 tests/run_mex.py`, on all three CPUs: XMODEM, YMODEM, ZMODEM and Kermit
against a host that speaks the same protocol, a file whose length is not a multiple of
128, a `/` path, capture written through to the file, and TCP and Telnet calls to a
host listener. Also more than 255 blocks, blocks that come twice, damaged ZMODEM data,
Ctrl-C, `TERMA`, and the programs of `lrzsz` and `gkermit` if the host has them. The TCP tests need `unshare`, `ip` and `/dev/net/tun`, as
`tests/run_sockets.py` does.

## The source

`src/user/cmd/mex/mex.zig` is the command loop. `modem.zig` is T-34 to T-40, or the
TCP call when one is open. `stop.zig` is Ctrl-C. `net.zig` is the socket. `telnet.zig` is the Telnet client.
`xmodem.zig`, `ymodem.zig`, `zmodem.zig`, `kermit.zig` and `cis.zig` are the protocols.
`disk.zig` is the files. YMODEM follows Chuck Forsberg's note and Michael J. Winter's
`YM.COM` (`YM.DOC`, `YMSND.MAC`, `YMRCV.MAC`, `YMCMN.MAC`). ZMODEM follows Forsberg's
public note. Telnet follows RFC 854, 856 and 858. `telnet-zig` and ZTelnetLib were
looked at and not used: one needs a hosted Zig and `std.Io`, the other is not an MIT
licence. The manuals used are the 8086 Programmer's Guide, chapters 2, 3 and 5
(file sharing and lengths, T-functions 34 to 40 and 44 to 49), the MEX1 User's Guide,
`MEX.HLP`, and `docs/TURBODOS_ZIG_TCPIP.md`.
