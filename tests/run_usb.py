#!/usr/bin/env python3
"""USB on a PC (USBXHC) and the FAT stick that starts it, in QEMU.

    tests/run_usb.py [--no-build] [CHECK ...]       CHECK: drives hs own loader
                                                        sysdsk verify

drives  the image of `zig build stick` starts the PC. Files go to a second stick
        and back, a stick is changed while the system runs, and a keyboard behind
        a hub types.
hs      the same with ports for high speed only.
own     a FAT32 stick that somebody else has formatted gets the loader and
        OSMASTER.SYS, in many pieces. TurboDOS then writes a new OSMASTER.SYS to
        it. A serial adapter sends back what it gets.
loader  what the loader says when there is nothing it can start.
sysdsk  two sticks with a system, started from each of them in both plugs, by a BIOS
        and by a UEFI: services and commands come from the one it was started from.
        Also two equal sticks, and a stick that the system has no driver for.
verify  VERIFY and CHANGE: another stick at the prompt, and one pulled out too early.
Needs mtools, dosfstools and sfdisk. Environment: TDFSD_BIN.
"""
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor

import run_pc

BIN = os.path.join(run_pc.ROOT, "zig-out", "bin")
IMAGE = os.path.join(BIN, "tdos-pc.img")
SYSTEM = os.path.join(BIN, "OSMASTER.SYS")
SECTOR = 512
BIG = bytes(i * 7 + (i >> 8) & 0xFF for i in range(1_500_000))
os.environ["MTOOLS_SKIP_CHECK"] = "1"


def sh(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout


def make_stick(path, megabytes, start, kind):
    """One active partition with a file system, and no loader."""
    with open(path, "wb") as f:
        f.truncate(megabytes << 20)
    subprocess.run(["sfdisk", "-q", path], input=f"start={start},type={kind},bootable\n", text=True, check=True, capture_output=True)
    sectors = (megabytes << 20) // SECTOR - start
    sh("mformat", "-i", f"{path}@@{start * SECTOR}", *(["-F"] if kind == "c" else []), "-T", str(sectors), "::")
    return f"{path}@@{start * SECTOR}"


def add_loader(path):
    """What README.md does with dd: all but the partition table."""
    with open(IMAGE, "rb") as f, open(path, "r+b") as out:
        loader = f.read(16 * SECTOR)
        out.write(loader[:440])
        out.seek(SECTOR)
        out.write(loader[SECTOR:])


def check_fat(path, start, work):
    part = os.path.join(work, "part")
    with open(path, "rb") as f, open(part, "wb") as out:
        f.seek(start * SECTOR)
        shutil.copyfileobj(f, out)
    r = subprocess.run(["fsck.fat", "-n", part], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    return part


def shutdown(m):
    m.type("shutdown\n")
    m.qemu.wait(timeout=20)


def drives(name, work, controller):
    fat = os.path.join(work, "second.img")
    make_stick(fat, 64, 2048, "6")
    third = os.path.join(work, "third.img")
    sh("mcopy", "-i", make_stick(third, 32, 2048, "6"), run_pc.__file__, "::THIRD.TXT")
    run_pc.MACHINES[name] = [
        "-machine", "q35", "-m", "1024", "-device", controller + ",id=x", *run_pc.STICK,
        "-device", "usb-storage,drive=s,bus=x.0,port=1,bootindex=1",
        "-drive", f"if=none,id=f,format=raw,file={fat}", "-device", "usb-storage,drive=f,bus=x.0,port=2,id=second",
        "-device", "usb-hub,bus=x.0,port=3", "-device", "usb-kbd,bus=x.0,port=3.1", *run_pc.NO_COM1]
    m = run_pc.Machine(name, work, IMAGE)
    try:
        with open(os.path.join(m.drive, "BIG.DAT"), "wb") as f:
            f.write(BIG)
        m.wait("0A}", 60)
        time.sleep(3)
        usb = m.monitor("info usb")
        # QEMU gives keys to the USB keyboard once the system has set it up.
        assert "Port 3.1" in usb and "Keyboard" in usb, usb
        m.run("copy big.dat l:", 60)
        m.run("copy l:big.dat l:two.dat", 60)
        m.run("copy l:two.dat a:BACK.DAT", 60)
        with open(os.path.join(m.drive, "BACK.DAT"), "rb") as f:
            assert f.read(len(BIG)) == BIG, "the copy differs"
        m.run("session new")
        m.type("②")
        m.wait(run_pc.front(2))
        m.type("①")
        m.wait(run_pc.front(1))
        m.run("delete l:big.dat")
        m.run("dir k:")
        assert any("OSMASTER.SYS" in l for l in m.screen()), m.screen()
        m.command("device_del", id="second")
        time.sleep(1.5)
        m.type("dir l:\n")
        m.wait("Not Ready Error, Drive L")
        m.type("a")
        m.wait(lambda l: [x for x in l if x][-1].endswith("0A}"))
        m.monitor(f"drive_add 0 if=none,id=t,format=raw,file={third}")
        m.command("device_add", driver="usb-storage", drive="t", bus="x.0", port="4", id="third")
        time.sleep(2.5)
        m.run("dir l:")
        assert any("THIRD.TXT" in l for l in m.screen()), m.screen()
        shutdown(m)
        part = check_fat(fat, 2048, work)
        listing = sh("mdir", "-b", "-i", part, "::")
        assert "TWO.DAT" in listing.upper() and "BIG.DAT" not in listing.upper(), listing
        got = os.path.join(work, "two")
        sh("mcopy", "-i", part, "::TWO.DAT", got)
        with open(got, "rb") as f:
            assert f.read(len(BIG)) == BIG, "the file on the stick differs"
        with open(m.img, "rb") as f:
            assert f.read() == m.before, "the boot stick has changed"
        return "keyboard behind a hub, files to a stick and back, change of a stick"
    finally:
        m.close()


def verify(name, work):
    def stick(file, megabytes, holds):
        path = os.path.join(work, file)
        with open(path, "wb") as f:
            f.truncate(megabytes << 20)
        sh("mkfs.fat", "-F", "16", path)
        sh("mcopy", "-i", path, run_pc.__file__, "::" + holds)
        return path

    # The last quarter of the large one can't be read.
    small, large = stick("small.img", 32, "SMALL.TXT"), stick("large.img", 64, "LARGE.TXT")
    bad = os.path.join(work, "bad.conf")
    with open(bad, "w") as f:
        f.write(f'[inject-error]\nevent = "none"\niotype = "read"\nerrno = "5"\nsector = "{48 << 11}"\n')
    run_pc.MACHINES[name] = [
        "-machine", "q35", "-m", "1024", "-device", "qemu-xhci,id=x", *run_pc.STICK,
        "-device", "usb-storage,drive=s,bus=x.0,port=1,bootindex=1",
        "-drive", f"if=none,id=f,format=raw,file={small}", "-device", "usb-storage,drive=f,bus=x.0,port=2,id=first",
        *run_pc.NO_COM1]
    m = run_pc.Machine(name, work, IMAGE)

    def prompt(lines):
        return [x for x in lines if x][-1].endswith("0A}")

    try:
        m.wait("0A}", 60)
        time.sleep(3)
        m.type("verify l:\n")
        m.wait("begin verifying")
        m.command("device_del", id="first")
        time.sleep(1.5)
        m.monitor(f"drive_add 0 if=none,id=t,format=raw,file=blkdebug:{bad}:{large}")
        m.command("device_add", driver="usb-storage", drive="t", bus="x.0", port="2", id="second")
        time.sleep(2.5)
        m.type("\n")
        m.wait("1 bad block(s) found", 60)
        m.wait("(y/n)?")
        m.type("n\n")
        m.wait(prompt)
        m.type("change l:\n")
        m.wait("change complete")
        m.command("device_del", id="second")
        time.sleep(1.5)
        m.type("\n")
        m.wait(prompt)
        m.type("verify l: ;n\n")
        m.wait("Verify drive not ready")
        return "the stick that is in after the prompt, none"
    finally:
        m.close()


def own(name, work):
    start = 8192
    stick = os.path.join(work, "own.img")
    part = make_stick(stick, 300, start, "c")
    # Holes of one cluster each, so that the system is in pieces.
    small = os.path.join(work, "small")
    os.makedirs(small)
    for i in range(400):
        with open(os.path.join(small, f"S{i:03}"), "wb") as f:
            f.write(bytes(4096))
    sh("mcopy", "-i", part, *[os.path.join(small, f) for f in sorted(os.listdir(small))], "::")
    full = os.path.join(work, "full")
    with open(full, "wb") as f:  # the rest, so that only the holes are free
        f.write(bytes(int(sh("mdir", "-i", part, "::").split("bytes free")[0].split("\n")[-1].replace(" ", ""))))
    sh("mcopy", "-i", part, full, "::FULL")
    sh("mdel", "-i", part, *[f"::S{i:03}" for i in range(0, 400, 2)])
    sh("mcopy", "-i", part, SYSTEM, "::OSMASTER.SYS")
    pieces = sh("mshowfat", "-i", part, "::OSMASTER.SYS").count("<")
    assert pieces > 50, f"only {pieces} pieces"
    sh("mdel", "-i", part, "::FULL")
    add_loader(stick)

    # A serial adapter whose other end sends everything back.
    server = socket.socket(socket.AF_UNIX)
    server.bind(os.path.join(work, "ser"))
    server.listen(1)

    def echo():
        c, _ = server.accept()
        while data := c.recv(4096):
            c.sendall(data)
    threading.Thread(target=echo, daemon=True).start()
    run_pc.MACHINES[name] = [
        "-machine", "pc", "-m", "512", "-device", "qemu-xhci,id=x", *run_pc.STICK,
        "-device", "usb-storage,drive=s,bus=x.0,port=1,bootindex=1", "-chardev", f"socket,id=c,path={work}/ser",
        "-device", "usb-serial,chardev=c,bus=x.0,port=3", *run_pc.NO_COM1]
    m = run_pc.Machine(name, work, stick)
    try:
        shutil.copy(SYSTEM, m.drive)
        m.wait("0A}", 60)
        time.sleep(3)
        m.run("COMTST LOOP 0 1000", 30)
        assert any("ALL 4096 CAME BACK" in l for l in m.screen()), m.screen()
        m.type("copy osmaster.sys k:\n")
        m.wait("(y/n)?")
        m.type("y")
        m.wait("copied to 0K:OSMASTER.SYS")
        time.sleep(1)
        shutdown(m)
        new = check_fat(m.img, start, work)
        got = os.path.join(work, "got")
        sh("mcopy", "-i", new, "::OSMASTER.SYS", got)
        with open(got, "rb") as f, open(SYSTEM, "rb") as g:
            assert f.read() == g.read(), "the new system differs"
    finally:
        m.close()
    # Does the PC start from what TurboDOS wrote?
    again = os.path.join(work, "again")
    os.makedirs(again)
    run_pc.MACHINES[name] = run_pc.MACHINES["xhci"]
    m2 = run_pc.Machine(name, again, m.img)
    try:
        m2.wait("0A}", 60)
        shutdown(m2)
    finally:
        m2.close()
    return f"system in {pieces} pieces on FAT32, serial adapter, new system written by TurboDOS and started"


def loader(name, work):
    """Also: a file of 16 MB, the most it takes, comes to its place in memory."""
    def case(label, message, prepare, machine="disk"):
        folder = os.path.join(work, label)
        os.makedirs(folder)
        stick = os.path.join(folder, "s.img")
        prepare(stick)
        add_loader(stick)
        key = f"{name}-{label}"
        run_pc.MACHINES[key] = machine if isinstance(machine, list) else run_pc.MACHINES[machine]
        m = run_pc.Machine(key, folder, stick)
        try:
            if callable(message):
                message(m, folder)
            else:
                m.wait(message, 20)
        finally:
            m.close()

    def no_file(stick):
        make_stick(stick, 32, 2048, "6")

    def short(stick):
        cut = stick + ".sys"
        with open(SYSTEM, "rb") as f, open(cut, "wb") as out:
            out.write(f.read(100_000))
        sh("mcopy", "-i", make_stick(stick, 32, 2048, "6"), cut, "::OSMASTER.SYS")

    def other(stick):
        sh("mcopy", "-i", make_stick(stick, 32, 2048, "6"), run_pc.__file__, "::OSMASTER.SYS")

    def no_fat(stick):
        make_stick(stick, 32, 2048, "6")
        with open(stick, "r+b") as f:
            f.seek(2048 * SECTOR)
            f.write(bytes(SECTOR))
    # Not a system, but a file as mkstick.zig makes it, whose program stands still.
    memory = bytearray(b"".join(i.to_bytes(4, "little") for i in range(((16 << 20) - SECTOR) // 4)))
    entry = 0x1234
    memory[entry:entry + 2] = b"\xEB\xFE"
    more = 1 << 20  # zeros behind it

    def large(stick):
        name = stick + ".sys"
        with open(name, "wb") as f:
            sizes = (len(memory), len(memory) + more, 0x100000 + entry)
            f.write((b"TDZB" + b"".join(n.to_bytes(4, "little") for n in sizes)).ljust(SECTOR, b"\0") + memory)
        part = make_stick(stick, 64, 2048, "6")
        # In two parts, with an odd number of sectors in front of it.
        sh("mcopy", "-i", part, run_pc.__file__, "::FIRST")
        sh("mcopy", "-i", part, SYSTEM, "::SECOND")
        sh("mdel", "-i", part, "::FIRST")
        sh("mcopy", "-i", part, name, "::OSMASTER.SYS")

    def in_place(m, folder):
        end = time.monotonic() + 30
        while not re.search(rf"[ER]IP=0*{0x100000 + entry:x}\b", m.monitor("info registers")):
            assert time.monotonic() < end, m.screen()
            time.sleep(0.2)
        got = os.path.join(folder, "memory")
        m.command("pmemsave", val=0x100000, size=len(memory) + more, filename=got)
        with open(got, "rb") as f:
            assert f.read() == memory + bytes(more), "the memory differs from the file"
        assert re.search(r"[ER]BX=0*1000\b", m.monitor("info registers")), "no start info"

    case("large", in_place, large)
    case("room", "Not enough memory from 1 MB on", large, ["-machine", "pc", "-m", "16", *run_pc.MACHINES["disk"][4:]])
    case("nofile", "No OSMASTER.SYS in the root", no_file)
    case("short", "is not a system for this loader, or not complete", short)
    case("other", "is not a system for this loader, or not complete", other)
    case("nofat", "No partition with FAT16 or FAT32", no_fat)
    return "16 MB in their place, too little memory, no file, a file cut short, another file, no file system"


def sysdsk(name, work):
    sys_dir = os.path.join(run_pc.ROOT, "sys")
    with open(os.path.join(sys_dir, "PCSLV.PAR")) as f:
        par = re.sub(r"(?m)^SRHDRV = 1\b", "SRHDRV = 0xFF", f.read())
        par = re.sub(r"(?m)^; (SVCFN = 0,)", r"\1", par)
    assert "\nSRHDRV = 0xFF" in par and "\nSVCFN = 0" in par
    shutil.copy(os.path.join(sys_dir, "PCSLV.GEN"), os.path.join(work, "SYSDSK.GEN"))
    with open(os.path.join(work, "SYSDSK.PAR"), "w") as f:
        f.write(par)
    out = os.path.join(work, "out")
    subprocess.run([run_pc.ZIG, "build", "install", "stick", f"-Dgen={work}/SYSDSK.GEN", "-p", out], cwd=run_pc.ROOT, check=True)
    image = os.path.join(out, "bin", "tdos-pc.img")
    with open(image, "rb") as f:
        f.seek(0x1BE + 8)
        start = int.from_bytes(f.read(4), "little")

    # Each stick has a service and a command that the other one doesn't have.
    sticks = {}
    for n, which in enumerate(("ONE", "TWO")):
        stick = sticks[which] = os.path.join(work, f"{which}.img")
        shutil.copy(image, stick)
        with open(stick, "r+b") as f:
            f.seek(start * SECTOR + 67)
            f.write(bytes([n + 1, 2, 3, 4]))
        services = os.path.join(work, f"{which}.SYS")
        with open(services, "w") as f:
            f.write(f"{which}, , VER\r\n")
        part = f"{stick}@@{start * SECTOR}"
        sh("mcopy", "-i", part, services, "::SERVICES.SYS")
        sh("mcopy", "-i", part, os.path.join(BIN, "VER.X64"), f"::ONLY{which}.X64")

    def case(label, args, first, second, *expected):
        folder = os.path.join(work, label)
        os.makedirs(folder)
        copy = os.path.join(folder, "second.img")
        shutil.copy(second, copy)
        key = f"{name}-{label}"
        run_pc.MACHINES[key] = [*args, *run_pc.STICK, "-drive", f"if=none,id=f,format=raw,file={copy}", *run_pc.NO_COM1]
        m = run_pc.Machine(key, folder, first, os.path.join(out, "bin", "tdos-x64.elf"))
        try:
            m.wait("0A}", 60)
            end = time.monotonic() + 30
            while not any("system disk" in l for l in m.run("service log")):
                assert time.monotonic() < end, m.screen()
                time.sleep(0.5)
            time.sleep(1)
            for command, text in expected:
                m.run(command)
                assert any(text in l for l in m.screen()), (label, command, text, m.screen())
            shutdown(m)
        finally:
            m.close()

    def plugs(boot, other):
        return ["-m", "512", "-device", "qemu-xhci,id=x", "-device", f"usb-storage,drive=s,bus=x.0,port={boot},bootindex=1",
                "-device", f"usb-storage,drive=f,bus=x.0,port={other}"]
    jobs = []
    for firmware, machine in (("bios", ["-machine", "pc"]), ("uefi", ["-machine", "q35", *run_pc.UEFI])):
        for which, other in (("ONE", "TWO"), ("TWO", "ONE")):
            for letter, ports in (("K", (1, 2)), ("L", (2, 1))):
                jobs.append((f"{firmware}-{which}-{letter}", [*machine, *plugs(*ports)], sticks[which], sticks[other],
                             ("service log", f"system disk {letter}"), ("service", f"{which} "), (f"only{which}", "TurboDOS"),
                             (f"only{other}", "Command not found")))
    jobs.append(("copy", ["-machine", "pc", *plugs(2, 1)], image, image,
                 ("service log", "system disk K, and another drive has a copy of it")))
    # The BIOS reads from an IDE disk, which no driver here knows.
    jobs.append(("nodriver", ["-machine", "pc", "-m", "512", "-device", "qemu-xhci", "-device", "ide-hd,drive=s,bootindex=1",
                              "-device", "usb-storage,drive=f"], sticks["ONE"], sticks["TWO"],
                 ("service log", "system disk A: the disk that"), ("service log", "A:SERVICES.SYS not found"),
                 ("onlytwo", "Command not found")))
    with ThreadPoolExecutor(3) as pool:
        for job in [pool.submit(case, *j) for j in jobs]:
            job.result()
    return "BIOS and UEFI, each of two sticks in both plugs, two equal sticks, a disk without a driver"


CHECKS = {
    "drives": lambda n, w: drives(n, w, "qemu-xhci"),
    "hs": lambda n, w: drives(n, w, "nec-usb-xhci,p3=0"),
    "own": own,
    "loader": loader,
    "sysdsk": sysdsk,
    "verify": verify,
}


def main():
    args = sys.argv[1:]
    names = [a for a in args if a != "--no-build"] or list(CHECKS)
    if any(n not in CHECKS for n in names):
        raise SystemExit(__doc__)
    if "--no-build" not in args:
        subprocess.run([run_pc.ZIG, "build", "install", "stick", "-Dgen=sys/PCSLV.GEN"], cwd=run_pc.ROOT, check=True)
    failed = False
    with tempfile.TemporaryDirectory(prefix="tdos-usb-") as tmp, ThreadPoolExecutor(4) as pool:
        jobs = []
        for n in names:
            os.makedirs(os.path.join(tmp, n))
            jobs.append((n, pool.submit(CHECKS[n], n, os.path.join(tmp, n))))
        for n, job in jobs:
            try:
                print(f"  [{n}] {job.result()} PASS", flush=True)
            except Exception as e:  # report every check
                failed = True
                print(f"  [{n}] FAILED: {type(e).__name__}: {e} {getattr(e, 'stderr', '') or ''}", flush=True)
    if failed:
        raise SystemExit("USB: some checks FAILED")
    print("=== USB: all checks passed")


if __name__ == "__main__":
    main()
