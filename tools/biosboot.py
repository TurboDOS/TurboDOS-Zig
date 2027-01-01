#!/usr/bin/env python3
"""Makes a USB stick start TurboDOS on a PC with a BIOS, on Linux.

    sudo python3 biosboot.py /path/where/the/stick/is/mounted

Without a path it is the stick that this file lies on. It asks before it writes,
and changes nothing but the stick's start-up code: no file, and no partition.
BIOSBOOT.CMD does the same on Windows.
"""
import base64
import json
import os
import subprocess
import sys

# The first 16 sectors of tdos-pc.img without the zeros at the end: tools/mkstick.zig.
LOADER = "@LOADER@"
SIZE = 16 * 512
FAT = (0x04, 0x06, 0x0B, 0x0C, 0x0E)


def new_start(old, volume_at):
    """The new first sectors, from the old ones. `volume_at` is in sectors."""
    new = bytearray(base64.b64decode(LOADER).ljust(SIZE, b"\0"))
    new[440:512] = old[440:512]  # the number of the disk and the partition table stay
    no_table = "The stick has no partition table."
    if old[510:512] != b"\x55\xAA" or not any(old[450:510:16]):
        sys.exit(no_table)
    mine = active = None
    for i in range(4):
        e = old[446 + 16 * i:462 + 16 * i]
        first = int.from_bytes(e[8:12], "little")
        if e[4] == 0:
            continue
        if e[4] == 0xEE:
            sys.exit("The stick has a GPT partition table, which is where the loader goes. It needs an MBR one.")
        if e[0] & 0x7F or first == 0:
            sys.exit(no_table)
        if first < 16:
            sys.exit(f"A partition starts at sector {first}, so there is no room for the loader.")
        if e[0] == 0x80:
            active = i
        if first == volume_at:
            if e[4] not in FAT:
                sys.exit("The stick has to be formatted with FAT32.")
            mine = i
    if mine is None:
        sys.exit("This isn't one of the stick's four main partitions.")
    if active not in (None, mine):
        sys.exit("Another partition of the stick is the active one.")
    new[446 + 16 * mine] = 0x80
    return bytes(new)


def lsblk(device):
    out = subprocess.run(["lsblk", "-Jbpo", "NAME,PKNAME,TYPE,TRAN,RM,SIZE,MODEL,START,LOG-SEC", "-d", device],
                         check=True, capture_output=True, text=True).stdout
    return json.loads(out)["blockdevices"][0]


def main():
    place = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__)))
    device, root = subprocess.run(["findmnt", "-nro", "SOURCE,TARGET", "-T", place],
                                  check=True, capture_output=True, text=True).stdout.split()[:2]
    if not device.startswith("/dev/"):
        sys.exit(f"{place} is not on a USB stick.")
    part = lsblk(device)
    if part["type"] != "part":
        sys.exit(f"{device} is not a partition of a USB stick.")
    disk = lsblk(part["pkname"])
    if disk["tran"] != "usb" or disk["rm"] not in (True, "1"):
        sys.exit(f"{place} is on {disk['name']}, which is not a USB stick.")
    if int(disk["log-sec"]) != 512:
        sys.exit("The stick has sectors of another size than 512 bytes.")
    root = root.encode().decode("unicode_escape").encode("latin-1").decode()  # \x20 for a space
    if "OSMASTER.SYS" not in (n.upper() for n in os.listdir(root)):
        sys.exit("Copy OSMASTER.SYS to the root of the stick first.")

    with open(disk["name"], "rb") as f:
        old = f.read(SIZE)
    new = new_start(old, int(part["start"]))
    if old == new:
        print("This stick has the start-up code already. Nothing was changed.")
        return
    print(f"Stick:  {disk['name']}, {(disk['model'] or '').strip()}, {int(disk['size']) / 1e9:.1f} GB, mounted at {root}")
    print("This writes the start-up code for a BIOS in front of the partition.\nThe files on the stick stay.")
    if any(old[512:]):
        print("Another loader may be there now. It will not start any more.")
    if input("Write it (y/n)? ").strip().lower() != "y":
        print("Nothing was changed.")
        return
    # The first sector last: until then the stick is as it was.
    with open(disk["name"], "r+b") as f:
        for at, end in ((512, SIZE), (0, 512)):
            f.seek(at)
            f.write(new[at:end])
            f.flush()
            os.fsync(f.fileno())
    with open(disk["name"], "rb") as f:
        os.posix_fadvise(f.fileno(), 0, SIZE, os.POSIX_FADV_DONTNEED)
        if f.read(SIZE) != new:
            sys.exit("The stick has not kept what was written.")
    print("Done. Unmount the stick before you pull it out. It starts a PC with a BIOS now.")


if __name__ == "__main__":
    main()
