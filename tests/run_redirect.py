#!/usr/bin/env python3
"""Redirection of the console (`CONRDR`): `>`, `>>`, `<` and `|` with native programs, the C library,
`.386` programs on x86-64, and on all kinds of drives, in QEMU.

A: is a `tdfsd`, B: a FAT32 disk and C: a FAT12 disk of 1.44 MB.

    python3 tests/run_redirect.py [RV64] [RV32] [X64]      (all three without a name)

Needs TDFSD_BIN, as `run_fat_ro.py`, and a `tdfsd` with long names.
"""

import os
import shutil
import subprocess
import sys
import tempfile
import time

from run_386 import build_t386
from run_fat_ro import EXTRA_X64, QemuSession, build_fat_bundle, run_tool, rv32_bios_args, start_tdfsd

COMMANDS = "AUTOLOAD CAT CD CLONG COPY CP DATE DELETE DIR DO DUMP GREP LS MKDIR MORE RENAME RM RMDIR SET SHOW SHUTDOWN SORT SPIN TYPE USER VER WAITKEY".split()
BIG = b"".join(b"%05d this is a line of a longer text\r\n" % i for i in range(1000))

NUMBERED = b"1=one\r\n2=two\r\n3=three\r\n4=\r\n5=last"



def pipes(s: QemuSession, do, quiet, put, get, label: str) -> None:
    """`|`, and the command MORE."""

    def keys(line: str, *steps: tuple[bytes, bytes]) -> bytes:
        """Types the line, and waits for a text before each key."""
        s.proc.stdin.write(line.encode() + b"\r")
        for wanted, key in steps:
            out = s.wait_for(wanted)
            s.proc.stdin.write(key)
        return out

    nl = NUMBERED.decode().replace("\r", "")
    assert do("TYPE LINES.TXT|CLONG LINES") == nl + "\n5 lines, in 0 out 1 err 1\n"
    # Input from a file, three programs, and the output to a file; all of a long text.
    out = do("CLONG LINES < BIG.TXT | CLONG LINES|CLONG LINES > PIPE.LST")
    assert out == "1000 lines, in 0 out 0 err 1\n" * 3, out
    assert get("PIPE.LST").startswith(b"1=1=1=00000 this") and get("PIPE.LST").endswith(b"1000=1000=1000=00999 this is a line of a longer text\r\n"), get("PIPE.LST")[-99:]
    quiet("ls BIG.TXT LINES.TXT | CLONG ARGS \"a|b\" > PIPE.LST")  # a program that doesn't read its input
    assert get("PIPE.LST") == b"<a|b>\r\n3 arguments\r\n", get("PIPE.LST")
    assert do("VER | VER\\VER | CLONG LINES").count("TurboDOS") == 2
    do("ls none | CLONG LINES", "ls: none: File not found\n", "0 lines")  # an error code ends nothing

    # Mistakes, before anything runs.
    put("KEEP.TXT", b"keep")
    for line, error in {
        "VER |": "| <-- Command missing",
        "| VER": "| <-- Command missing",
        "DELETE KEEP.TXT ;N | | VER": "| <-- Command missing",
        "DELETE KEEP.TXT ;N | NOSUCH | VER": "NOSUCH <-- Command not found",
        "DELETE KEEP.TXT ;N | VER < LINES.TXT": "VER < LINES.TXT <-- A pipe and a file at once",
        "DELETE KEEP.TXT ;N > KEEP.TXT | VER": "<-- A pipe and a file at once",
        "DELETE KEEP.TXT ;N | VER >": "> <-- Filename missing",
        "DELETE KEEP.TXT ;N | B:": "B: <-- Invalid command",
    }.items():
        out = do(line + "\\VER", error)
        assert "TurboDOS" not in out and get("KEEP.TXT") == b"keep", (line, out)
    out = do("CLONG AGAIN < LINES.TXT | VER\\VER", "it wants more input than there is")
    assert "TurboDOS" not in out, out

    # A program that never ends: until the memory is full (PIPEMB = 1), or Ctrl-S Ctrl-C.
    for _ in range(3):
        out = do("CLONG FILL | VER\\VER", "its output is too large for the pipe (PIPEMB)")
        assert "TurboDOS" not in out, out

    s.proc.stdin.write(b"SPIN | VER\\VER\r")
    time.sleep(1)
    s.proc.stdin.write(b"\x13\x03")
    out = s.wait_for(b"0A}")
    assert b"^C" in out and b"TurboDOS" not in out and b"SPINNING" not in out, out

    # MORE: a page, a line, and the end.
    rows = lambda a, b: "".join(f"{i:05} this is a line of a longer text\n" for i in range(a, b))
    s.proc.stdin.write(b"TYPE BIG.TXT | more\r")
    first = s.wait_for(b"--More--").decode().replace("\r", "")
    assert first.endswith(rows(0, 23) + "--More--") and "00023" not in first, first
    for key, a, b in ((b" ", 23, 46), (b"\r", 46, 47), (b" ", 47, 70)):
        s.proc.stdin.write(key)
        out = s.wait_for(b"--More--").decode().replace("\r", "")
        assert out == " " * 8 + rows(a, b) + "--More--", out
    s.proc.stdin.write(b"q")
    out = s.wait_for(b"0A}")
    assert b"this" not in out, out
    keys("more BIG.TXT\\VER", (b"--More--", b"q"))
    assert b"TurboDOS" in s.wait_for(b"0A}")
    assert do("more LINES.TXT") == "one\ntwo\nthree\n\nlast\n"
    do("more NONE.TXT", "more: NONE.TXT: File not found")
    do("more", "Usage: more")
    quiet("more < BIG.TXT > PIPE.LST")
    assert get("PIPE.LST") == BIG
    # Ctrl-C at its question ends it, and Ctrl-S Ctrl-C the whole line.
    keys("TYPE BIG.TXT | more", (b"--More--", b"\x03"))
    s.wait_for(b"0A}")
    keys("TYPE BIG.TXT | more\\VER", (b"--More--", b"\x13\x03"))
    out = s.wait_for(b"0A}")
    assert b"^C" in out and b"TurboDOS" not in out, out
    # The key comes from the keyboard, also in a do-file, whose next line stays a command.
    put("PAGE.DO", b"TYPE BIG.TXT | more\r\nVER\r\n")
    keys("DO PAGE", (b"--More--", b"q"), (b"TurboDOS", b""))
    time.sleep(1)
    os.read(s.proc.stdout.fileno(), 4096)
    s.buf.clear()
    if label == "X64":
        do("T386 HELLO | CLONG LINES", "1=")
        do("TYPE LINES.TXT | T386 HELLO")
    for name in ("KEEP.TXT", "PIPE.LST", "PAGE.DO"):
        do(f"DELETE {name}")


def messages(s: QemuSession, do, quiet, put, get) -> None:
    """Errors and questions of the commands are on the screen, and results in the file."""
    for line, error in {
        "TYPE NONE.TXT": "File not found",
        "TYPE": "Usage: TYPE",
        "DUMP NONE.TXT": "File not found",
        "DIR NONE/X.TXT": "Directory not found",
        "DIR X.TXT ;Q": "Invalid option",
        "COPY NONE.TXT B:": "File not found",
        "COPY LINES.TXT LINES.TXT": "copy to same filename",
        "DELETE NONE.TXT": "File not found",
        "DELETE LOCKED.TXT": "LOCKED.TXT read-only, not deleted",
        "RENAME LINES.TXT BIG.TXT": "BIG.TXT already exists",
        "SET NONE.TXT ;+A": "File not found",
        "SHOW NONE.TXT": "File not found",
        "CD NONE": "Invalid directory.",
        "MKDIR NONE/X": "Path not found.",
        "RMDIR NONE": "Directory not found.",
        "USER 77": "Invalid user number (0..31)",
        "DATE X": "Usage: DATE",
    }.items():
        out = do(line + " > MSG.LST", error)
        assert get("MSG.LST") == b"", (line, out, get("MSG.LST"))
    quiet("COPY LINES.TXT B:MSG.TXT > MSG.LST")
    assert get("MSG.LST") == b"0A:LINES.TXT copied to 0B:MSG.TXT\r\n", get("MSG.LST")
    put("KEYS.TXT", b"y")
    out = do("COPY BIG.TXT B:MSG.TXT < KEYS.TXT > MSG.LST")
    assert out == "0B:MSG.TXT already exists, delete (y/n)? Y\n", out
    assert get("MSG.LST") == b"0B:MSG.TXT already exists, deleted\r\n0A:BIG.TXT copied to 0B:MSG.TXT\r\n", get("MSG.LST")
    quiet("RENAME B:MSG.TXT MSG2.TXT > MSG.LST")
    assert get("MSG.LST") == b" 0B:MSG.TXT renamed 0B:MSG2.TXT\r\n", get("MSG.LST")
    # What is typed at a question is on the screen too.
    s.proc.stdin.write(b"DELETE > MSG.LST\r")
    s.wait_for(b"*")
    s.proc.stdin.write(b"B:MSG2.TXT\r")
    out = s.wait_for(b"*")
    assert b"B:MSG2.TXT\r\n" in out, out
    s.proc.stdin.write(b"\r")
    s.wait_for(b"0A}")
    assert get("MSG.LST") == b"MSG2.TXT\r\n", get("MSG.LST")


def texts(s: QemuSession, do, quiet, put, get) -> None:
    """CAT, GREP and SORT."""
    put("FRUIT.TXT", b"pear\r\nApple\nbanana\r\n\r\napple")
    quiet("cat LINES.TXT FRUIT.TXT > CAT.LST")
    assert get("CAT.LST") == b"one\r\ntwo\r\nthree\r\n\r\nlast\r\npear\r\nApple\r\nbanana\r\n\r\napple\r\n", get("CAT.LST")
    quiet("cat BIG.TXT | cat > B:CAT.LST")
    assert do("CLONG LINES < B:CAT.LST", "1000=00999 ").endswith("1000 lines, in 0 out 1 err 1\n")
    # Typed text, with the line editor.
    s.proc.stdin.write(b"cat > CAT.LST\r")
    s.wait_for(b"end the text\r\n")
    s.proc.stdin.write(b"hellp\x08o\r\rlast\r\x1a\r")
    s.wait_for(b"0A}")
    assert get("CAT.LST") == b"hello\r\n\r\nlast\r\n", get("CAT.LST")
    s.proc.stdin.write(b"cat\\VER\r")
    s.wait_for(b"end the text\r\n")
    s.proc.stdin.write(b"\x03")
    assert b"^C" in s.wait_for(b"0A}")

    assert do("sort FRUIT.TXT") == "\nApple\napple\nbanana\npear\n"
    assert do("cat FRUIT.TXT | sort -r") == "pear\nbanana\napple\nApple\n\n"
    out = do("sort -r BIG.TXT BIG.TXT | grep 0099")
    assert out == "".join(f"{i:05} this is a line of a longer text\n" * 2 for i in (*range(999, 989, -1), 99)), out
    # A line of its own can sort a file: the output is opened when its program starts.
    quiet("sort FRUIT.TXT | cat > FRUIT.TXT")
    assert get("FRUIT.TXT") == b"\r\nApple\r\napple\r\nbanana\r\npear\r\n", get("FRUIT.TXT")

    assert do("grep an FRUIT.TXT") == "banana\n"
    assert do("grep -i APP FRUIT.TXT LINES.TXT") == "FRUIT.TXT:Apple\nFRUIT.TXT:apple\n"
    assert do("DIR | grep -i big.txt").count("BIG.TXT") == 1
    assert do("grep -v \"this is\" < BIG.TXT") == ""
    assert do("grep -v e LINES.TXT | sort") == "\nlast\ntwo\n"
    for name in ("cat", "sort", "grep x"):
        assert do(f"{name} NONE.TXT > CAT.LST") == f"{name.split()[0]}: NONE.TXT: File not found\n"
        assert get("CAT.LST") == b""
    do("grep > CAT.LST", "Usage: grep")
    do("sort -x", "Usage: sort")
    for name in ("CAT.LST", "B:CAT.LST", "FRUIT.TXT"):
        do(f"DELETE {name}")


def run_arch(tmp: str, label: str) -> None:
    arch, platform, elf_name, ext, qemu, tpamb = {
        "RV64": ("ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf", "R64", ["qemu-system-riscv64", "-machine", "virt"], 16),
        "RV32": ("ARCH_RV32", "PLAT_QEMU_VIRT", "tdos-rv32.elf", "R32", ["qemu-system-riscv32", "-machine", "virt", *rv32_bios_args()], 8),
        "X64": ("ARCH_X86_64", "PLAT_PC", "tdos-x64.elf", "X64", ["qemu-system-x86_64", "-no-reboot", *EXTRA_X64], 16),
    }[label]
    elf, bin_dir = build_fat_bundle(tmp, f"{label}RDR", arch, platform, elf_name, "0x80,(0x0101), 0x00,(0x0000), 0x01,(0x0000)",
                                    tpamb=tpamb, modules="CONRDR\n" + ("LOD386\n" if label == "X64" else ""), par="PIPEMB = 1\n")
    a = os.path.join(tmp, f"{label}_a")
    os.mkdir(a)

    def put(name: str, data: bytes) -> None:
        with open(os.path.join(a, name), "wb") as f:
            f.write(data)

    def get(name: str) -> bytes:
        with open(os.path.join(a, name), "rb") as f:
            return f.read()

    for name in COMMANDS:
        if os.path.exists(os.path.join(bin_dir, f"{name}.{ext}")):
            shutil.copy(os.path.join(bin_dir, f"{name}.{ext}"), a)
            os.setxattr(os.path.join(a, f"{name}.{ext}"), "user.turbodos.attr", b"\x10")  # Global
    put("BIG.TXT", BIG)
    put("LINES.TXT", b"one\r\ntwo\nthree\r\n\r\nlast")
    put("PADDED.TXT", b"old\r\n" + b"\x1a" * 123)
    put("NAMES.TXT", b"BYE1.TMP\r\nBYE2.TMP\r\n")
    put("KEYS.TXT", b"y")
    put("EMPTY.TXT", b"")
    for i in "1234":
        put(f"BYE{i}.TMP", b"")
    put("LOCKED.TXT", b"stay")
    if label == "X64":
        put("T386.386", build_t386(tmp))
    disks = []
    for name, size, args in (("B", 40 << 20, ["-F", "32", "-s", "1"]), ("C", 1440 << 10, ["-F", "12"])):
        disks.append(os.path.join(tmp, f"{label}_{name}.img"))
        with open(disks[-1], "wb") as f:
            f.truncate(size)
        run_tool(["mkfs.fat", *args, disks[-1]])

    tdfsd, tdfsd_udp, qemu_udp = start_tdfsd(tmp, a, label)
    bus = "pci" if label == "X64" else "device"
    cmd = [*qemu, "-m", "128", "-nographic", "-kernel", elf]
    if label != "X64":
        cmd += ["-global", "virtio-mmio.force-legacy=false"]
    cmd += ["-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
            "-device", f"virtio-net-{bus},netdev=n0,mac=52:54:00:00:07:01"]
    for i, disk in enumerate(disks):
        cmd += ["-drive", f"if=none,id=d{i},format=raw,file={disk}", "-device", f"virtio-blk-{bus},drive=d{i}"]
    s = QemuSession(cmd, tdfsd)

    def do(line: str, *wanted: str, prompt: bytes = b"0A}") -> str:
        out = s.run_cmd(line, expect_prompt=prompt, timeout=40).replace("\r", "")
        out = out[out.index("\n") + 1:-len(prompt)]
        for text in wanted:
            assert text in out, (line, text, out)
        return out

    def quiet(line: str, prompt: bytes = b"0A}") -> None:
        out = do(line, prompt=prompt)
        assert out == "", (line, out)

    def both(line: str, name: str) -> None:
        """What the command shows is the same as what goes to the file."""
        shown = do(line)
        quiet(f"{line} > {name}")
        assert shown and get(name).decode().replace("\r", "") == shown, (line, shown, get(name))

    try:
        s.wait_for(b"0A}", timeout=25.0)
        # Output: native programs, the C library, a program with other calls.
        both("VER", "VER.LST")
        both("TYPE BIG.TXT", "COPY.LST")
        both('CLONG ARGS a "b > c" ">"', "ARGS.LST")
        for i in range(30):
            put(f"MANY{i}.X", b"")
        quiet("DIR>DIR.LST")
        assert b"Directory of" in get("DIR.LST") and b"BIG.TXT" in get("DIR.LST") and b"Continue" not in get("DIR.LST"), get("DIR.LST")
        quiet('CLONG ARGS > "A long name.txt" x')
        assert get("A long name.txt") == b"<x>\r\n3 arguments\r\n", get("A long name.txt")
        quiet("CLONG ARGS again >> \"a LONG name.txt\"")
        assert get("A long name.txt") == b"<x>\r\n3 arguments\r\n<again>\r\n3 arguments\r\n", get("A long name.txt")
        quiet("CLONG ARGS new >>NEW.LST")
        quiet("CLONG ARGS short > NEW.LST")
        assert get("NEW.LST") == b"<short>\r\n3 arguments\r\n", get("NEW.LST")
        quiet("ls BYE* > LS.LST")
        assert get("LS.LST") == b"BYE1.TMP\r\nBYE2.TMP\r\nBYE3.TMP\r\nBYE4.TMP\r\n", get("LS.LST")

        # Errors and questions are on the screen.
        assert do("ls none BYE1.TMP > LS.LST") == "ls: none: File not found\n"
        s.proc.stdin.write(b"DELETE BYE?.TMP > DEL.LST\r")
        s.proc.stdin.flush()
        s.wait_for(b"confirm individual files (y/n)? ")
        s.proc.stdin.write(b"y")
        for i in "1234":
            s.wait_for(f"BYE{i}.TMP Ok to delete (y/n)? ".encode())
            s.proc.stdin.write(b"y" if i == "4" else b"n")
        s.wait_for(b"0A}")
        assert not os.path.exists(os.path.join(a, "BYE4.TMP")) and b"BYE4.TMP" in get("DEL.LST"), get("DEL.LST")

        # Input: lines with all three ends, Ctrl-Z, and both files.
        out = do("CLONG LINES < LINES.TXT")
        assert out == "1=one\n2=two\n3=three\n4=\n5=last5 lines, in 0 out 1 err 1\n", out
        out = do("CLONG LINES < LINES.TXT > NUM.LST")
        assert out == "5 lines, in 0 out 0 err 1\n" and get("NUM.LST") == NUMBERED, (out, get("NUM.LST"))
        do("CLONG LINES < PADDED.TXT", "1=old\n1 lines")
        quiet("TYPE BIG.TXT > B:BIG.TXT")
        do("CLONG LINES<B:BIG.TXT>C:OUT.TXT", "1000 lines, in 0 out 0")
        do("TYPE C:OUT.TXT", "1000=00999 this is a line of a longer text\n")
        do("WAITKEY < KEYS.TXT", "GOT_KEY=y\n")
        do("WAITKEY < EMPTY.TXT", "GOT_KEY=\x1a\n")
        do("DELETE < NAMES.TXT", "*BYE1.TMP\n*BYE2.TMP\n")
        assert not os.path.exists(os.path.join(a, "BYE2.TMP"))
        out = do("CLONG AGAIN < LINES.TXT\\VER", "it wants more input than there is")
        assert "TurboDOS" not in out, out
        do("rm -i BYE3.TMP < EMPTY.TXT", "delete (y/n)? ^C")
        do("rm -i BYE3.TMP < KEYS.TXT", "delete (y/n)? Y")
        assert not os.path.exists(os.path.join(a, "BYE3.TMP"))

        do("SET LOCKED.TXT ;+R", "LOCKED.TXT")

        # Commands that don't start, and leave the files as they are.
        for line, error in {
            "VER >": "> <-- Filename missing",
            "VER > A.X > B.X": "Only one file",
            "VER < none.txt > A.X": "none.txt <-- File not found",
            "VER > no/A.X": "no/A.X <-- Directory not found",
            "VER > 7B:A.X": "7B:A.X <-- Invalid filename",
            "VER > 77A:A.X": "77A:A.X <-- Invalid user number",
            "VER > P:A.X": "P:A.X <-- Invalid drive",
            "VER > LOCKED.TXT": "LOCKED.TXT <-- Read-only",
            "VER > B:/": "B:/ <-- ",
            'VER > "A?.X"': '"A?.X" <-- Invalid filename',
            "TYPE BIG.TXT < LINES.TXT > LINES.TXT": "LINES.TXT <-- Is the input too",
            "TYPE BIG.TXT < LINES.TXT >> LINES.TXT": "LINES.TXT <-- Is the input too",
            "TYPE BIG.TXT < B:BIG.TXT > B:BIG.TXT": "B:BIG.TXT <-- Is the input too",
            "NOSUCH > A.X": "NOSUCH <-- Command not found",
        }.items():
            out = do(line + "\\VER", error)
            assert "TurboDOS" not in out, (line, out)
        assert not os.path.exists(os.path.join(a, "A.X")) and len(get("LINES.TXT")) == 22 and get("LOCKED.TXT") == b"stay"
        do("TYPE B:BIG.TXT", "00999 ")
        # The same name and size in another directory is another file.
        for place in ("A:/TWIN", "B:/TWIN"):
            quiet(f"MKDIR {place}")
            quiet(f"cp LINES.TXT {place}")
            do(f"CLONG LINES < LINES.TXT > {place}/LINES.TXT", "5 lines")
            quiet(f"cp LINES.TXT {place}")
            do(f"CLONG LINES < {place}/LINES.TXT >> LINES.TXT", "5 lines")
            assert get("LINES.TXT") == b"one\r\ntwo\nthree\r\n\r\nlast" + NUMBERED, get("LINES.TXT")
            put("LINES.TXT", b"one\r\ntwo\nthree\r\n\r\nlast")

        # User areas, other users, and FAT directories with long names.
        quiet("VER > 7A:SEVEN.LST")
        do("7:", prompt=b"7A}")
        do("TYPE SEVEN.LST", "TurboDOS", prompt=b"7A}")
        quiet("VER >> SEVEN.LST", prompt=b"7A}")
        quiet("TYPE SEVEN.LST > 0A:FROM7.LST", prompt=b"7A}")
        do("0:")
        assert get("FROM7.LST").count(b"TurboDOS") == 2, get("FROM7.LST")
        quiet('MKDIR B:"/My lists"')
        quiet('VER > B:"/My lists/The first one.txt"')
        do('TYPE "B:/My lists/The first one.txt"', "TurboDOS")
        do("A:\\B: > X.LST\\A:")

        # Do-files and several commands.
        put("LISTS.DO", b"VER > ONE.LST\\CLONG ARGS 2 > TWO.LST\r\nCLONG LINES < LINES.TXT >> TWO.LST\r\nWAITKEY\r\nq")
        s.proc.stdin.write(b"DO LISTS > DO.LST\r")
        out = s.wait_for(b"GOT_KEY=q\r\n")
        assert b"5 lines, in 0" in out, out
        time.sleep(1)  # the last prompts of the do-file
        os.read(s.proc.stdout.fileno(), 4096)
        s.buf.clear()
        assert b"TurboDOS" in get("ONE.LST") and get("TWO.LST").startswith(b"<2>\r\n3 arguments\r\n1=one"), get("TWO.LST")
        do("AUTOLOAD VER > X.Y|DIR", "file created")
        kept = [f for f in os.listdir(a) if f.upper().endswith(".AUT")]
        assert len(kept) == 1 and b">" in get(kept[0]) and not os.path.exists(os.path.join(a, "X.Y")), kept
        os.unlink(os.path.join(a, kept[0]))

        # Ctrl-S Ctrl-C: what there was is in the file, which is closed.
        for drive in "AB":
            s.proc.stdin.write(f"SPIN > {drive}:SPIN.LST\r".encode())
            time.sleep(1.5)
            s.proc.stdin.write(b"\x13\x03")
            s.wait_for(b"^C")
            s.wait_for(b"0A}")
            assert do(f"TYPE {drive}:SPIN.LST") != "", drive
            assert "not" not in do(f"DELETE {drive}:SPIN.LST", "SPIN.LST")

        pipes(s, do, quiet, put, get, label)
        messages(s, do, quiet, put, get)
        texts(s, do, quiet, put, get)

        # A full disk ends the line, and the disk is all right.
        quiet("TYPE C:OUT.TXT > C:AGAIN.TXT")
        out = do("\\".join(["TYPE C:OUT.TXT >> C:AGAIN.TXT"] * 40) + "\\VER", "The output is not complete: Disk full")
        assert "TurboDOS" not in out, out
        assert "not" not in do("DELETE C:AGAIN.TXT", "AGAIN.TXT")
        quiet("VER > C:AGAIN.TXT")

        if label == "X64":
            plain = do("T386 HELLO")
            quiet("T386 HELLO > T386.LST")
            assert get("T386.LST").decode("latin1").replace("\r", "") == plain, (plain, get("T386.LST"))
        s.proc.stdin.write(b"SHUTDOWN\r")
        s.proc.stdin.flush()
        s.proc.wait(timeout=15.0)
    finally:
        s.close()
    for disk in disks:
        res = subprocess.run(["/usr/sbin/fsck.fat", "-n", disk], capture_output=True, text=True)
        assert res.returncode == 0, res.stdout
    out = subprocess.run(["mtype", "-i", disks[0], "::My lists/The first one.txt"], capture_output=True)
    assert b"TurboDOS" in out.stdout, out
    print(f"{label} redirection PASS", flush=True)


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="tdos-rdr-") as tmp:
        for label in sys.argv[1:] or ["RV64", "RV32", "X64"]:
            run_arch(tmp, label)
    print("REDIRECTION: ALL TESTS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
