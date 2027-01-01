# Drivers in files

A PC can have a network card that no driver in the kernel knows. With the module
`LODDRV` (`sys/PCSLV.GEN` has it), the system then looks for a driver on the stick
that it was started from, and loads it. A driver file works with every later kernel: it
doesn't have to be made together with it.

The drivers that a PC needs to get that far are still linked in: screen, keyboard,
timer, USB with its sticks, and the network cards `CKTE1K` and `CKTUSB`. Now there are
driver files only for network cards, on the PCI bus and on USB. The RISC-V systems have
all their drivers linked in, and nothing of this.

| File | For |
|---|---|
| `CKTE1K.DRV` | Intel 82579LM, 82579V, 82574L, for a system without the module `CKTE1K` |
| `CKTASX.DRV` | USB adapters with ASIX's AX88179, AX88179A or AX88178A. `CKTUSB` takes those that have CDC-ECM, which an AX88179 without the A hasn't |
| `CKTRTL.DRV` | Realtek's Ethernet for 10 and 100 Mbit/s with the PCI number 10ec:8136, which laptops have: RTL8100E, 8101E, 8102E, 8103E, 8105E, 8106E, 8107E, 8401E and 8402. And the RTL8139C+ (10ec:8139), but not the older RTL8139 |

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

An adapter on USB can also be plugged in later. When it is pulled out, its driver stays in
memory and is used again as soon as it is back, also without the stick. Another adapter
then gets its own driver.

The screen shows which driver has started, or the numbers of the card that has none:

```
CKTE1K 1.0: Intel 82574L, address 52:54:00:00:15:02, IRQ 11, link up
No driver for the Ethernet card 10ec:8168
CKTASX 1.0: ASIX AX88179, address 00:0e:c6:12:34:56, on USB, link up
```

Other devices on USB that no driver knows, such as a camera, are named only in
`SERVICE LOG`.

`SERVICE` lists the drivers in the directory, below the services. `SERVICE LOG` has all
messages, and `SERVICE LOG name` those about one driver:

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

### Lines for a single driver

The services file can say something about one driver, in 8 lines at most. The name is
that of its file.

```
DRIVER CKTASX = OFF
DRIVER CKTE1K = K:/TEST
DRIVER CKTE1K = 8086:1502
DRIVER CKTE1K = K:/TEST 8086:1502
```

- `OFF`: it isn't loaded by itself, only with `SERVICE START CKTASX`.
- A directory: this one is loaded from there, and not from that of the others.
- Vendor and device: it is for this device and no other. That says which one of two cards
  has the circuit. It is also a way to try a driver on a device that its file doesn't
  name: the driver can still refuse it.

These lines count from the first device on only when the services file is on the stick.
One on a drive of the server is read later, and then they count for adapters that are
plugged in after that.

`SERVICE START name` has the manager look for a device for this driver. It also tries a
driver again that has failed, or after Esc. That needs a prompt while no network card has
a driver: on the stick (`K:`), with `SERVICE.X64` there, after an adapter was pulled out.
There is no `SERVICE STOP` for a driver: it runs until the system stops.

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

`src/drivers/asix_eth.zig` (`CKTASX`) is the example for a device on USB.

| Operation | What the driver does | May wait |
|---|---|---|
| Start | Takes the device of the packet or refuses it. Its interrupt stays off | yes |
| Enable | The kernel is ready: turns the device's interrupt on | no |
| Interrupt | Looks at the device. Also called 50 times a second or more, because some PCs give a card no interrupt | no |
| Stop | Makes the device quiet, before the system stops. Interrupts can be off then | yes |
| Send, Receive | One Ethernet frame, without its checksum | no |
| Room | How many frames it can send now | no |
| State | The address of the card, and if its cable has a link | no |
| Look (USB) | Comes 10 times a second: the time for control transfers, and to clear a pipe after an error | yes |
| Done (USB) | A transfer on a pipe has ended | no |
| Gone (USB) | The device has been pulled out | no |

An operation that the driver doesn't know gets the answer `ERR_UNKNOWN`.

Start gives the driver a table of functions: write a message, stop the system with a
message, wait, interrupts off and back, PCI configuration, map the registers of a
device, and the physical address of its own memory. That memory, all variables included,
is in one piece below 1 GB, so a card can read and write it.

For a device on USB there is another table, `Kernel.usb`. In Start, the driver sets the
device up with control transfers and opens pipes, which are its bulk endpoints. From
Enable on it starts transfers on them, one at a time on each, and Done tells how each has
ended. After an error the pipe has to be cleared, in Look. The kernel closes the pipes
when the device is gone. Interrupt and Stop are not called for these devices.

Rules:

- Wait only with `delayUs`, and only where the table says so. Long waits in Start leave
  the processor to others (Implementor's Guide, chapter 4, "Task Dispatching").
- No floating point and no SSE registers: they belong to the running program.
- After Start has returned an error, and after Stop, the device must not write to memory
  any more: the driver's memory is used for something else.

### Versions

Each kind of driver has its own version of the interface. That for network cards is
**1.1**. A driver names the oldest version that has all it uses: `CKTE1K` needs 1.0, and
`CKTASX` 1.1.

| Version | New |
|---|---|
| 1.0 | Network cards on the PCI bus |
| 1.1 | Network adapters on USB |

- **What is in a version stays as it is.** No field moves, and no number gets another
  meaning. The kernel doesn't compile if a structure of it has changed.
- New things go at the end of a structure or get a new number, and the second digit goes
  up. Drivers for the older version still work. A driver that needs 1.1 is refused by a
  kernel that has only 1.0, with the message that it needs a newer system.
- Should something have to change its meaning, it would be 2.0, and drivers for 1.x would
  be refused.

`tests/run_drivers.py` also runs the drivers that are built from the commits in which 1.0
and 1.1 were fixed.

### The file

`tools/mkdriver.zig` makes it from a position independent ELF program:
a header of 64 bytes (`src/drivers/driver_file.zig`: processor, kind, version of the
interface, name, sizes, CRC-32), the numbers of the devices, the driver's memory, and
a list of the places in it that hold an address. The kernel checks all of it, puts the
driver into free memory, and adds where that is to these addresses.

## Not there yet

Drivers for other things than network cards, and on USB interrupt endpoints and drivers
for a whole class of devices. They can be added to the interface when a driver needs
them.
