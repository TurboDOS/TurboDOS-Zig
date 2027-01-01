# Drivers in files

A PC can have a network card that no driver in the kernel knows. With the module
`LODDRV` (`sys/PCSLV.GEN` has it), the system then looks for a driver on the stick
that it was started from, and loads it. A driver file works with every later kernel: it
doesn't have to be made together with it.

The drivers that a PC needs to get that far are still linked in: screen, keyboard,
timer, USB with its sticks, and the network cards `CKTE1K` and `CKTUSB`. Now there are
driver files only for network cards on the PCI bus. The RISC-V systems have all their
drivers linked in, and nothing of this.

In the original, all drivers are linked in (8086 Implementor's Guide, chapters 2 and 5).
What is kept from there is the form of a driver: one entry point, with the number of an
operation and a packet.

## Using them

Copy the driver to the directory `DRIVERS` of the stick, as `K:/DRIVERS/CKTE1K.DRV`, and
start the PC again. That is all: each driver says in its file which devices it can handle.

1. The linked-in drivers go first. If one of them has the network card, no driver is
   loaded.
2. Then the files in the directory (`*.DRV`, 16 at most, in the order of their names).
   One that names the card's own numbers goes before one that is for the whole class
   of Ethernet cards. A driver can also refuse a card, and then the next one is asked.
3. There is one network circuit, so the first card with a driver is the one.

The screen shows which driver has started, or the numbers of the card that has none:

```
CKTE1K 1.0: Intel 82574L, address 52:54:00:00:15:02, IRQ 11, link up
No driver for the Ethernet card 10ec:8168
```

`SERVICE` lists the drivers in the directory, below the services, and `SERVICE LOG` has
the messages:

```
DRIVER    VERSION   STATE       DEVICE
CKTE1K    1.0       running     8086:10d3 Intel 82574L
RTTEST    0.3       failed      it needs a newer system
```

### Another directory

The last one of these that is given counts:

1. `DRIVERS` on the system disk (`SYSDSK`, the stick that the PC was started from).
2. `DRVDIR` in the `.PAR` file: the drive, 0 for the system disk and 1 for A, and the
   directory, with 22 characters at most. With `""` no driver is loaded.

   ```
   DRVDIR = 11,"TEST"
   ```
3. A line in the services file (`SVCFN`, see `TURBODOS_ZIG_SERVICES.md`), which has to be
   on the stick too. Without a drive it is the system disk. `OFF` loads none.

   ```
   DRIVERS = K:/TEST
   ```

A drive of the server can't be the place for the driver of the network card. If one is
given, the next place in this list counts, and the log says so.

### When something is wrong

- **Esc** during the start loads no drivers, and starts no services.
- A file that is damaged, cut off, no driver or for a newer system is reported and left
  out. The others are still tried.
- A driver is part of the system while it runs: nothing protects the system from it.
  A fault in one stops the system, and the message names the driver. Then delete the
  file from the stick on another computer. **Anyone who can write to the directory
  controls the system.**

## Writing a driver

`zig build drivers` makes the files, in `zig-out/bin`. `src/drivers/intel_eth.zig` is the
example: the same source is linked into the kernel by `CKTE1K` and is `CKTE1K.DRV`. For
another driver add a line to `addDrivers` in `build.zig`.

`src/drivers/driver_abi.zig` is the interface, with all its structures and numbers.
A driver has an `Info`: its name, its version, the devices it handles, the version of the
interface that it needs, and its entry point. Only whole numbers, addresses and
structures with the layout of C cross over, so it can be written in other languages too.

| Operation | What the driver does | May wait |
|---|---|---|
| Start | Takes the device of the packet or refuses it. Its interrupt stays off | yes |
| Enable | The kernel is ready: turns the device's interrupt on | no |
| Interrupt | Looks at the device. Also called 50 times a second or more, because some PCs give a card no interrupt | no |
| Stop | Makes the device quiet, before the system stops. Interrupts can be off then | yes |
| Send, Receive | One Ethernet frame, without its checksum | no |
| Room | How many frames it can send now | no |
| State | The address of the card, and if its cable has a link | no |

An operation that the driver doesn't know gets the answer `ERR_UNKNOWN`.

Start gives the driver a table of functions: write a message, stop the system with a
message, wait, interrupts off and back, PCI configuration, map the registers of a
device, and the physical address of its own memory. That memory, all variables included,
is in one piece below 1 GB, so a card can read and write it.

Rules:

- Wait only with `delayUs`, and only where the table says so. Long waits in Start leave
  the processor to others (Implementor's Guide, chapter 4, "Task Dispatching").
- No floating point and no SSE registers: they belong to the running program.
- After Start has returned an error, and after Stop, the device must not write to memory
  any more: the driver's memory is used for something else.

### Versions

Each kind of driver has its own version of the interface. That for network cards is
**1.0**. A driver names the oldest version that has all it uses.

- **What is in 1.0 stays as it is.** No field moves, and no number gets another meaning.
  The kernel doesn't compile if a structure of it has changed.
- New things go at the end of a structure or get a new number, and the version becomes
  1.1. Drivers for 1.0 still work. A driver that needs 1.1 is refused by a kernel that has
  only 1.0, with the message that it needs a newer system.
- Should something have to change its meaning, it would be 2.0, and drivers for 1.x would
  be refused.

`tests/run_drivers.py` also runs a driver that is built from the commit in which 1.0 was
fixed.

### The file

`tools/mkdriver.zig` makes it from a position independent ELF program:
a header of 64 bytes (`src/drivers/driver_file.zig`: processor, kind, version of the
interface, name, sizes, CRC-32), the numbers of the devices, the driver's memory, and
a list of the places in it that hold an address. The kernel checks all of it, puts the
driver into free memory, and adds where that is to these addresses.

## Not there yet

Drivers for USB devices, lines for a single driver in the services file (another file,
`OFF`, a fixed device), and `SERVICE START` for a driver.
