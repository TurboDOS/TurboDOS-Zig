# TurboDOS-Zig

Portable multi-architecture TurboDOS kernel and slave operating system written in Zig (pinned to **Zig 0.17.1**), with minimal per-CPU assembly for boot, traps, and context switching.

## Plan & Architecture

See `docs/plans/PLAN_TURBODOS_ZIG.md` in [TurboDOS/TurboDOS86](https://github.com/TurboDOS/TurboDOS86) for the authoritative Phase 1–3 architecture, ABI, memory map, `.GEN`/`.PAR` system generation, and milestones.

- **Phase 1:** Diskless RISC-V slave OS targeting both `qemu-system-riscv64 -machine virt` (RV64) and `qemu-system-riscv32 -machine virt` (RV32) from one shared portable core (`src/kernel/`), talking to `tdfsd` over `virtio-net` (`EtherType 0x88B5`, Link Protocol v3).
- **Later Phases:** Local `FAT32`/`exFAT`, `NETSVC`/`ATTACH`, real RISC-V boards (VisionFive 2, Milk-V Duo S, RP2350), `TCC.R64`, and x86-64 `KER64` (TurboDOS 2.0).

## Quick Start

```sh
./fetch-zig.sh
.tools/zig build -Dgen=sys/RV64SLV.GEN
.tools/zig build -Dgen=sys/RV32SLV.GEN
TDFSD_BIN=/path/to/tdfsd ./tests/run_qemu.sh
```

`tests/run_qemu.sh` defaults `TDFSD_BIN` to `../tdfsd/tdfsd` (a `tdfsd` checkout beside `TurboDOS-Zig`) and accepts `SOAK_SECONDS` (default `15`) to control the keepalive soak duration.

## x86-64 PC (for comparison)

The same `src/kernel/` also runs on a 64-bit PC in QEMU (`-machine pc` or `q35`), with COM1 as the console and a virtio-net PCI card. Programs are static ELF files named `.X64`; system calls are `INT 0x30` with the function in `RAX` and the arguments in `RDI`, `RSI`, `RDX`.

```sh
.tools/zig build -Dgen=sys/X64SLV.GEN
TDFSD_BIN=/path/to/tdfsd python3 tests/run_x64.py          # the checks of run_qemu.sh, on the PC
TDFSD=/path/to/tdfsd-repo python3 tests/compare86/compare86.py SYSDIR86   # against a real 8086 slave (OSSLAVEV.SYS)
```

`X64SLV.GEN` boots only through QEMU's `-kernel` (PVH); for a real PC, see below. The kernel uses one CPU and at most 512 GB of RAM (tried with 6 GB). It starts as CPU 0 of its own machine: running beside the 16-bit master, as the plan for `KER64` has it, is not part of it.

### A real PC, from a USB stick (`PCSLV.GEN`)

`sys/PCSLV.GEN` is the system for a real PC. `zig build stick` makes the image of a USB stick that starts it from a BIOS and from UEFI firmware (64 bits, Secure Boot off):

```sh
.tools/zig build stick -Dgen=sys/PCSLV.GEN      # zig-out/bin/tdos-pc.img
sudo dd if=zig-out/bin/tdos-pc.img of=/dev/sdX bs=1M conv=fsync    # sdX: the stick. All on it is lost
python3 tests/run_pc.py                         # starts the image in QEMU, TDFSD_BIN as above (needs ovmf)
python3 tests/run_usb.py                        # USB devices, and other sticks (needs mtools, dosfstools, sfdisk)
python3 tests/run_drivers.py                    # drivers in files (needs mtools)
python3 tests/run_update.py                     # the command UPDATE (needs ovmf, mtools, dosfstools, sfdisk)
```

The stick has one FAT32 partition of 71 MB, with the system in the file `OSMASTER.SYS`, the name from the Implementor's Guide, and the loader for UEFI in `EFI/BOOT/BOOTX64.EFI`. For a new system copy that file (`zig-out/bin/OSMASTER.SYS`) to the stick on any computer, or use `UPDATE` in TurboDOS. Keep a second stick, for a system that doesn't start.

**`UPDATE` renews the stick while the PC runs from it:**

```sh
.tools/zig build update -Dgen=sys/PCSLV.GEN     # zig-out/STICK: copy it to the root of the server's drive A
```

```
0A}UPDATE
OSMASTER.SYS            changed     544219 bytes
Ok to update K: (y/n)? Y
OSMASTER.SYS copied and checked
K: is updated, and counts from the next start (SHUTDOWN). Old files: .OLD
```

`STICK` has the system, the drivers, the UEFI loader and the list `STICK.LST` with their checksums (SHA-256). `UPDATE` copies the files that differ, each as `.NEW`, and reads them back. Only when all of them are right do they take the places of the old ones, which stay as `.OLD`. `OSMASTER.OLD` is always a system that has started: one that is replaced before it ever ran isn't kept (`UPDATE.LOG` on the stick remembers that). See `docs/TURBODOS_ZIG_COMMANDS.md` for the options.

- **If the new system doesn't start:** on another computer, delete `OSMASTER.SYS` and rename `OSMASTER.OLD` to `OSMASTER.SYS`. The same way helps when the power fails in the moment between the two renames.
- The loader for a BIOS, in front of the partition, isn't a file, and stays as it is.
- The checksums find damage, not bad intent: who can write to `A:/STICK` decides what the PCs run.
- With a copy in progress, `STICK` may not fit its list. `UPDATE` then says so and leaves the stick alone. Copy `STICK.LST` last.

A stick that already has a partition with FAT32 (or FAT16, which most UEFI firmware reads too) keeps its files. For a PC with UEFI, copy `OSMASTER.SYS` to its root directory and `zig-out/bin/BOOTX64.EFI` to `EFI/BOOT/`, and that is all. To start from a BIOS it also needs the loader in front of the partition, so a partition table (MBR, not GPT) and a first partition from sector 16 or later, as nearly all have. Two scripts put it there, without changing a file or a partition:

- **Windows:** copy `zig-out/bin/BIOSBOOT.CMD` to the stick and double-click it there. Windows asks for permission, and the script shows the stick and asks before it writes.
- **Linux:** `sudo python3 zig-out/bin/biosboot.py /where/the/stick/is/mounted`.

Both only write to the USB stick that they lie on, or that is named. They refuse other disks, and sticks where the loader has no place. They write the first 440 bytes and sectors 1 to 15, and mark the partition active, which some BIOSes ask for. `tests/run_biosboot.py` tests them.

- **BIOS loader:** `src/platform/pc/stickboot.S` is in the 16 sectors before the first partition. It reads `OSMASTER.SYS` through the BIOS from the active partition, or from the first one with FAT, and starts it the way QEMU's `-kernel` does. It only reads, and only from the stick. The file can have 16 MB. **A loader from before this stops at 512 KB**, with the message that `OSMASTER.SYS` is not a system for it: then renew the loader too.
- **UEFI loader:** `src/platform/pc/uefiboot.zig` reads `OSMASTER.SYS` from the partition that it was started from, and hands over the memory map, the screen's picture memory and the speed of the clock. Such a PC often has none of the old timer and interrupt chips in working order, so the system then uses only the timer of the processor (local APIC) and looks at all devices 1000 times a second. That limits an Ethernet adapter on USB to about that many frames a second.
- **System disk (`SYSDSK`)** `src/kernel/sysdsk.zig`: both loaders hand over the boot sector of the partition that the system came from. The kernel looks for that volume on its own drives, by serial number, place and size, and that drive is the system disk: usually K:. `SVCFN` with drive 0 and `SRHDRV = 0xFF` mean it, and `SERVICE LOG` shows it. Without a stick (QEMU's `-kernel`), or when the stick is in a plug without a driver, it is A:. Two sticks written from the same image can't be told apart, so the first one counts. A stick with a loader from before this, where only `OSMASTER.SYS` is new, works as before with A: as the system disk: renew `BOOTX64.EFI` and the loader in front of the partition too.
- **Screen (`CONVGA`)** `src/drivers/vga_text.zig`: 80 x 24 characters in VGA text mode, with the terminal of the Pano (`vt100.zig`). Line 25 stays empty, because a VT100 has 24 lines and programs such as WordStar rely on that. Started by a UEFI, it draws the characters itself (`src/drivers/framebuffer.zig`), in the middle of the screen and as large as they fit, with the font Spleen (`third_party/spleen`, BSD-2-Clause). The cursor doesn't blink then.
- **Pictures (`CONPIC`)** `src/drivers/conpic.zig`: on a PC that a UEFI has started, programs such as `VIEW` show pictures beside the text, with kitty's graphics protocol: see `docs/TURBODOS_ZIG_PICTURES.md`.
- **Keyboard (`KBDPS2`)** `src/drivers/i8042.zig`: PS/2 and the built-in keyboards of most laptops, US keys. Alt-F1 to Alt-F4 go to sessions 1 to 4, also on a USB keyboard, and Alt-F5 to Alt-F8 to those of a Pano's second core (`docs/TURBODOS_ZIG_SESSIONS.md` 3.5). The mouse is off.
- **USB (`USBXHC`, `USBMGR`)** `src/drivers/xhci.zig`: the USB 3 controllers (xHCI, two at most, as AMD chips have), with keyboards (`KBDUSB`), sticks (`DSKUSB`) and serial adapters (`COMUSB`), also behind hubs. The drivers are the same as on the Pano, see there for sticks. The first FAT volume of the first stick is drive K:, which is the stick that started the PC when it is the only one, and that of a second stick L:. There is no driver for USB 2 controllers (EHCI): on a PC of about 2012, use the blue USB 3 plugs. The PC can start from a stick in another plug, but then it is no drive. If a PC stops while USB starts, `zig build stick -Dgen=sys/PCSLV.GEN -Dtrace_usb=true` makes a system that names each step, and counts ticks and interrupts in the top right corner.
- **Network (`CKTE1K`)** `src/drivers/intel_eth.zig`: Intel 82579LM, 82579V and 82574L. The PC names its card at the start, or the Ethernet chips it has when it knows none of them. tdfsd has to be on the same Ethernet segment (`ether = INTERFACE` in its configuration).
- **Drivers in files (`LODDRV`)** `src/kernel/drvmgr.zig`: when no driver in the system knows the Ethernet chip, one is loaded from the directory `DRIVERS` on the stick. Such a file works with every later kernel. `zig build drivers` makes them: `CKTASX.DRV` for USB adapters with ASIX's AX88179, `CKTRTL.DRV` for Realtek's 10ec:8136 (RTL8101E to 8107E), and `CKTE1K.DRV` for a system without `CKTE1K`. A line in the services file can turn one off or give it another directory or a fixed device. See `docs/TURBODOS_ZIG_DRIVERS.md`.
- **Ethernet on USB (`CKTUSB`)** `src/drivers/usb_eth.zig`: for a PC without an Ethernet chip that `CKTE1K` knows. It drives adapters that have the common CDC-ECM protocol, also when that isn't their first configuration. Realtek's RTL8157 (0bda:8157) works. From what others report the RTL8153 and 8156 and ASIX's AX88179A should too. The older AX88179 hasn't this protocol and needs `CKTASX.DRV` on the stick, which has only been tried with a simulated chip. The PC names the adapter when it finds it, and says so when it can't use it. One adapter, which can also be plugged in later.
- **COM1 (`CONUART`)** has the same console when the PC has a COM1.
- There is no driver for the internal disk, so nothing on it can change.
- `SHUTDOWN` stops the system, but doesn't switch a real PC off.

Tried on a ThinkPad T430s (BIOS, screen, keyboard, 82579LM, the FAT stick and reading it as drive K:), on an HP EliteBook 845 G7 (UEFI, AMD chip with two xHCI, screen, keyboard, Ethernet on USB with an RTL8157, a stick formatted by Windows as drive K:) and in QEMU (82574L, two kinds of xHCI). USB keyboards, serial adapters, hubs and writing to a stick haven't been tried on a real PC yet.

### `.386` programs (`LOD386`)

With `LOD386` in the `.GEN` file, as in `sys/X64SLV.GEN`, the x64 kernel also runs the 32-bit `.386` programs of TurboDOS 86 PC SMP, unchanged. They are described in `pcsmp/PROGRAMMERS_GUIDE_386.md` of TurboDOS86. The CPU runs them in its 32-bit compatibility mode, with 2 MB each and the same `INT 0x30` calls (function in `EAX`, argument in `EDX`). A command without a file type runs the `.X64` program when there is one, otherwise the `.386`.

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_386.py    # T386_DIR=... also runs STRES386, FPU386 and TLINK86
```

What differs from TurboDOS 86:

- `.386` programs get no network interface (functions 242-244; programs for this kernel do, see "TCP/IP") and no console of another processor (245-247) yet. Programs get the answer for a machine that has none, so those that need one, such as `TCPIP.386`, have nothing to work with.
- 16-bit `.CMD` programs run in another way, see below: a 64-bit kernel has no virtual 8086 mode.

## Pano Logic G1 (`PLAT_PANO_G1`)

```sh
.tools/zig build -Dgen=sys/PANOG1.GEN       # tdos-pano-g1.elf
```

RV32 on a VexRiscv core in the FPGA of a Pano Logic G1 with 32 MB of RAM. Timer, screen, USB host controller, console registers and Ethernet (`CKTPAN`, `src/drivers/pano_eth.zig`) are at fixed addresses, so there is no device tree, SBI firmware or PLIC. The FPGA design, its register description and a simulator that runs this kernel are in a separate private repository. On a Pano it runs with its screen, USB keyboard and Ethernet. The console is on the screen (`CONVGA`, `src/drivers/pano_vga.zig`): 80 x 29 characters of code page 437, driven by a VT100 with ANSI colours (`src/drivers/vt100.zig`), and a last line that names the sessions with their keys, as the console of TurboDOS 86 PC SMP does. Programs that were set up for 30 lines need 29 now. A USB keyboard (`KBDUSB`, `src/drivers/usb_kbd.zig`, `hid_keys.zig`) types on it, also behind hubs, with US keys and VT100 codes; it can be unplugged and plugged in again. USB has three layers: the host controller (`USBISP`, `src/drivers/isp1760.zig`, on a PC `USBXHC`), the bus that finds the devices (`USBMGR`, `src/drivers/usb_bus.zig`), and a class driver for each kind of device: `KBDUSB` for a keyboard, `DSKUSB` (`src/drivers/usb_msc.zig`) for USB sticks and disks with 512-byte sectors, and `COMUSB` (`src/drivers/usb_serial.zig`) for serial adapters, see "Comm Channels". The first FAT volume of the first stick is drive K:, that of a second one L: (`sys/PANOG1.PAR`). USB finds a stick some seconds after the start; a program that needs it earlier waits, at most 10 seconds after the stick was found or the system started. Take a stick out only when no file on it is open for writing: what isn't written yet is lost, and files that are open return errors until they are closed. The next stick in the same place is read afresh. `FORMAT` and `TDFDISK` stop with a disk error if the stick is changed while they run. The same console is on 16550 registers (`CONUART`), which JTAG reads and types on. The core has no floating point: a program that uses `float` or `double`, such as `STRESRV`, ends with a fault.

The FPGA gets its design from a flash chip at power-on. `FLSPAN` (`src/drivers/pano_flash.zig`) is the driver for it, and the command `FPGAUPD` writes a new design from the server or from a stick:

```text
0A}FPGAUPD
Reading the file ...
In the flash: 1.0
New:          1.1
Ok to update the FPGA (y/n)? Y
Don't switch off: writing ............
```

The FPGA's design can have a second core (`CPUPAN`, `src/drivers/pano_cpu2.zig`). It works like a slave processor: it has the upper 16 MB of the memory and a network address of its own, and gets its system `OSSLAVEI.SYS` from the server, `sys/PANOC2.GEN`. The first core then has the other 16 MB. Two programs can run at the same time; one program doesn't get faster.

```sh
.tools/zig build -Dgen=sys/PANOC2.GEN -p zig-out/second
```

Alt-F5, or the command `CPU2`, starts the second core and shows its console. Its sessions 1 to 4 each have a screen on the first core (`CONCPU`, `src/drivers/pano_far.zig`; `src/kernel/cpucon.zig` on the first): Alt-F5 to Alt-F8 lead there and Alt-F1 to Alt-F4 back to the first core's sessions, while everything goes on. The last line of the screen shows both cores:

```text
 TurboDOS  CPU 1  F1  F2   CPU 2  F5  F6*                      CPU 1, Session 2
```

The one you are in is highlighted, `*` marks new output, and `off` a core that is stopped. On a console without Alt keys (JTAG) Ctrl-] `D` goes back. Both systems must come from a version with `CONCPU`: an older `OSSLAVEI.SYS` has all its sessions on one screen. Shut the second one down first: `SHUTDOWN` on the first core stops it at once. With an older design there is no second core, and the system has all 32 MB.

`zig build pano-setup` makes `pano-setup.bin` (`src/pano_setup.zig`), which lies in the same flash: the setup screen that chooses whether the Pano starts from the network or from a USB stick (`OSMASTER.SYS`), once or as the default. A touch of the Pano's button during the start opens it. It uses the USB drivers of the kernel, and runs before there is one.

`sys/PANOSGL.GEN` is the system for that stick: `STDSINGL` in place of `STDSLAVE`, a single-user system without a network. Drive A is the first stick and B the second, and the commands come from drive A. There is no clock chip and no server to ask, so the time starts at 1 January 1980 until `DATE` sets it.

```sh
.tools/zig build -Dgen=sys/PANOSGL.GEN -p zig-out/single
```

`STDSINGL` needs `VFS_FAT32` with `DSKUSB` or `DISK_VIRTIO`, and in the `.PAR` file `NMBCKT = 0` and local drives only. What needs a server, such as the queues or the channels with 0x80 added, gives the error for a device that isn't there. Unlike the original it has the dispatcher `DSPCHR`, which the drivers and sessions use, and not `DSPSGL`. Any platform can have it: `python3 tests/run_single.py` starts it in QEMU without a tdfsd.

An update counts from the next time that the Pano is switched off and on. If the power fails while it writes, the Pano may not start any more, and only JTAG helps. `src/kernel/flsmgr.zig` writes the whole image in one call (T-41 `"FLASHIO "`, base 80), which neither ^C nor the attention key nor `SHUTDOWN` interrupts. The FPGA itself refuses to change the block with the MAC address. A Pano with an older design in its FPGA has no flash port; everything else runs there as before.

## Program memory (`TPAMB`)

`TPAMB` in the `.PAR` file is the most memory in MB that one program may have. It takes nothing by itself: a program gets a page of real memory when it first touches it, and all of it comes back when the program ends. So it can be larger than the memory of the machine, and a small program stays small.

| CPU | `TPAMB` at most | In `sys/` |
|---|---|---|
| RV64 | 2044 (programs are below the RAM, which starts at 2 GB) | 1024 |
| RV32 | 188 | 64 |
| x86-64 | 65535 | 1024 |

When the machine has no more memory, the program that asks for it is ended with `Not enough memory`. The other sessions and services go on, and the system keeps 1 MB for itself. The stack is at the end of the program's memory, the heap (`tpaHeapSlice()`, `malloc`) grows below it. `.bss` and the heap start as zeros. A program that clears or fills all its free memory takes all of it, so don't.

`.386` programs always have 2 MB. `MEM=` in `SERVICES.SYS` sets another limit for one service.

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_memory.py    # needs about 10 GB of free memory for all three CPUs
```

## 16-bit `.CMD` programs (`EMU86`)

With `EMU86` in the `.GEN` file, as in all of `sys/`, the kernel also runs 16-bit TurboDOS 8086 and CP/M-86 `.CMD` programs, unchanged, on x64, RV64 and RV32. A command without a file type runs the native program when there is one, then the `.386` (x64), then the `.CMD`; `DIR.CMD` picks the old one.

The 8086 is in a user program, `EMU86.X64` (`.R64`, `.R32`), which has to be on the current or the search drive, marked Global. It is built in the repository [emu2-cpm86-TurboDOS](https://github.com/TurboDOS/emu2-cpm86-TurboDOS), whose `emu86/README.md` says what works and what doesn't: no printing, log-on, queues or comm channels yet, no programs that use the hardware of a PC, no DOS `.EXE` files. The kernel only starts it with the name of the `.CMD` file, and answers functions 31 and 262 for it (`src/kernel/emu86.zig`). No part of the emulator is in this repository.

```sh
make -C /path/to/emu2-cpm86-TurboDOS emu86
EMU86_DIR=/path/to/emu2-cpm86-TurboDOS/emu86/build TDFSD_BIN=/path/to/tdfsd python3 tests/run_cmd.py x64
```

The test needs `nasm`. `CMD_DIR=...` also runs TASM and TLINK of TurboDOS 86 and compares what they write.

## Local FAT Drives (`VFS_FAT32`)

Adding `DISK_VIRTIO` (or `DSKUSB` for USB sticks, see above) and `VFS_FAT32` to a `.GEN` file enables read-write FAT12/16/32 support on VirtIO block devices (with read-only enforcement on hardware `readonly=on` disks and software `SET d: ;+R` drives), along with `TDFDISK` (Microsoft-compliant MBR partitioning), `FORMAT` (strict FAT12/16/32 formatting; `;S` selects superfloppy mode rather than classic UG5 floppy single density), `VERIFY` (local surface scan with Microsoft FAT `BAD` cluster marking in all FAT copies + FSInfo sync), `CHANGE` (`T-25`/`T-26` drive flush/release for media swaps), and `FIXDIR`/`FIXMAP` (`T-42`/`T-11`, blocked on non-CP/M drives) backed by IPG5 syscalls `250..253` and privileged local `T-41 "DISKIO  "` (base `48`, used instead of `T-22` because `T-22` is drive-letter-scoped and uses a 16-bit 8086 `segment:offset` packet rather than whole-disk LBA access with a `usize` pointer):

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_fat_ro.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_fat_rw.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_files.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_server_files.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_fdisk_format.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_disk_maint.py
```

- Partitioning: `TDFDISK` and `VFS_FAT32` follow Microsoft MBR rules (1 MiB / 2048-sector alignment on disks `>= 4 MiB`, 63-sector track alignment on `< 4 MiB`, 255×63 CHS with `FE FF FF` saturation, at most one active partition, strict non-overlap/32-bit LBA bounds) and unpartitioned superfloppy volumes; GPT protective disks (`0xEE`) are detected and refused without modification.
- Long names: programs read and write files and directories by path with functions 256 to 261, on FAT drives, see `docs/TURBODOS_ZIG_FILES.md`. The commands show and take long names there, and `DIR` has one line per file. A command line can have 1,023 characters, and names with spaces go between quotes.
- Volume classification follows the Microsoft FAT specification strictly (`< 4085` clusters = FAT12, `< 65525` = FAT16, `>= 65525` = FAT32), so non-standard small images forced to FAT32 with fewer than 65525 clusters are refused.

## Comm Channels (`COMUART`, `COMUSB`)

Programs use serial ports through T-functions 34 to 40 (8086 Programmer's Guide, section 5): function 248, as in the 32-bit Programmer's Guide, or `comm` in `libtdos`. The ports are those of `COMUART`, for chips of the 16450 family on the board or on PCI cards, and of `COMUSB`, for USB adapters: 0 is the first one that was found and 1 the second, unless `USBCOM` in the `.PAR` file says where each of them is plugged in (see below). `COMAST` in the `.PAR` file says which port is which channel. A channel with 0x80 added is one of the server. On a system without these modules only the server's can be used. 16-bit `.CMD` programs don't reach the channels yet: `EMU86` answers them itself that there are none.

The service `SERIALD` gives channels sessions, which begin with `LOGON`. See `docs/TURBODOS_ZIG_SERIAL.md`, also for `COMAST` and the chips.

`MEX` is the Modem Executive for those channels: terminal mode, Hayes dialling, XMODEM, YMODEM, ZMODEM, Kermit, CIS, a phone library and READ files. `CALL` to an address is TCP, and port 23 is Telnet. The user's manual is `docs/TURBODOS_ZIG_MEX.md`.

`RZ`, `SZ`, `RX`, `SX`, `RB` and `SB` send and receive files on the session console, as the programs of GNU lrzsz do. The user's manual is `docs/TURBODOS_ZIG_LRZSZ.md`.

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_serial.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_mex.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_lrzsz.py
```

USB adapters:

| Adapter | Rates (T-37) | CTS handshake |
|---|---|---|
| CDC-ACM (modems, many microcontroller boards, WCH CH342, CH343, CH344, CH9101 to CH9104) | what the device takes | no; CTS always reads as on |
| FTDI FT232, FT2232, FT4232H, FT230X | 300 to 115200 | yes |
| Silicon Labs CP210x | what the chip takes | yes |
| WCH CH340, CH341 | all | no |
| Prolific PL2303 | 150 to 115200, not 2000; the types with a G (GC, GB, GT, GL, GE, GS) all | yes |

A line has 8 data bits, no parity and 1 stop bit, and 9600 baud, RTS and DTR on until a program changes them. The rate codes are those of the Programmer's Guide, except for the first three, which are faster rates here: 0 is 38400 (was 50), 1 is 57600 (was 75) and 2 is 115200 (was 110). The three slow rates are not available, and a program that asks for one of them gets the fast one. A channel of the server goes by the server's own table. If an adapter can't do a rate or the handshake, T-38 shows what is in force. The first port of an adapter with several is used. A change of the rate, RTS or DTR waits until the characters before it are on the line; as most chips don't tell, that is reckoned from the rate. Rate, handshake and signals stay when an adapter is unplugged, and the next one on the channel gets them. A program that waits for input (T-35) then gets 0. Attention detection (bit 7 of the rate) is only kept.

Two adapters can change channels at the next start, when one of them is missing or slow. `USBCOM = 0x11,0x12` prevents that: port 0 of `COMUSB` is always the adapter in the first place, and port 1 the one in the second. A place has a hexadecimal digit for the port of each hub on the way. On a Pano the first is always 1 (the hub in the USB chip) and the second is the port of the Pano's own hub, 1 to 3; an adapter in port 4 of a hub that is plugged in there has 0x114. On a PC the first is the port of the USB 3 controller, which can have two digits: 0x02, or 0x123 for port 3 of a hub in port 18. With 0 for a port, it takes an adapter from any place that isn't in the list. An adapter in another place gets no port when both are given. An adapter is known by its place, because many have no serial number.

## Services (`SVCMGR` / `SERVICE`)

With `SVCFN = 0,"SERVICES","SYS"` in the `.PAR` file, the system starts the programs that `SERVICES.SYS` names, starts them again when they end, and stops them before a shutdown. Esc during the start skips them. `SERVICE` lists them, `SERVICE START|STOP|RESTART name` controls one, and `SERVICE LOG {name}` shows what it wrote. See `docs/TURBODOS_ZIG_SERVICES.md`.

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_services.py
```

## Logging on (`LOGON` / `LOGOFF`)

With `AUTUSR = 0xFF` in the `.PAR` file, `LOGON` asks for a user id and a password from `USERID.SYS` before anybody can use the machine. Users without privileges stay in their own library. See `docs/TURBODOS_ZIG_LOGON.md`.

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_logon.py
```

## Drives of a session

Each session has its own drives, allowed user areas and search drive, which a program can change while the system runs (T-41 module `DRVTBL`). See `docs/TURBODOS_ZIG_DRIVES.md`.

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_drives.py
```

## When the server stops answering

A program that uses a server drive while the server doesn't answer gets TurboDOS's question for a drive that isn't ready:

    Not Ready Error, Drive A (node 0x0101) [Retry, Abort]

`R` tries again. When the server is back, the command goes on where it stopped, in the directory it was in, also if `tdfsd` was started again. `A` ends the program. A session that nobody looks at takes `A` by itself, as with other disk errors. If the directory no longer exists, or the files being listed have changed meanwhile, the command can't go on and ends.

The original `NETREQ.A` returns `AL = 0xFF` instead, which `DIR` and `COPY *.*` take for "no more files": they leave files out without an error.

```bash
TDFSD_BIN=/path/to/tdfsd python3 tests/run_server_gone.py
```

## Automatic loading (`COLDSTRT.AUT` / `WARMSTRT.AUT` / `AUTOLOAD`)

The commands in `COLDSTRT.AUT` run once when the machine has started, and those in `WARMSTRT.AUT` each time a session would ask for a command. `AUTOLOAD` writes such files. See `docs/TURBODOS_ZIG_AUTOLOAD.md`.

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_autoload.py
```

## TCP/IP (`NETFRM` / `TCPIP`)

`TCPIP` runs as a service and gives the machine an IPv4 address on the card that it uses for tdfsd. It answers ping, and other programs have TCP connections through it; `ECHOD` is an example. `TELNETD` is a Telnet server whose sessions begin with `LOGON`: see `docs/TURBODOS_ZIG_TELNET.md`. The SSH server `SSHD` is in TurboDOS86 (`tools/sshd`). TCP/IP is a program outside the kernel, with zmoltcp (`third_party/zmoltcp`); the kernel module `NETFRM` hands it the frames, and `SOCMGR` connects it with the other programs. See `docs/TURBODOS_ZIG_TCPIP.md`.

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_tcpip.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_sockets.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_telnet.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_random.py
```

## A console for Linux terminals through tdfsd (`USRSUP` / `ATTACHD`)

`ATTACHD` runs as a service and is the module `ATTACH` for `tdattach`, the client in the tdfsd repository. Each `tdattach` gets a session that begins with `LOGON`. It needs no TCP/IP. See `docs/TURBODOS_ZIG_ATTACH.md`.

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_attach.py
```

## 8-Bit Console Passthrough & Concurrent Multi-Sessions (`SETATTN` / `SESSION`)

Programs can switch a session into 8-bit clean passthrough (`atn_enable = false, raw_8bit = true`) through local `T-41 "CONCTL  "` (using `C-3`/`C-4` for raw `0x00..0xFF` RX/TX while leaving `C-2` unchanged, with automatic restore on program exit, fault, or abort), or operators can toggle session mode manually with `SETATTN [ON | OFF | RAW | 0xXX]`. Multiple concurrent user sessions (up to 4) run with isolated `SessionCtx` state, per-process MMU/FP/SSE/stack switching, PTY buffering with runtime UART focus switching, and isolated remote (`tdfsd`) and local (`VFS_FAT32`) open files and `C-42` record locks, controlled via `SESSION [LIST | NEW [SWITCH | ;S] | SWITCH <id> | END <id>]` (`T-41 "SESCTL  "`).

With the module `PTYMGR`, a program can start up to eight more sessions and be their screen and keyboard, as a Telnet server is: see `docs/TURBODOS_ZIG_TERMINALS.md`.

`VIEW` shows a PNG picture on the screen of a PC that a UEFI has started, and in a terminal that knows kitty's graphics protocol, such as kitty or Ghostty, over Telnet or a serial line: see `docs/TURBODOS_ZIG_COMMANDS.md`.

With the module `CONRDR`, `DIR > LIST.TXT` writes the output of any program to a file, `>>` adds to it, `<` takes the input from a file, and `DIR | more` gives the output to another program (`more`, `cat`, `grep`, `sort`): see `docs/TURBODOS_ZIG_REDIRECTION.md`.

With the module `RNDMGR`, programs get random numbers for keys: see `docs/TURBODOS_ZIG_RANDOM.md`.

After the attention character (Ctrl-S), a digit goes to that session and `L` lists the sessions, also while a program runs: see "Attention Keys for Sessions" in `docs/TURBODOS_ZIG_SESSIONS.md`.

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_raw8.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_sessions.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_terminals.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_view.py
```
