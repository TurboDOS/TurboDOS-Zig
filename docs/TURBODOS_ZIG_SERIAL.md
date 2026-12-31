# Serial ports: `COMUART`, `COMUSB` and `SERIALD`

A machine can have more serial ports than the one of its console: on the board, on PCI
cards, or as USB adapters. Each is a comm channel, which programs use with T-functions 34 to
40. `SERIALD` gives channels sessions: whoever presses RETURN on a terminal there gets
`LOGON`, as with `getty` on Unix.

## Setting it up

1. The `.GEN` file needs `COMUART`, `COMUSB` or both, and for sessions `SVCMGR` and `PTYMGR`.
   The files for QEMU and the PC in `sys/` have `COMUART`.
2. `USERID.SYS`, `LOGON` and `LOGOFF` must be on drive A (`TURBODOS_ZIG_LOGON.md`). **Give
   every user a password.**
3. In `SERVICES.SYS`, one line for all the ports that get sessions:

   ```
   SERIAL, RESTART READY, SERIALD 0=9600 1=115200/CTS
   ```

`SERIALD port{=rate{/CTS}} ...` takes the numbers of comm channels, 0 to 15. A rate is one of
the table of T-37: 150, 300, 600, 1200, 1800, 2000, 2400, 3600, 4800, 7200, 9600, 19200, 38400, 57600
or 115200. Without one, the port keeps what it has, 9600 at first. `/CTS` turns on the handshake with RTS and CTS, which a fast terminal or a long
listing needs. Always 8 bits, no parity, 1 stop bit.

`SERVICE LOG SERIAL` shows which ports are there, and who has logged on. `SERIALD` also runs
at the prompt, for a privileged user. Q ends it there.

The machine's own console stays where it is, in the system (`CONUART`). It isn't a comm channel.

## What the user sees

```
Press RETURN to log on
```

After that it is as with Telnet (`TURBODOS_ZIG_TELNET.md`): `LOGOFF` ends the session, and the
line above comes again. Ctrl-S `D` leaves the session running, and whoever logs on with the
same user id, on any port or over the network, can go back to it. The screen has 80 x 24
characters.

- When a USB adapter is taken out, or when the carrier (DCD) of a port goes off after it was
  on, the user has gone: the session goes on, and the next one has to log on. With a cable
  of three wires, or an adapter that doesn't report it, there is no carrier, so a terminal that is
  only switched off stays logged on. Use `LOGOFF` there.
- RETURN counts from about half a second after the line has gone out. What comes before that can
  be its echo, from a modem or a test plug.
- An adapter can be plugged in later. `SERIALD` sees it within a second.
- Two minutes to log on. Four ports at a time can be where nobody has logged on.
- 8 sessions, together with those of Telnet, SSH and `ATTACHD`.

## Which port is which channel

The `.PAR` file says it, in the form of `CONAST`: for each channel, from 0 on, the number of
the port at its driver, and the driver. `COMDRA` is the first of `COMUART` and `COMUSB` in the
`.GEN` file, and `COMDRB` the second.

```
COMAST = 0,(COMDRA)	; channel 0 = COM2
	 3,(COMDRA)	; channel 1 = first port of a PCI card
	 0,(COMDRB)	; channel 2 = first USB adapter
```

Without `COMAST`, channels 0 to 7 are the ports 0 to 7 of `COMDRA`, and channels 8 to 15 those of
`COMDRB`.

| Port of `COMUART` | PC | QEMU `virt` (RISC-V) |
|---|---|---|
| 0 | COM2 (2F8, IRQ 3) | first port on a PCI card |
| 1 | COM3 (3E8, IRQ 4) | second |
| 2 | COM4 (2E8, IRQ 3) | third |
| 3 to 7 | ports on PCI cards, in the order of the bus | fourth to eighth |

COM2 to COM4 keep their numbers when one is missing. The ports of `COMUSB`, and the line
`USBCOM` that gives each adapter a fixed one, are in "Comm Channels" of `README.md`.

## The driver `COMUART`

`src/drivers/uart_comm.zig` looks at each port to see which chip it has:

| Chip | Bytes it holds | Handshake with `/CTS` |
|---|---|---|
| 8250, 16450, 16550 without A | 1 | by the driver |
| 16550A | 16 | by the driver |
| 16650, and later ones with its EFR register | 32 used | by the chip |
| 16750 | 64 | by the chip |

On PCI it takes cards of class 7, subclass 0, with registers in I/O space, up to 8 ports in one window
(`src/drivers/pci_serial.zig`). The address and the interrupt come from the card, as the
firmware has set them; for QEMU's `virt` machine the driver sets them itself. Cards with
registers in memory, and those behind a PCI bridge, aren't found. Every PCI Express card is behind
one, so on a newer PC there are COM ports, a port of the chipset (Intel AMT) and USB adapters.

All chips are taken to have the clock of the PC, 1.8432 MHz. A card with a faster one, for more
than 115200 baud, has all rates too fast by the same factor.

ISA ports that share an interrupt line, such as COM3 with the console on COM1, can hide each
other's requests. The driver looks at them 50 times a second as well, so nothing hangs, but at a
high rate characters can be lost. Better give each its own line.

With `/CTS`, RTS goes off when less than 256 of the 1024 characters for input are free, and if the
other end goes on until all are full, the rest stays in the chip. Without it, the rest is lost.
A break is dropped.

## Function 270: a channel for one program

`270` takes the operation times 256 plus the channel, the address of a buffer and its length.
None of the operations waits.

| Operation | |
|---|---|
| 0 | Give the channel back. Input that nobody has read is dropped. The end of the program does it too |
| 1 | Claim it: until then, T-functions 34 to 40 of all others find no such channel. The port doesn't have to be there yet. Older input is dropped. For privileged users |
| 2 | Read what has come, up to the length. Returns how much |
| 3 | Write as much as there is room for. Returns how much |
| 4 | Milliseconds since the start of the system, 32 bits |
| 5 | How many characters are not on the line yet |

| Result | Meaning |
|---|---|
| -1 | A system without `COMUART` and `COMUSB` |
| -2 | Another program has claimed it |
| -3 | The caller hasn't claimed it |
| -4 | Bad parameter |
| -6 | There is no port, or its adapter has been taken out |
| -13 | Privileged users only |

To wait, use kind 5 of function 265 (`TURBODOS_ZIG_TERMINALS.md`). In `libtdos` it is `comm`. The rate and the signals
are set with T-functions 37 and 39, also by the owner.

## Tests

`python3 tests/run_serial.py`, on all three CPUs: COM2, COM3 and a PCI card with two ports on the PC,
PCI cards with three ports on RISC-V. Sessions on all ports at once with a long file, going back to a session, a restart
of the service, claimed channels, and 16384 characters out and back. The chips
that QEMU doesn't have (all but the 16550A), the handshake and the loss of the
carrier are not in it. The tests of `uart_comm.zig` (`zig build test`) have the first two, with a
chip made for them.
