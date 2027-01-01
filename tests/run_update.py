#!/usr/bin/env python3
"""The command UPDATE, which renews the stick that a PC runs from, in QEMU.

    tests/run_update.py [--no-build] [CHECK ...]    CHECK: bios uefi refuse full two

bios    renews a stick twice without a start between them, and once more after one:
        OSMASTER.OLD is always a system that has started. Every result starts.
uefi    the same once, with a new loader for UEFI.
refuse  sources that are missing, damaged or not complete: the stick keeps its files.
full    a stick without room for the new files keeps the old ones.
two     two sticks with a system: UPDATE asks for the drive, and takes the one named.
Needs mtools, dosfstools, sfdisk and ovmf. Environment: TDFSD_BIN.
"""
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

import run_pc
import run_usb
from run_usb import check_fat, sh, shutdown

MADE = os.path.join(run_pc.ROOT, "zig-out", "STICK")
START = 2048
SYSTEM, LOADER, CARD = "OSMASTER.SYS", "EFI/BOOT/BOOTX64.EFI", "DRIVERS/CKTE1K.DRV"


def read(path):
    with open(path, "rb") as f:
        return f.read()


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


def made():
    with open(os.path.join(MADE, "STICK.LST")) as f:
        names = [l.split()[2] for l in f.read().splitlines()[1:]]
    return {n: read(os.path.join(MADE, n)) for n in names}


def variant(name, data, n):
    """Another version, which works too: the changed byte is in a part of the header that nothing uses."""
    at = {SYSTEM: 500, LOADER: 70}.get(name, len(data) - 1)
    return data[:at] + bytes([n]) + data[at + 1:]


def offer(m, files, where="STICK"):
    """Puts a version on the server, as the nightly build does."""
    lines = ["TurboDOS-Zig stick 1"]
    for name, data in files.items():
        write(os.path.join(m.drive, where, name), data)
        lines.append(f"{len(data)} {hashlib.sha256(data).hexdigest()} {name}")
    write(os.path.join(m.drive, where, "STICK.LST"), "".join(l + "\r\n" for l in lines).encode())


def stick(path, files, megabytes=40, kind="6"):
    part = run_usb.make_stick(path, megabytes, START, kind)
    made_dirs = set()
    for name, data in files.items():
        at = ""
        for d in name.split("/")[:-1]:
            at += "/" + d
            if at not in made_dirs:
                sh("mmd", "-i", part, "::" + at)
                made_dirs.add(at)
        write(path + ".tmp", data)
        sh("mcopy", "-i", part, path + ".tmp", "::/" + name)
    run_usb.add_loader(path)


def contents(image, work):
    """Every file of the stick, after fsck.fat."""
    part = check_fat(image, START, work)
    out = tempfile.mkdtemp(dir=work)
    sh("mcopy", "-s", "-i", part, "::*", out)
    return {os.path.relpath(os.path.join(d, f), out): read(os.path.join(d, f)) for d, _, fs in os.walk(out) for f in fs}


def expect(got, want):
    got = {n: d for n, d in got.items() if n != "UPDATE.LOG"}
    assert got.keys() == want.keys(), (sorted(got), sorted(want))
    for n in want:
        assert got[n] == want[n], f"{n} is not the expected one"


def start(name, work, image, like, *more):
    os.makedirs(work, exist_ok=True)
    run_pc.MACHINES[name] = [*run_pc.MACHINES[like], *more]
    return run_pc.Machine(name, work, image)


def ready(m):
    m.wait("0A}", 60)
    time.sleep(2)  # the USB sticks


def says(m, command, *texts):
    lines = m.run(command, 60)
    lines = lines[max(i for i, l in enumerate(lines) if l.endswith("}" + command)):]
    for text in texts:
        assert any(text in l for l in lines), (command, text, lines)
    return lines


def bios(name, work):
    new = made()
    a, b, c = ({n: variant(n, d, v) for n, d in new.items()} for v in (1, 2, 3))
    first = os.path.join(work, "first.img")
    stick(first, {SYSTEM: a[SYSTEM], "OSMASTER.OLD": b"older", CARD: a[CARD], "NOTES.TXT": b"mine"})

    m = start(name, os.path.join(work, "1"), first, "xhci")
    try:
        offer(m, b)
        ready(m)
        m.type("update\n")
        m.wait("Ok to update K: (y/n)?")
        m.type("n")
        m.wait(lambda l: [x for x in l if x][-1].endswith("0A}"))
        m.type("update\n")
        m.wait(lambda l: sum("Ok to update K: (y/n)?" in x for x in l) == 2)
        lines = m.screen()
        assert any(SYSTEM in l and "changed" in l for l in lines) and any(LOADER in l and "new" in l for l in lines), lines
        m.type("y")
        m.wait("K: is updated", 60)
        says(m, "update", "K: is up to date with A:/STICK")
        offer(m, c)
        says(m, "update ;n", "K: is updated")
        shutdown(m)
    finally:
        m.close()
    now = {**c, "OSMASTER.OLD": a[SYSTEM], "DRIVERS/CKTE1K.OLD": a[CARD], "NOTES.TXT": b"mine"}
    expect(contents(m.img, work), now)

    # Now c has started, so it is the one to keep. Another source, and drive K: by name.
    m = start(name, os.path.join(work, "2"), m.img, "xhci")
    try:
        offer(m, b, "WORK/NEXT")
        ready(m)
        says(m, "update k: a:/work/next ;n", "K: is updated")
        shutdown(m)
    finally:
        m.close()
    olds = {n.rsplit(".", 1)[0] + ".OLD": d for n, d in c.items()}
    expect(contents(m.img, work), {**b, **olds, "NOTES.TXT": b"mine"})

    m = start(name, os.path.join(work, "3"), m.img, "xhci")
    try:
        ready(m)
        shutdown(m)
    finally:
        m.close()
    return "a question, new directories, OSMASTER.OLD has always started, each result starts"


def uefi(name, work):
    new = made()
    a = {n: variant(n, d, 1) for n, d in new.items()}
    first = os.path.join(work, "first.img")
    stick(first, a, 72, "c")
    m = start(name, os.path.join(work, "1"), first, "uefi")
    try:
        offer(m, new)
        ready(m)
        says(m, "update ;n", "K: is updated")
        shutdown(m)
    finally:
        m.close()
    expect(contents(m.img, work), {**new, **{n.rsplit(".", 1)[0] + ".OLD": d for n, d in a.items()}})
    m = start(name, os.path.join(work, "2"), m.img, "uefi")
    try:
        ready(m)
        shutdown(m)
    finally:
        m.close()
    return "system, drivers and loader on FAT32, and the result starts"


def refuse(name, work):
    new = made()
    old = {n: variant(n, d, 1) for n, d in new.items()}
    first = os.path.join(work, "first.img")
    stick(first, old)
    m = start(name, os.path.join(work, "1"), first, "xhci")
    try:
        ready(m)
        source = os.path.join(m.drive, "STICK")
        says(m, "update ;n", "No files for a stick in A:/STICK")
        offer(m, new)
        write(os.path.join(source, CARD), variant(CARD, new[CARD], 9))  # the listing is of another build
        says(m, "update ;n", f"{CARD}: the copy isn't the file in STICK.LST", "K: still has the old files")
        write(os.path.join(source, CARD), new[CARD][:-1])
        says(m, "update ;n", f"{CARD}: it isn't the one in STICK.LST", "K: still has the old files")
        os.remove(os.path.join(source, CARD))
        says(m, "update ;n", f"{CARD}: it is missing on the server", "K: still has the old files")
        offer(m, new)
        listing = read(os.path.join(source, "STICK.LST"))
        for bad in (listing.replace(b"DRIVERS/", b"../"), listing[:-20], listing.replace(b"stick 1", b"stick 2")):
            write(os.path.join(source, "STICK.LST"), bad)
            says(m, "update ;n", "No files for a stick in A:/STICK")
        says(m, "update a: ;n", "A: is not a local drive with OSMASTER.SYS")
        says(m, "update k: a: b:", "Usage: UPDATE")
        shutdown(m)
    finally:
        m.close()
    expect(contents(m.img, work), old)
    return "no source, another or cut or missing file, three bad listings, a network drive"


def full(name, work):
    new = made()
    old = {n: variant(n, d, 1) for n, d in new.items()}
    first = os.path.join(work, "first.img")
    stick(first, old)
    part = f"{first}@@{START * 512}"
    free = int(sh("mdir", "-i", part, "::").split("bytes free")[0].split("\n")[-1].replace(" ", ""))
    big = bytes(free - len(new[SYSTEM]) - 20_000)  # room for the system, but not for all
    write(first + ".big", big)
    sh("mcopy", "-i", part, first + ".big", "::BIG.DAT")
    m = start(name, os.path.join(work, "1"), first, "xhci")
    try:
        offer(m, new)
        ready(m)
        says(m, "update ;n", "is the stick full?", "K: still has the old files")
        shutdown(m)
    finally:
        m.close()
    expect(contents(m.img, work), {**old, "BIG.DAT": big})
    return "the old files are all there, and nothing else"


def two(name, work):
    new = made()
    old = {n: variant(n, d, 1) for n, d in new.items()}
    first, second = os.path.join(work, "first.img"), os.path.join(work, "second.img")
    stick(first, old)
    stick(second, old)
    m = start(name, os.path.join(work, "1"), first, "xhci",
              "-drive", f"if=none,id=f,format=raw,file={second}", "-device", "usb-storage,drive=f")
    try:
        offer(m, new)
        ready(m)
        says(m, "update ;n", "K: and L: both have OSMASTER.SYS")
        says(m, "update l: ;n", "L: is updated")
        shutdown(m)
    finally:
        m.close()
    results = [contents(p, work) for p in (m.img, second)]
    results.sort(key=lambda c: c[SYSTEM] == new[SYSTEM])
    expect(results[0], old)
    expect(results[1], {**new, **{n.rsplit(".", 1)[0] + ".OLD": d for n, d in old.items()}})
    return "only the one that was named has changed"


CHECKS = {"bios": bios, "uefi": uefi, "refuse": refuse, "full": full, "two": two}


def main():
    args = sys.argv[1:]
    names = [a for a in args if a != "--no-build"] or list(CHECKS)
    if any(n not in CHECKS for n in names):
        raise SystemExit(__doc__)
    if "--no-build" not in args:
        subprocess.run([run_pc.ZIG, "build", "install", "stick", "update", "-Dgen=sys/PCSLV.GEN"], cwd=run_pc.ROOT, check=True)
    failed = False
    with tempfile.TemporaryDirectory(prefix="tdos-update-") as tmp, ThreadPoolExecutor(3) as pool:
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
        raise SystemExit("UPDATE: some checks FAILED")
    print("=== UPDATE: all checks passed")


if __name__ == "__main__":
    main()
