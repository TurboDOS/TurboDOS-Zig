# TCP/IP

`TCPIP` gives a machine an IPv4 address on the network card that it also uses for
tdfsd. For now it answers ARP and ping, and refuses connections. Calls for other
programs (sockets), Telnet and SSH come later.

TCP/IP is not part of the kernel. The kernel only hands IP and ARP frames to one
program, and `TCPIP` is that program. When it fails, the machine goes on, and the
service manager starts it again. The protocols are those of zmoltcp
(`third_party/zmoltcp`).

## Turning it on

1. The `.GEN` file needs the modules `NETFRM` and `SVCMGR`. All files in `sys/` have
   them.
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
damaged packets. `FUZZ_SECONDS=3600` sends random packets for an hour.
