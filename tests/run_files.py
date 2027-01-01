#!/usr/bin/env python3
"""Files and directories by path (functions 256 to 261), with long names, in QEMU.

mtools and `mkfs.fat` write the disks: B: FAT32 in a partition, C: FAT16, D: FAT12. Some
entries are then damaged on purpose. FILETST lists the directories, reads the files and
tries the rest, also next to an FCB, on B:. `fsck.fat` looks at all disks afterwards, and
C: and D: must not have changed.

    python3 tests/run_files.py [RV64] [RV32] [X64]      (all three without a name)

Needs TDFSD_BIN, as `run_fat_ro.py`.
"""

import os
import random
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
import zlib

from run_fat_ro import (EXTRA_X64, QemuSession, build_fat_bundle, mcopy_in, mmd_in, mtools_spec,
                        run_tool, rv32_bios_args, sha256_file, start_tdfsd)

os.environ["LC_ALL"] = "C.UTF-8"  # mtools takes names in UTF-8 then
PART_LBA = 2048
LONG = "Long name for the test.txt"
LONGEST = "".join(chr(ord("a") + i % 26) for i in range(251)) + ".txt"
BIG = random.Random(3).randbytes(50_123)
FILES = {
    LONG: b"0123456789" * 30,
    "README.TXT": b"upper case\r\n",
    "readme2.txt": b"lower case\r\n",
    "Mixed Case.Txt": b"mixed case\r\n",
    "Grüße an Ärzte.txt": b"accents\r\n",
    "世界 Привет.txt": b"other alphabets\r\n",
    LONGEST: b"the longest name\r\n",
    "a+b,c;d=e[f].g.h": b"characters that a short name can't have\r\n",
    "exactly13char": b"13\r\n",
    "empty file here.dat": b"",
    "big file.bin": BIG,
    "Letters and more/To the bank.txt": b"Dear bank\r\n",
    "Letters and more/Very old letters/From 1984.txt": b"Dear TurboDOS\r\n",
    "ORPHAN~1.TXT": b"its long name is damaged\r\n",
}
MANY = 150


def checksum(name11: bytes) -> int:
    s = 0
    for b in name11:
        s = ((s & 1) << 7) + (s >> 1) + b & 0xFF
    return s


def fill(spec: str, stage: str) -> None:
    for d in ("Letters and more", "Letters and more/Very old letters", "Many files"):
        mmd_in(spec, d)
    src = os.path.join(stage, "content")
    for name, data in FILES.items():
        with open(src, "wb") as f:
            f.write(data)
        mcopy_in(spec, src, name)
    many = os.path.join(stage, "many")
    if not os.path.isdir(many):
        os.mkdir(many)
        for i in range(MANY):
            with open(os.path.join(many, f"Number {i} of the many files.txt"), "wb") as f:
                f.write(b"%d" % i)
    run_tool(["mcopy", "-i", spec, *(os.path.join(many, n) for n in sorted(os.listdir(many))), "::Many files"])
    with open(src, "wb") as f:
        f.write(b"x")
    mcopy_in(spec, src, "This long name will be damaged.txt")
    mcopy_in(spec, src, "This one will lose its file.txt")
    mcopy_in(spec, src, "FLAGS.TXT")


def damage(path: str) -> None:
    """What other systems leave behind: a long name of another file, and one of none."""
    with open(path, "r+b") as f:
        raw = bytearray(f.read())
        # The short name has changed, so the long one is no longer its own.
        at = raw.index(b"THISLO~1TXT")
        raw[at:at + 11] = b"CHANGED TXT"
        # DOS has deleted the file, and a new one has the entry.
        at = raw.index(b"THISON~1TXT")
        raw[at:at + 11] = b"NEWONE  TXT"
        # Byte 12: the name in lower case, the extension not.
        at = raw.index(b"FLAGS   TXT")
        raw[at + 12] = 0x08
        # A short name in code page 437.
        at = raw.index(b"ORPHAN~1TXT")
        raw[at:at + 11] = b"GR\x9aN    TXT"
        f.seek(0)
        f.write(raw)


def shown(name: str) -> str:
    return "".join(c if " " < c < "\x7f" and c not in "%|" else "".join(f"%{b:02X}" for b in c.encode()) for c in name)


def make_disks(tmp: str, tag: str) -> list[str]:
    paths = []
    for letter, mb, args in (("B", 40, ["-F", "32", "-s", "1"]), ("C", 8, ["-F", "16", "-s", "2"]), ("D", 1.44, ["-F", "12"])):
        img = os.path.join(tmp, f"{tag}_{letter}.img")
        with open(img, "wb") as f:
            f.truncate(1440 * 1024 if mb == 1.44 else mb << 20)
        stage = os.path.join(tmp, f"{tag}_{letter}_stage")
        os.mkdir(stage)
        run_tool(["mkfs.fat", *args, "-n", "LONGNAMES", img])
        fill(mtools_spec(img), stage)
        damage(img)
        if letter == "B":
            whole = os.path.join(tmp, f"{tag}_B_disk.img")
            with open(whole, "wb") as f, open(img, "rb") as part:
                f.truncate((mb << 20) + PART_LBA * 512)
                f.seek(PART_LBA * 512)
                shutil.copyfileobj(part, f)
            run_tool(["sfdisk", whole], input_bytes=f"label: dos\n{PART_LBA},,c\n".encode())
            img = whole
        paths.append(img)
    return paths


def fsck(img: str, offset: int = 0) -> None:
    with tempfile.NamedTemporaryFile() as part:
        with open(img, "rb") as f:
            f.seek(offset)
            shutil.copyfileobj(f, part)
        part.flush()
        res = subprocess.run(["/usr/sbin/fsck.fat", "-n", part.name], capture_output=True, text=True)
    # The damage of the names is ours: fsck shows it, and nothing else may be wrong.
    bad = [w for w in ("cluster", "Free", "size", "contains", "Dirty", "differences") if w in res.stdout.split("\n", 1)[1].rsplit("\n", 2)[0]]
    assert not bad, f"{img}: {bad}\n{res.stdout}"


class Machine:
    def __init__(self, session: QemuSession):
        self.s = session

    def run(self, command: str) -> list[str]:
        out = self.s.run_cmd("FILETST " + command, timeout=40.0)
        assert "ERROR" not in out, out
        return [line.strip("\r") for line in out.split("\n")[1:-1]]

    def fails(self, command: str, error: str) -> None:
        out = self.s.run_cmd("FILETST " + command)
        assert f"ERROR {error}" in out, out

    def entries(self, path: str) -> dict[str, list[str]]:
        rows = self.run("L " + path)
        assert rows[-1] == "END", rows
        found = {r.split("|")[6]: r.split("|")[1:6] for r in rows[:-1]}
        assert len(found) == len(rows) - 1, rows
        return found


def check_disk(m: Machine, d: str) -> None:
    assert m.run(f"D {d}:") == ["DRIVE 7"]
    top = {k: v for k, v in FILES.items() if "/" not in k and k != "ORPHAN~1.TXT"}
    got = m.entries(f"{d}:/")
    got.pop("MIXED.BIN", None)
    wanted = {shown(n): len(data) for n, data in top.items()}
    wanted |= {shown(n): 0 for n in ("Letters and more", "Many files")}
    wanted |= {"CHANGED.TXT": 1, "NEWONE.TXT": 1, "flags.TXT": 1, shown("GRÜN.TXT"): 26}
    assert {n: int(e[1]) for n, e in got.items()} == wanted, (got, wanted)
    assert got[shown("Many files")][0] == "10" and got["README.TXT"][0] == "20"
    assert got[shown(LONG)][4] == "LONGNA~1.TXT" and got["flags.TXT"][4] == "FLAGS.TXT"
    assert all(1980 + (int(e[2], 16) >> 9) >= 2026 for e in got.values()), got

    many = m.entries(f"{d}:/many FILES/")
    assert many.keys() == {shown(f"Number {i} of the many files.txt") for i in range(MANY)}
    assert m.entries(f"{d}:/Letters and more").keys() == {shown("To the bank.txt"), shown("Very old letters")}

    # Each file by its long name, in other capitals and by its short name.
    for name, data in FILES.items():
        if name == "ORPHAN~1.TXT":
            name = "GRÜN.TXT"
        paths = [name, name.replace("ß", "\0").swapcase().replace("\0", "ß"), name + ". "] if len(name) < 60 else []
        if "/" not in name:
            paths.append(urllib.parse.unquote(got[shown(name)][4]))
        for p in paths[:1] if data is BIG and d == "D" else paths:
            coded = "".join(c if c.isascii() and c not in "%;" and c != " " else "".join(f"%{b:02X}" for b in c.encode()) for c in p)
            rows = m.run(f"C {d}:/{coded}")
            assert rows == [f"CRC {len(data)} {zlib.crc32(data):08X}"] * 2, (p, rows)
    row = m.run(f"S {d}:/LETTER~1/../letters AND more/./to the bank.TXT")[0].split("|")
    assert row[6] == shown("To the bank.txt") and row[2] == "11", row
    assert m.run(f"S {d}:/Letters and more/..")[0].startswith("S|10|0|")

    for path, error in (
        ("/This long name will be damaged.txt", "NotFound"),
        ("/Letters and more/nothing", "NotFound"),
        ("/nothing/To the bank.txt", "NotFound"),
        ("/README.TXT/x", "NotDirectory"),
        ("/README.TXT/", "NotDirectory"),
        ("/README.TXT/..", "NotDirectory"),
        ("/Many files", "IsDirectory"),
        ("/README.TXT%5C", "Invalid"),
        ("/1C:README.TXT", "Invalid"),
        ("/%01", "Invalid"),
        ("/" + "n" * 90, "NotFound"),
    ):
        m.fails(f"C {d}:{path}", error)


def run_arch(tmp: str, label: str) -> None:
    arch, platform, elf_name, ext, qemu, tpamb = {
        "RV64": ("ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf", "R64", ["qemu-system-riscv64", "-machine", "virt"], 16),
        "RV32": ("ARCH_RV32", "PLAT_QEMU_VIRT", "tdos-rv32.elf", "R32", ["qemu-system-riscv32", "-machine", "virt", *rv32_bios_args()], 8),
        "X64": ("ARCH_X86_64", "PLAT_PC", "tdos-x64.elf", "X64", ["qemu-system-x86_64", "-no-reboot", *EXTRA_X64], 16),
    }[label]
    elf, bin_dir = build_fat_bundle(tmp, f"{label}FILES", arch, platform, elf_name,
                                    "0x80,(0x0101), 0x00,(0x0000), 0x01,(0x0000), 0x02,(0x0000)", tpamb=tpamb)
    drive_a = os.path.join(tmp, f"{label}_a")
    os.mkdir(drive_a)
    for name in ("FILETST", "CD", "RMDIR", "MKDIR", "DRIVE", "TYPE", "USER", "SHUTDOWN"):
        shutil.copy(os.path.join(bin_dir, f"{name}.{ext}"), drive_a)
        os.setxattr(os.path.join(drive_a, f"{name}.{ext}"), "user.turbodos.attr", b"\x10")
    disks = make_disks(tmp, label)
    before = [sha256_file(d) for d in disks[1:]]

    tdfsd, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, label)
    bus = "pci" if label == "X64" else "device"
    cmd = [*qemu, "-m", "128", "-nographic", "-kernel", elf]
    if label != "X64":
        cmd += ["-global", "virtio-mmio.force-legacy=false"]
    cmd += ["-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
            "-device", f"virtio-net-{bus},netdev=n0,mac=52:54:00:00:07:01"]
    for i, disk in enumerate(disks):
        cmd += ["-drive", f"if=none,id=d{i},format=raw,file={disk}", "-device", f"virtio-blk-{bus},drive=d{i}"]
    s = QemuSession(cmd, tdfsd)
    try:
        s.wait_for(b"0A}", timeout=25.0)
        m = Machine(s)
        for d in "BCD":
            check_disk(m, d)
        m.fails("D A:", "NotSupported")
        m.fails("D P:", "NoDrive")

        # Three times, so that nothing stays open.
        for _ in range(3):
            assert m.run("X B:")[-1] == "ALL RIGHT"

        # The current directory. CD doesn't know long names yet.
        s.run_cmd("B:", expect_prompt=b"B}")
        s.run_cmd("CD LETTER~1", expect_prompt=b"B/LETTER~1}")
        out = s.run_cmd("A:FILETST C to the bank.txt", expect_prompt=b"B/LETTER~1}")
        assert "CRC 11 " in out, out
        out = s.run_cmd("A:FILETST L ..", expect_prompt=b"B/LETTER~1}")
        assert shown(LONG) in out, out
        s.run_cmd("CD /", expect_prompt=b"B}")
        s.run_cmd("A:", expect_prompt=b"0A}")

        # Another user has the Global files of a FAT drive only, as with an FCB.
        s.run_cmd("3:", expect_prompt=b"3A}")
        for command in ("C B:/README.TXT", "S B:/README.TXT"):
            out = s.run_cmd("FILETST " + command, expect_prompt=b"3A}")
            assert "ERROR NotFound" in out, out
        s.run_cmd("0:", expect_prompt=b"0A}")
        out = s.run_cmd("DRIVE B:")
        assert "(FAT)" in out, out
        s.proc.stdin.write(b"SHUTDOWN\r")
        s.proc.stdin.flush()
        s.proc.wait(timeout=15.0)
    finally:
        s.close()
    assert before == [sha256_file(d) for d in disks[1:]], "reading has changed a disk"
    fsck(disks[0], PART_LBA * 512)
    print(f"{label} files by path PASS", flush=True)


def main() -> int:
    wanted = sys.argv[1:] or ["RV64", "RV32", "X64"]
    with tempfile.TemporaryDirectory(prefix="tdos-files-") as tmp:
        for label in wanted:
            run_arch(tmp, label)
    print("FILES BY PATH: ALL TESTS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
