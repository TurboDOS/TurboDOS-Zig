# TCP/IP

`TCPIP` gives a machine an IPv4 address on the network card that it also uses for
tdfsd. It answers ping, and other programs open and take TCP connections through it.
`ECHOD` is the first such program. Telnet and SSH come later.

TCP/IP is not part of the kernel. The kernel hands IP and ARP frames to one
program, and `TCPIP` is that program. It also keeps a buffer for each connection
between `TCPIP` and the program that uses it. When it fails, the machine goes on, and the
service manager starts it again. The protocols are those of zmoltcp
(`third_party/zmoltcp`).

## Turning it on

1. The `.GEN` file needs the modules `NETFRM`, `SOCMGR` and `SVCMGR`. The files
   for QEMU and the PC in `sys/` have them. Without `SOCMGR`, `TCPIP` only answers
   ping.
2. Write `TCPIP.CFG`:

   ```
   ; this machine
   ADDRESS 192.168.1.50
   MASK    255.255.255.0
   GATEWAY 192.168.1.1
   ```

   | Line | Meaning |
   |---|---|
   | `ADDRESS` | The machine's address. Needed, and must be free in your network |
   | `MASK` | The network mask, 255.255.255.0 without this line |
   | `GATEWAY` | The router, for machines outside the network. Without it, only the own network works |

   A `;` starts a comment. A line with a mistake ends `TCPIP` with the number of the
   line. The file has at most 4 KB.
3. Start it as a service (see `TURBODOS_ZIG_SERVICES.md`):

   ```
   TCPIP, RESTART READY, TCPIP
   ```

**Machines that share drive A: need different addresses.** Give the command another
file (`TCPIP A:OFFICE.CFG`) in a services file of its own for each machine (`SVCFN` in
the `.PAR` file). Two machines with one address disturb each other, and `TCPIP`
doesn't notice it.

## The command

`TCPIP {d:filename}` takes `A:TCPIP.CFG` when no file is given. It needs a privileged
user. At the prompt it runs until you type Q. As a service, `SERVICE STOP TCPIP` ends
it. After a change to the file, use `SERVICE RESTART TCPIP`.

`SERVICE LOG TCPIP` shows the address, or why it ended. `TCPIP: internal error` means
a fault in the program itself.

The first ping from a machine that `TCPIP` hasn't heard of since its start can stay
without an answer: it has to ask for that machine's MAC address first. A ping with
more than 1472 bytes of data gets no answer.

## Limits

- 32 connections and 8 listening ports for the whole machine. Up to 16 connections can
  wait for one program to accept them.
- Only TCP over IPv4: no UDP, no names (DNS), no DHCP.
- A machine can't connect to its own address.
- A connection that doesn't open within 30 seconds has failed. After a program has
  closed its side, the rest of its data has 60 seconds to arrive. A silent machine is
  asked every minute if it is still there, and given up after 3 minutes.
- When many machines ask for connections and never answer, others may have to wait
  some seconds.
- Anyone on the same network can send false ARP packets and take over an address, as
  on any IPv4 network. Data is not encrypted.

## `ECHOD {port}`

Sends back what it receives on a TCP port, 7 if none is given, for up to 24
connections. It is an example for writing a service, and a test for the network. At
the prompt, Q ends it. As a service:

```
TCPIP, RESTART READY,             TCPIP
ECHOD, RESTART READY AFTER=TCPIP, ECHOD
```

Don't leave it on: nobody needs it in daily use. When `TCPIP` ends, `ECHOD` waits
until it is back.

## Writing a network program

`src/user/libtdos/socket.zig` has the calls, and `src/user/cmd/echod.zig` is a complete
example.

```zig
const listener: socket.Socket = try .listen(8000, 4);
const s = try listener.accept(socket.FOREVER, null);
const n = try s.receive(&buf, 50); // up to 50 ticks of 20 ms; 0 = the other side has finished
_ = try s.send(buf[0..n], 50); // returns how much it took
s.close();
```

- `send` and `receive` move at least one byte, or fail with `Again` when the time is
  over. They seldom move all, so call them in a loop.
- `wait` waits for up to 40 sockets at once.
- A service should not wait longer than a second, so that it notices `shouldStop()`.
- When a program ends, however it ends, its connections are closed. What it has sent
  still arrives. If it left data unread, the other side sees a reset.
- When `TCPIP` ends, all calls fail with `Reset` or `NoNetwork`. Close the sockets, wait
  until `localAddress()` works, and listen again, as `ECHOD` does.

### Functions 263 and 265: connections

`263` takes a block of 32 bytes (28 in 32-bit programs):

| Offset | Field | Meaning |
|---|---|---|
| 0 | `op`, 16 bits | See below |
| 2 | `port`, 16 bits | |
| 4 | `addr`, 4 bytes | |
| 8 | `handle`, 32 bits | |
| 12 | `len`, 32 bits | Bytes at `buf`; for `0x0301` the longest queue, 1 to 16 |
| 16 | `buf`, an address | |
| 24 (20) | `wait`, 32 bits | Ticks of 20 ms, or 0xFFFFFFFF for no limit |

| `op` | | Needs | Returns |
|---|---|---|---|
| `0x0300` | Address | | 0, and `addr` |
| `0x0301` | Listen | `port`, `len` | A handle |
| `0x0302` | Accept | `handle`, `wait` | A new handle, and `addr` and `port` of the other side |
| `0x0303` | Connect | `addr`, `port` | A handle at once, before the connection is open |
| `0x0304` | Send | `handle`, `buf`, `len`, `wait` | How many bytes it took |
| `0x0305` | Receive | `handle`, `buf`, `len`, `wait` | How many bytes came, 0 at the end |
| `0x0306` | Close | `handle` | 0 |
| `0x0307` | Abort | `handle` | 0. The other side sees a reset |

The numbers are the ones that the TurboDOS roadmap reserves for sockets, so that the
same calls can come to the other versions.

`265` waits: address of a list, number of entries (1 to 40), ticks. It returns how many
entries are ready. An entry has 8 bytes: the handle, 1 for a socket, what to wait for
(1 = data, the end, or a connection to accept; 2 = room to send), and the answer (also
4 = failed). Other kinds of things to wait for can come later.

| Result | Meaning |
|---|---|
| -1 | `TCPIP` does not run, or a system without `SOCMGR` |
| -3 | Not a handle of this program |
| -4 | Bad address, length or parameter |
| -5 | Nothing within the time given |
| -6 | Ports below 1024 are only for privileged users |
| -7 | Not enough memory |
| -8 | Another program listens on this port |
| -9 | The connection was reset, or `TCPIP` has ended |
| -10 | Refused |
| -11 | No answer |
| -12 | Too many connections or listeners |

### Function 264: the other side

Only the program that has the network card can call `264`. `TCPIP` uses it to say that
it is there, to read the states of all sockets, and to move their data. It is not meant
for other programs: `src/kernel/socmgr.zig` describes it.

## Functions 242 to 244: Ethernet frames

One program can receive and send IPv4 (`0x0800`) and ARP (`0x0806`) frames, beside
the tdfsd traffic and with the same MAC address. Blocks and results are those of
TurboDOS 86 PC SMP (`PROGRAMMERS_GUIDE_386.md` there). `src/user/libtdos/net.zig` has
them as Zig functions.

| Function | Block | What it does |
|---|---|---|
| 242 | `Status`, 32 bytes | `op` 0 = status, 1 = claim, 2 = release. Fills in the clock in ms, the MAC address, the owner and the counters |
| 243 | `Transfer` | Copies the next frame to `buf` (`len` at least 1514). Returns its length, or 0 for none |
| 244 | `Transfer` | Sends `len` bytes (14 to 1514) from `buf`. The source address is always the card's, and a short frame gets zeros up to 60 bytes |

| Result | Meaning |
|---|---|
| -1 | No network interface, or a system without `NETFRM` |
| -2 | Another program has it |
| -3 | This program has not claimed it |
| -4 | Bad pointer, length, `op` or frame type |
| -5 | No free transmit buffer: try again |
| -6 | Only privileged users may claim it |
| -7 | Not enough memory |

What differs from PC SMP:

- Only a privileged user can claim the interface (-6), and claiming takes 128 KB of
  memory (-7).
- `wait` in the block of 243 is a number of ticks of 20 ms, up to 50. Other programs
  run meanwhile. PC SMP knows only 0 and 1, which mean the same here.
- 64 frames can wait for the program. Later ones are lost and counted in `dropped`.
- `buf` is an address of 8 bytes in 64-bit programs, so the block is longer there.
- `.386` programs can't use these calls yet: they get -1.

The claim ends with the program, however it ends.

## Tests

`python3 tests/run_tcpip.py` runs the kernel on all three CPUs with a network that the
script plays itself: ARP, pings of all sizes, pieces, wrong checksums, traffic during
a file transfer and without tdfsd, stopping and crashing programs, and random and
damaged packets.

`python3 tests/run_sockets.py` tests connections, with the TCP of Linux at the other
end, in a network of its own: many at once, lost packets, slow and vanishing partners,
false requests, random packets, and the end of each program in every way. It needs
`unshare`, `ip`, `/dev/net/tun` and the right to make a user namespace.

With `FUZZ_SECONDS=3600`, both send random packets for an hour.
