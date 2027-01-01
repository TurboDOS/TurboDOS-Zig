#!/usr/bin/env python3
"""Drivers in files (LODDRV) on a PC in QEMU: docs/TURBODOS_ZIG_DRIVERS.md.

    tests/run_drivers.py [CHECK ...]

The system is sys/PCSLV.GEN without CKTE1K. So the network card has no driver until
CKTE1K.DRV is loaded from the stick, and there is a prompt only if that works.

bios uefi   CKTE1K.DRV in DRIVERS: network, a large file, shutdown.
first       the same with the drivers as they were when the interfaces 1.0 and 1.1 were
            fixed. They are built from those commits, so this needs the history of the
            repository.
beside      files that can't be used beside one that can: each is reported. And a
            driver for the card's class doesn't go before the one for this card.
services    DRIVERS = in the services file.
pardir      DRVDIR in the .PAR file, and DRIVERS = with a drive of the server.
none        without the directory, without a driver for the card, with DRIVERS = OFF,
            and after Esc.
crash       a driver with a fault is named before the system stops.
usb         CKTASX.DRV for a simulated ASIX adapter (tests/ax88179.py), the older chip on
            USB 3 and the newer one on USB 2 with a UEFI: network, a large file, errors on the bus.
replug      the adapter is plugged in late, pulled out, and plugged in again when the
            stick is gone. A driver is found for nothing else.
lines       DRIVER name = in the services file: another directory, a fixed device, OFF and
            SERVICE START.
realtek     CKTRTL.DRV with QEMU's RTL8139C+, which has the rings of the RTL810xE but not all
            of its registers: with a BIOS and with a UEFI.
Needs mtools. Environment: TDFSD_BIN.
"""
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from concurrent.futures import ThreadPoolExecutor

import ax88179
import run_pc

# The commits that fixed the interface for network cards. They never change.
NETWORK_1_0 = "0203884e74244c3e17bb23d42c98ab7ada072530"
NETWORK_1_1 = "6f7600f70f5b08ebcbe7761b1e73d5407c206b29"  # and adapters on USB
BIOS = ["-machine", "pc", "-m", "512", "-device", "qemu-xhci", *run_pc.STICK, "-device", "usb-storage,drive=s,id=stick", *run_pc.NO_COM1]
UEFI = run_pc.MACHINES["uefi"]
os.environ["MTOOLS_SKIP_CHECK"] = "1"


def build(work, name, change_par, steps=("install", "stick")):
    """Returns the folder with the programs, the system and its stick."""
    folder = os.path.join(work, name)
    os.makedirs(folder)
    with open(os.path.join(run_pc.ROOT, "sys", "PCSLV.GEN")) as f:
        gen = re.sub(r"(?m)^CKTE1K.*\n", "", f.read())
    assert "CKTE1K\t" not in gen and "\nLODDRV" in gen
    with open(os.path.join(run_pc.ROOT, "sys", "PCSLV.PAR")) as f:
        par = re.sub(r"(?m)^; (SVCFN = 0,)", r"\1", f.read())
    assert "\nSVCFN = 0" in par
    with open(os.path.join(folder, "DRIVER.GEN"), "w") as f:
        f.write(gen)
    with open(os.path.join(folder, "DRIVER.PAR"), "w") as f:
        f.write(par + change_par)
    subprocess.run([run_pc.ZIG, "build", *steps, f"-Dgen={folder}/DRIVER.GEN", "-p", folder], cwd=run_pc.ROOT, check=True)
    return os.path.join(folder, "bin")


def change(driver, name=None, version=None, minor=None, cpu=None, ids=None, code=None):
    """Another driver file, with the right checksum."""
    d = bytearray(driver)
    header_size, = struct.unpack_from("<H", d, 6)
    id_count, = struct.unpack_from("<H", d, 14)
    if cpu is not None:
        struct.pack_into("<H", d, 8, cpu)
    if minor is not None:
        d[13] = minor
    if name:
        d[16:24] = name.encode().ljust(8)
    if version:
        d[24:32] = version.encode().ljust(8, b"\0")
    if ids:
        for i in range(id_count):
            struct.pack_into("<HHHH", d, 64 + 8 * i, *ids, 0)
    if code:
        entry, = struct.unpack_from("<I", d, 52)
        d[header_size + entry:header_size + entry + len(code)] = code
    d[32:36] = bytes(4)
    struct.pack_into("<I", d, 32, zlib.crc32(d))
    return bytes(d)


class Checks:
    def __init__(self, tmp):
        self.tmp = tmp
        self.bin = build(tmp, "system", "")
        with open(os.path.join(self.bin, "CKTE1K.DRV"), "rb") as f:
            self.driver = f.read()

    def start(self, label, files, machine=BIOS, system=None):
        """A PC with these files on its stick."""
        system = system or self.bin
        work = os.path.join(self.tmp, label)
        os.makedirs(work)
        image = os.path.join(work, "image")
        shutil.copy(os.path.join(system, "tdos-pc.img"), image)
        with open(image, "rb") as f:
            f.seek(0x1BE + 8)
            part = f"{image}@@{int.from_bytes(f.read(4), 'little') * 512}"
        folders = set()
        for path, data in files.items():
            folder = os.path.dirname(path)
            if folder and folder not in folders:
                folders.add(folder)
                subprocess.run(["mmd", "-i", part, f"::{folder}"], check=True)
            subprocess.run(["mcopy", "-i", part, "-", f"::{path}"], input=data, check=True)
        run_pc.MACHINES[label] = list(machine)
        return run_pc.Machine(label, work, image, os.path.join(system, "tdos-x64.elf"))

    def works(self, label, files, *expected, machine=BIOS, system=None, driver="CKTE1K 1.0", card="Intel 82574L"):
        m = self.start(label, files, machine, system)
        try:
            m.wait("0A}", 60)
            lines = m.screen()
            text = f"{driver}: {card}, address 52:54:00:00:15:02, IRQ"
            assert any(l.startswith(text) for l in lines), lines
            data = bytes(i * 7 & 0xFF for i in range(300_000))
            with open(os.path.join(m.drive, "BIG.DAT"), "wb") as f:
                f.write(data)
            m.run("copy big.dat new.dat", 60)
            with open(os.path.join(m.drive, "NEW.DAT"), "rb") as f:
                assert f.read(len(data)) == data, "the copy differs"
            for command, wanted in expected:
                lines = m.run(command)
                assert any(re.search(wanted, l) for l in lines), (command, wanted, lines)
            m.type("shutdown\n")
            m.qemu.wait(timeout=20)
        finally:
            m.close()

    def fails(self, label, files, *texts, system=None, key=None):
        """There is no network then, so no prompt either."""
        m = self.start(label, files, system=system)
        try:
            end = time.monotonic() + 20
            while key and time.monotonic() < end and not any("Esc was" in l for l in m.screen()):
                m.command("send-key", keys=[{"type": "qcode", "data": key}])
                time.sleep(0.1)
            for text in texts:
                m.wait(text)
            assert not any("0A}" in l for l in m.screen())
        finally:
            m.close()

    def bios(self, name):
        self.works(name, {"DRIVERS/CKTE1K.DRV": self.driver}, ("service", r"^CKTE1K +1\.0 +running +8086:10d3 Intel 82574L"),
                   ("service log", r"CKTE1K 1\.0: Intel 82574L"))
        return "driver from the stick, network, COPY 300 KB, SERVICE, shutdown"

    def uefi(self, name):
        self.works(name, {"DRIVERS/CKTE1K.DRV": self.driver}, ("service", r"^CKTE1K +1\.0 +running"), machine=UEFI)
        return "the same, started by a UEFI"

    def old_driver(self, commit, file):
        source = os.path.join(self.tmp, f"source-{commit[:7]}")
        os.makedirs(source)
        # A clone without the history doesn't have it: git fetch --unshallow.
        tar = subprocess.run(["git", "archive", commit], cwd=run_pc.ROOT, check=True, capture_output=True).stdout
        subprocess.run(["tar", "-x", "-C", source], input=tar, check=True)
        out = os.path.join(source, "out")
        subprocess.run([run_pc.ZIG, "build", "drivers", "-Dgen=sys/PCSLV.GEN", "-p", out], cwd=source, check=True)
        with open(os.path.join(out, "bin", file), "rb") as f:
            return f.read()

    def first(self, name):
        self.works(name, {"DRIVERS/CKTE1K.DRV": self.old_driver(NETWORK_1_0, "CKTE1K.DRV")})
        chip, m = self.asix(f"{name}-usb", {}, self.old_driver(NETWORK_1_1, "CKTASX.DRV"))
        try:
            m.wait("0A}", 60)
            m.run("ver")
            assert any("CKTASX 1.0: ASIX AX88179" in l for l in m.screen()) and not chip.faults, (m.screen(), chip.faults)
        finally:
            m.close()
        return "drivers from the time when the interfaces 1.0 and 1.1 were fixed"

    def beside(self, name):
        d = self.driver
        cut = d[:len(d) // 2]
        damaged = bytearray(d)
        damaged[5000] ^= 1
        other_class = change(d, "ACLASS", version="9.9", ids=(2, 0x0200, 0))
        self.works(name, {
            "DRIVERS/ACLASS.DRV": other_class,
            "DRIVERS/BCUT.DRV": cut,
            "DRIVERS/BDAMAGED.DRV": bytes(damaged),
            "DRIVERS/BNEWER.DRV": change(d, "BNEWER", minor=99),
            "DRIVERS/BOTHER.DRV": change(d, "BOTHER", cpu=243),
            "DRIVERS/BTEXT.DRV": b"This is a text.\r\n",
            "DRIVERS/BEMPTY.DRV": b"",
            "DRIVERS/CKTE1K.DRV": d,
            "DRIVERS/README.TXT": b"Not looked at.\r\n",
        }, ("service", r"^ACLASS +9\.9 +not needed"), ("service", r"^BCUT +1\.0 +failed.* not complete"),
           ("service", r"^BDAMAGED +1\.0 +failed.* damaged"), ("service", r"^BNEWER +1\.0 +failed.* newer system"),
           ("service", r"^BOTHER +failed.* another CPU"), ("service", r"^BTEXT +failed.* not a driver"),
           ("service", r"^BEMPTY +failed.* not a driver"), ("service", r"^CKTE1K +1\.0 +running"))
        self.works(f"{name}-class", {"DRIVERS/ACLASS.DRV": other_class}, driver="ACLASS 9.9")
        return "cut off, damaged, too new, for another CPU, no driver at all; device before class"

    def services(self, name):
        self.works(name, {"SERVICES.SYS": b"; a test\r\nDRIVERS = K:/TEST/NEW ; not DRIVERS\r\nONE, , VER\r\n",
                          "TEST/X.TXT": b"x", "TEST/NEW/CKTE1K.DRV": change(self.driver, version="1.1"),
                          "DRIVERS/CKTE1K.DRV": self.driver}, ("service", r"^ONE +ended"), driver="CKTE1K 1.1")
        return "DRIVERS = in the services file"

    def pardir(self, name):
        system = build(self.tmp, "par", 'DRVDIR = 11,"OTHER"\n')
        files = {"OTHER/CKTE1K.DRV": change(self.driver, version="1.2"), "DRIVERS/CKTE1K.DRV": self.driver}
        self.works(name, files, system=system, driver="CKTE1K 1.2")
        self.works(f"{name}-net", {**files, "SERVICES.SYS": b"DRIVERS = B:/DRIVERS\r\n"},
                   ("service log", "B: is a drive of the server"), system=system, driver="CKTE1K 1.2")
        return "DRVDIR in the .PAR file, a drive of the server is no place"

    def none(self, name):
        nothing = "No driver for the Ethernet card 8086:10d3"
        self.fails(name, {}, "there is no directory K:/DRIVERS", nothing)
        self.fails(f"{name}-fits", {"DRIVERS/OTHER.DRV": change(self.driver, ids=(1, 0x8086, 0x1502))}, nothing)
        self.fails(f"{name}-off", {"SERVICES.SYS": b"DRIVERS=OFF\r\n", "DRIVERS/CKTE1K.DRV": self.driver}, nothing)
        self.fails(f"{name}-esc", {"DRIVERS/CKTE1K.DRV": self.driver}, "Esc was pressed: no drivers", key="esc")
        return "no directory, no driver that fits, OFF, Esc"

    def asix(self, label, files, driver=None, machine=BIOS, **options):
        """A PC without a network card, but with the adapter."""
        folder = os.path.join(self.tmp, f"{label}-chip")
        os.makedirs(folder)
        chip, args = ax88179.add(folder, **options)
        chip.target = ax88179.target_from(os.path.join(self.tmp, label, "conf"))
        with open(os.path.join(self.bin, "CKTASX.DRV"), "rb") as f:
            files = {**files, "DRIVERS/CKTASX.DRV": driver or f.read()}
        return chip, self.start(label, files, [*machine, *args])

    def retry(self, m, command, wanted, prompt="0A}"):
        """Until the network is there again."""
        for _ in range(20):
            m.type(command + "\n")
            time.sleep(1)
            lines = [l for l in m.screen() if l]
            at = max((i for i, l in enumerate(lines) if l == prompt + command), default=len(lines))
            if any(re.search(wanted, l) for l in lines[at + 1:]):
                return lines
        raise AssertionError(lines)

    def usb(self, name):
        for label, model, options in ((name, "AX88179", {}), (f"{name}-new", "AX88179A", {"newer": True, "speed": ax88179.HIGH, "machine": UEFI})):
            chip, m = self.asix(label, {}, **options)
            try:
                m.wait("0A}", 60)
                text = f"CKTASX 1.0: ASIX {model}, address 00:0e:c6:a8:17:90, on USB, link up"
                assert text in m.screen(), m.screen()
                data = bytes(i * 7 & 0xFF for i in range(300_000))
                with open(os.path.join(m.drive, "BIG.DAT"), "wb") as f:
                    f.write(data)
                for _ in range(2):
                    m.run("copy big.dat new.dat;n", 60)
                    with open(os.path.join(m.drive, "NEW.DAT"), "rb") as f:
                        assert f.read(len(data)) == data, "the copy differs"
                    # The second time with an error on each pipe.
                    chip.stall_in = chip.stall_out = 1
                assert not chip.stall_in and not chip.stall_out or m.run("dir s*.*")
                lines = m.run("service")
                assert any(re.search(r"^CKTASX +1\.0 +running +0b95:1790 ASIX AX88179", l) for l in lines), lines
                m.type("shutdown\n")
                m.qemu.wait(timeout=20)
                assert not chip.faults, chip.faults
            finally:
                m.close()
        return "AX88179 on USB 3, AX88179A on USB 2 with a UEFI, COPY 300 KB, errors on the bus, shutdown"

    def replug(self, name):
        chip, m = self.asix(name, {}, plugged=False)
        try:
            # Nothing about a cable while there is no card, for longer than the 5 seconds.
            m.wait(".tdos_par")
            time.sleep(7)
            chip.plug()
            m.wait("link up", 60)
            assert not any("cable" in l for l in m.screen()), m.screen()
            m.wait("0A}", 60)
            chip.unplug()
            time.sleep(1)
            m.command("device_del", id="stick")
            time.sleep(1)
            chip.plug()
            self.retry(m, "ver", "TurboDOS")
            lines = m.run("service log")
            assert any("driver CKTASX: its device has been pulled out" in l for l in lines), lines
            assert sum("CKTASX 1.0: ASIX AX88179" in l for l in lines[lines.index("0A}service log"):]) == 2, lines
            assert not chip.faults, chip.faults
        finally:
            m.close()
        # Not in the directory, and a device that is no network card.
        m = self.start(f"{name}-none", {"DRIVERS/CKTE1K.DRV": self.driver},
                       [*BIOS, "-device", "usb-tablet", *ax88179.add(self.tmp)[1]])
        try:
            m.wait("No driver for the USB Ethernet adapter 0b95:1790")
            time.sleep(1)
            assert not any("USB device" in l for l in m.screen()), m.screen()
        finally:
            m.close()
        return "plugged in late, pulled out, and in again without the stick; no driver for it"

    def lines(self, name):
        services = (b"DRIVER CKTE1K = K:/TEST 8086:10D3\r\nDRIVER AOTHER = 8086:1502\r\nDRIVER BBAD = NOTHING=\r\n"
                    b"DRIVER AGONE = K:/TEST\r\n")
        self.works(name, {"SERVICES.SYS": services, "TEST/CKTE1K.DRV": change(self.driver, version="1.3"),
                          "DRIVERS/CKTE1K.DRV": self.driver, "DRIVERS/AOTHER.DRV": change(self.driver, "AOTHER")},
                   ("service", r"^AOTHER +1\.0 +not needed"), ("service", r"^AGONE +failed +the file is not there"),
                   ("service log", "line 3 skipped: DRIVER name = needs"), driver="CKTE1K 1.3")
        # Forced on a card that its file doesn't name.
        self.works(f"{name}-force", {"SERVICES.SYS": b"DRIVER CKTE1K = 8086:10D3\r\n",
                                     "DRIVERS/CKTE1K.DRV": change(self.driver, ids=(1, 0x8086, 0x9999))})
        self.fails(f"{name}-off", {"SERVICES.SYS": b"DRIVER CKTE1K = OFF\r\n", "DRIVERS/CKTE1K.DRV": self.driver},
                   "No driver for the Ethernet card 8086:10d3")
        # The adapter that the kernel knows is pulled out, and the other one plugged in.
        with open(os.path.join(self.bin, "SERVICE.X64"), "rb") as f:
            files = {"SERVICES.SYS": b"DRIVER CKTASX = OFF\r\n", "SERVICE.X64": f.read()}
        chip, m = self.asix(f"{name}-start", files, machine=[*BIOS, *run_pc.USB_NET[:1], run_pc.USB_NET[1] + ",id=net"], plugged=False)
        try:
            m.wait("0A}", 60)
            m.type("k:\n")
            m.wait(lambda l: [x for x in l if x][-1] == "K}")
            m.command("device_del", id="net")
            chip.plug()
            self.retry(m, "service", "^CKTASX +1.0 +off|^CKTASX +off", "K}")
            m.type("service start cktasx\n")
            m.wait("CKTASX: ASIX AX88179")
            m.type("a:\n")
            self.retry(m, "ver", "TurboDOS")
            assert not chip.faults, chip.faults
        finally:
            m.close()
        return "a directory and a device for one driver, OFF, SERVICE START"

    def realtek(self, name):
        with open(os.path.join(self.bin, "CKTRTL.DRV"), "rb") as f:
            files = {"DRIVERS/CKTRTL.DRV": f.read(), "DRIVERS/CKTE1K.DRV": self.driver}
        card = ["-device", "rtl8139,netdev=n0,mac=52:54:00:00:15:02"]
        for label, machine in ((name, BIOS), (f"{name}-uefi", UEFI)):
            self.works(label, files, ("service", r"^CKTRTL +1\.0 +running +10ec:8139 Realtek RTL8139C\+"),
                       machine=[*machine, *card], driver="CKTRTL 1.0", card="Realtek RTL8139C+")
        return "RTL8139C+, BIOS and UEFI, COPY 300 KB, SERVICE, shutdown"

    def crash(self, name):
        undefined = b"\x0f\x0b"
        # What a driver does when a check in it fails: packet->kernel->fatal(text, 4).
        fatal = b"\x48\x8b\x42\x10\x48\x8d\x3d\x08\0\0\0\xbe\x04\0\0\0\xff\x50\x10OUCH"
        for label, code, text in ((name, undefined, "In the driver CKTE1K, at 0x"), (f"{name}-fatal", fatal, "FATAL: driver CKTE1K: OUCH")):
            # The system switches the PC off, and the screen has to stay.
            m = self.start(label, {"DRIVERS/CKTE1K.DRV": change(self.driver, code=code)}, [*BIOS, "-no-shutdown"])
            try:
                m.wait(text)
            finally:
                m.close()
        return "a fault or a failed check in a driver stops the system and names the driver"


NAMES = ["bios", "uefi", "first", "beside", "services", "pardir", "none", "crash", "usb", "replug", "lines", "realtek"]


def main():
    args = sys.argv[1:]
    names = args or NAMES
    if any(n not in NAMES for n in names):
        raise SystemExit(__doc__)
    failed = False
    with tempfile.TemporaryDirectory(prefix="tdos-drv-") as tmp, ThreadPoolExecutor(min(4, os.cpu_count())) as pool:
        checks = Checks(tmp)
        for n, job in [(n, pool.submit(getattr(checks, n), n)) for n in names]:
            try:
                print(f"  [{n}] {job.result()} PASS", flush=True)
            except Exception as e:  # report every check
                failed = True
                print(f"  [{n}] FAILED: {type(e).__name__}: {e}", flush=True)
    if failed:
        raise SystemExit("drivers: some checks FAILED")
    print("=== drivers: all checks passed")


if __name__ == "__main__":
    main()
