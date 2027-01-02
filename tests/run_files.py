#!/usr/bin/env python3
"""Files and directories by path (functions 256 to 261), with long names, in QEMU.

mtools and `mkfs.fat` write the disks: B: FAT32 in a partition, C: FAT16, D: FAT12. Some
entries are then damaged on purpose. FILETST lists the directories, reads the files and
tries the rest, also next to an FCB, on B:. C: and D: must not have changed then.

CLONG is a C program: it shows its arguments, and uses files with long names on all three
and with short ones on A:, where a `tdfsd` without the module LONGNAME has no others.

After that FILETST writes on all three, and saves a file the way an old program does. Then the
commands work with long names there, and between the drives, and LS, CP and RM do. mtools has to find
the same names and contents on the disks, and `fsck.fat` nothing wrong.

    python3 tests/run_files.py [RV64] [RV32] [X64]      (all three without a name)

Needs TDFSD_BIN, as `run_fat_ro.py`.
"""

import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time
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
    assert m.run(f"D {d}:") == ["DRIVE 15"]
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


def encoded(path: str) -> str:
    return "".join(c if "!" <= c <= "~" and c not in "%;\\|" else "".join(f"%{b:02X}" for b in c.encode()) for c in path)


def check_writing(m: Machine, d: str, server: bool = False) -> dict[str, bytes | None]:
    """Changes the disk, and returns what there is in "/New here" then. `server`: for `run_server_files.py`."""
    for _ in range(2):
        assert m.run(f"W {d}:")[-1] == "ALL RIGHT"

    there: dict[str, bytes | None] = {}
    top = f"{d}:/New here"

    def make(name: str) -> None:
        m.run("N " + encoded(f"{top}/{name}"))
        there[name] = f"{top}/{name}".encode()

    def rename(old: str, new: str) -> None:
        m.run(f"R {encoded(f'{top}/{old}')}|{encoded(f'{top}/{new}')}")
        for name in [n for n in there if n == old or n.startswith(old + "/")]:
            there[new + name[len(old):]] = there.pop(name)

    m.run("M " + encoded(top))
    for name in ("Notes", "Notes/Old ones"):
        m.run("M " + encoded(f"{top}/{name}"))
        there[name] = None
    for name in ("PLAIN.TXT", "small.txt", "half.TXT", "Mixed.Txt", "Grüße an Ärzte.txt", "世界 Привет.txt", "a+b,c;d=e[f].g.h",
                 ".profile", "exactly13char", "Notes/To the bank.txt", "Notes/Old ones/1984.txt", *(f"Number {i} of many.txt" for i in range(12))):
        make(name)
    for path, error in (("PLAIN.TXT", "Exists"), ("plain.txt", "Exists"), ("nothing/x", "NotFound"), ("PLAIN.TXT/x", "NotDirectory"),
                        ("What?", "Invalid"), ("Notes", "Exists")):
        m.fails("N " + encoded(f"{top}/{path}"), error)
    short = {n: e[4] for n, e in m.entries(encoded(top)).items()}
    assert short["PLAIN.TXT"] == "PLAIN.TXT" and short["small.txt"] == "SMALL.TXT" and short["Mixed.Txt"] == "MIXED.TXT", short
    assert server or short[shown("Number 0 of many.txt")] == "NUMBER~1.TXT" and short[shown("Number 9 of many.txt")] == "NUMBE~10.TXT", short

    rename("Number 3 of many.txt", "Number three has a name that needs more room.txt")
    rename("small.txt", "Small.txt")
    rename("PLAIN.TXT", "Notes/Old ones/plain no more.txt")
    rename("Notes/Old ones", "Older ones")
    rename("Notes", "Notes with a longer name")
    m.fails(f"R {encoded(top)}|{encoded(top)}/x", "Invalid")
    m.fails(f"R {encoded(top)}/Mixed.Txt|{encoded(top)}/SMALL.txt", "Exists")
    m.fails(f"K {encoded(top)}", "NotEmpty")
    m.run("U " + encoded(f"{top}/Number 5 of many.txt"))
    del there["Number 5 of many.txt"]

    # An old program saves: the old file becomes .BAK, and the new one gets its name.
    old = short[shown("Number 1 of many.txt")]
    bak = old[:-3] + "BAK"
    here = m.run(f"S {encoded(top)}")[0].split("|")[5]
    for command in (f"CD {d}:/{here}", f"COPY {d}:MIXED.TXT {d}:NEW.$$$", f"FILETST J {d}:{old}|{bak}",
                    f"FILETST J {d}:NEW.$$$|{old}", f"CD {d}:/"):
        out = m.s.run_cmd(command)
        assert "ERROR" not in out and "not" not in out, out
    there[bak] = there["Number 1 of many.txt"]
    there["Number 1 of many.txt"] = there["Mixed.Txt"]

    if not server:
        # Another user may look at Global files, and change nothing.
        m.s.run_cmd("3:", expect_prompt=b"3A}")
        for command in (f"N {d}:/x", f"U {encoded(top)}/Mixed.Txt", f"R {encoded(top)}|{d}:/x", f"M {d}:/x", f"K {encoded(top)}"):
            out = m.s.run_cmd("FILETST " + command, expect_prompt=b"3A}")
            assert "ERROR NoAccess" in out, out
        m.s.run_cmd("0:", expect_prompt=b"0A}")
    check_commands(m.s, d, there, short[shown("Number 0 of many.txt")], server)
    return there


def check_commands(s: QemuSession, d: str, there: dict[str, bytes | None], number0: str, server: bool) -> None:
    """The commands with long names, in "/New here". Names are shown as they are on the disk."""
    top = f"{d}:/New here"

    def do(command: str, *wanted: str) -> str:
        out = s.run_cmd(command.encode().decode("latin1")).encode("latin1").decode().replace("\r", "")
        lines = out.split("\n")[1:-1]
        for w in wanted:
            assert any(w in line for line in lines), (command, w, out)
        return "\n".join(lines)

    def quiet(command: str) -> None:
        out = do(command)
        assert out == "", out

    # DIR: one line per file, and directories first.
    out = s.run_cmd(f'DIR "{top}"', expect_prompt=b"to Continue ")
    s.proc.stdin.write(b"\r")
    s.proc.stdin.flush()
    out = (out + s.wait_for(b"0A}").decode("latin1")).encode("latin1").decode()
    out = re.sub(r"<CR> to Continue \r *\r", "", out).replace("\r", "")
    assert f"Directory of {top}" in out and "K free" in out, out
    names = [line[36:] for line in re.findall(r"^20\d\d-.{31}.*$", out, re.M)]
    wanted = [n for n in there if "/" not in n]
    wanted.sort(key=lambda n: (there[n] is not None, bytes(n, "utf-8").lower()))
    assert names == wanted, (names, wanted)
    size = len(there["Mixed.Txt"] or b"")
    assert re.search(rf"^20\d\d-\d\d-\d\d  \d\d:\d\d {{13}}{size:3}   Mixed\.Txt$", out, re.M), out
    assert re.search(r"^20\d\d-\d\d-\d\d  \d\d:\d\d    <DIR>          Older ones$", out, re.M), out
    out = do(f'DIR "{top}/NUMBER * OF*.TXT";D', " FILES ")
    assert "Mixed" not in out and "Number 7 of many.txt" in out, out
    do(f'DIR "{top}/mixed.TXT"', "Mixed.Txt", "1 FILE ")
    do(f'DIR "{top}/no such"', "No file")
    do(f'DIR "{d}:/no such/x"', "Directory not found")
    do(f"DIR 1{d}:", "No file" if server else "Invalid user number")
    do(f'DIR "{top}', "Invalid filename")

    # The current directory.
    quiet(f'MKDIR "{top}/Made by MKDIR"')
    there["Made by MKDIR"] = None
    quiet(f'CD "{top}/made BY mkdir"')
    do(f"CD {d}:", f"{d}:/New here/Made by MKDIR")
    do(f"DIR {d}:", f"Directory of {top}/Made by MKDIR", "No file")
    quiet(f'MKDIR 0{d}:"One more"')
    do(f'RMDIR "{top}/Made by MKDIR"', "Unable")
    quiet(f'RMDIR "{d}:one MORE"')
    quiet(f"CD {d}:..")

    # COPY: into a directory, with a pattern, over a file, and to and from a drive with short names.
    one = "Made by MKDIR/"
    do(f'COPY "{d}:Grüße an Ärzte.txt" "{top}/Made by MKDIR"', f"Grüße an Ärzte.txt copied to 0{d}:New here/{one}Grüße an Ärzte.txt")
    there[one + "Grüße an Ärzte.txt"] = there["Grüße an Ärzte.txt"]
    out = do(f'COPY "{d}:Number 1? *.txt" "{d}:Made by MKDIR/*.old" ;N')
    for name in ("Number 10 of many", "Number 11 of many"):
        assert name in out, out
        there[f"{one}{name}.old"] = there[name + ".txt"]
    assert out.count("copied") == 2, out
    do(f'COPY {d}:Mixed.Txt "{d}:Made by MKDIR/Number 10 of many.old" ;N', "already exists, deleted", "copied")
    there[one + "Number 10 of many.old"] = there["Mixed.Txt"]
    do(f'COPY "{d}:Number 0 of many.txt" {d}:{number0}', "copy to same filename")
    if "DRIVE 31" in s.run_cmd("FILETST D A:"):
        do(f'COPY "{d}:Number 0 of many.txt" A: ;N', "copied")
    else:
        do(f'COPY "{d}:Number 0 of many.txt" A:', "not copied, drive A has only names of 8 and 3 characters")
    do(f'COPY "{d}:Number 0 of many.txt" A:SHORT.TXT ;N', "copied to 0A:SHORT.TXT")
    do(f'COPY A:SHORT.TXT "{d}:Made by MKDIR/Back again.text"', "copied")
    there[one + "Back again.text"] = there["Number 0 of many.txt"]
    do(f'TYPE "{d}:Made by MKDIR/Back again.text"', f"{top}/Number 0 of many.txt")
    do(f'DUMP "{d}:Made by MKDIR/back AGAIN.text"', "0000: ")
    do(f'COPY "{d}:no such.txt" A:', "File not found")
    do(f"COPY 1{d}:*.* A:", "File not found" if server else "Invalid user number")

    # RENAME, and to another directory. It never replaces a file.
    do(f'RENAME "{d}:Made by MKDIR/back again.text" "{d}:Made by MKDIR/BACK again.text"', "renamed")
    there[one + "BACK again.text"] = there.pop(one + "Back again.text")
    do(f'RENAME "{d}:Made by MKDIR/BACK again.text" "{top}/Out of there, and far away"', "renamed")
    there["Out of there, and far away"] = there.pop(one + "BACK again.text")
    out = do(f'RENAME "{d}:Made by MKDIR/*.old" "{d}:Made by MKDIR/*.older ones" ;N')
    assert out.count("renamed") == 2, out
    for name in ("Number 10 of many", "Number 11 of many"):
        there[f"{one}{name}.older ones"] = there.pop(f"{one}{name}.old")
    do(f'RENAME "{d}:Older ones" "{d}:Oldest ones"', "renamed")
    for name in [n for n in there if n.startswith("Older ones")]:
        there["Oldest ones" + name[len("Older ones"):]] = there.pop(name)

    # Attributes, and DELETE.
    do(f'SET "{d}:mixed.txt" ;+R', "Mixed.Txt set to")
    do(f"SHOW {d}:MIXED.TXT", "Mixed.Txt has attributes:", "R/O")
    do(f"DIR {d}:MIXED.TXT", " R Mixed.Txt")
    do(f"DELETE {d}:MIXED.TXT", "Mixed.Txt read-only, not deleted")
    do(f"SET {d}:MIXED.TXT ;-R", "Mixed.Txt set to")
    do(f'DELETE "{d}:number 9 of many.txt"')
    del there["Number 9 of many.txt"]
    out = do(f'DELETE "{d}:Number ? of many.txt" ;N', "Number 0 of many.txt")
    assert "Number 10" not in out, out
    for name in [n for n in there if re.fullmatch(r"Number . of many\.txt", n)]:
        del there[name]
    do(f'DELETE "{d}:no such.txt"', "File not found")
    quiet(f"CD {d}:/")


def check_lines(s: QemuSession, drive_a: str, long_a: bool) -> None:
    """Quotes, and command lines of up to 1,023 characters."""
    def args(line: str, wanted: list[str]) -> None:
        out = s.run_cmd(line).replace("\r", "")
        assert "".join(f"<{a}>" for a in wanted) + f"\n{len(wanted) + 2} arguments" in out, out

    args('CLONG ARGS a  "b  c" B:"My \\old;file.txt"/d "" "no end', ["a", "b  c", "B:My \\old;file.txt/d", "", "no end"])
    out = s.run_cmd('VER\\"CLONG" ARGS "x\\VER"\\\\VER')
    assert out.count("TurboDOS-Zig") == 2 and "<x\\VER>" in out, out
    many = ["x"] * 506
    args("CLONG ARGS " + " ".join(many), many)
    full = "y" * (1023 - len("CLONG ARGS "))
    args("CLONG ARGS " + full, [full])
    out = s.run_cmd("CLONG ARGS " + full + "no more")
    assert out.count("\x07") == 7 and f"<{full}>" in out, out

    with open(os.path.join(drive_a, "LINES.DO"), "w", newline="") as f:
        f.write('CLONG ARGS "{1}" ' + "z" * 900 + "\r\nCLONG ARGS {2}")
    # What comes after DO waits until the do-file ends.
    out = s.run_cmd('DO LINES "My file" last\\CLONG ARGS ' + "w" * 900, expect_prompt=b"w>\r\n3 arguments\r\n0A}")
    assert "<My file><" + "z" * 900 + ">" in out and "<last>" in out, out

    for line, answer in (('TYPE "B:README.TXT"', "upper case"), ('TYPE "B:README.TXT', "Invalid"), (f'TYPE "B:{LONG}"', "0123456789"),
                         ('DELETE ""', "Invalid"), ('DELETE "B:README.TXT x"', "File not found"), ("MOUNT " + "x" * 126, "too long"), ("DIR A:" + "x" * 126, "No file" if long_a else "Invalid filename"), ("DIR B:" + "x" * 200, "No file"), ("DIR B:" + "x" * 300, "Invalid filename")):
        out = s.run_cmd(line)
        assert answer in out, out


def check_short_paths(s: QemuSession, drive_a: str) -> None:
    """On tdfsd: a directory whose path FATDIR cuts, and E:, which is A: again."""
    above = "/".join(f"DIRECT{i:02}" for i in range(7))
    deep = above + "/DIRECT07"
    os.makedirs(os.path.join(drive_a, deep))
    files = {above + "/KEEP.TXT": b"above", deep + "/KEEP.TXT": b"deep", "ONCE.TXT": b"the only copy"}
    for name, data in files.items():
        with open(os.path.join(drive_a, name), "wb") as f:
            f.write(data)
    for command in (f"DELETE {deep}/KEEP.TXT", f"COPY ONCE.TXT {deep} ;N"):
        out = s.run_cmd(command)
        # A newer tdfsd refuses such a directory itself.
        assert "The path of the directory is too long" in out or "Directory not found" in out, out
    for option in ("N", "NE"):
        out = s.run_cmd("COPY A:ONCE.TXT E: ;" + option)
        assert "0E:ONCE.TXT has the same contents, not copied" in out, out
    # Both letters have one current directory.
    names = [f"TWICE{i}.TXT" for i in range(3)]
    os.mkdir(os.path.join(drive_a, "TWICE"))
    for name in names:
        for where, data in (("", b"new " + name.encode()), ("TWICE", b"old")):
            with open(os.path.join(drive_a, where, name), "wb") as f:
                f.write(data)
    out = s.run_cmd("COPY A:TWICE?.TXT E:TWICE ;N")
    assert out.count("copied to") == 3, out
    files |= {os.path.join(where, name): b"new " + name.encode() for name in names for where in ("", "TWICE")}
    for name, data in files.items():
        with open(os.path.join(drive_a, name), "rb") as f:
            assert f.read() == data, name
    assert sorted(os.listdir(os.path.join(drive_a, above))) == ["DIRECT07", "KEEP.TXT"]


def check_dates(s: QemuSession, drive_a: str, long_a: bool) -> None:
    """COPY keeps the date, also over a file, where both drives can have one."""
    def shown_date(path: str) -> str:
        return re.findall(r"^(20\d\d-\d\d-\d\d  \d\d:\d\d) ", s.run_cmd(f'DIR "{path}"'), re.M)[-1]

    def copy(source: str, target: str) -> None:
        out = s.run_cmd(f'COPY "{source}" "{target}" ;N')
        assert " copied to " in out, out

    when = time.mktime((2011, 7, 8, 9, 10, 12, 0, 0, -1))
    for text in ("first", "and another"):
        with open(os.path.join(drive_a, "DATED.TXT"), "w") as f:
            f.write(text)
        os.utime(f.name, (when, when))
        copy("A:DATED.TXT", "B:With a date.txt")
        copy("B:With a date.txt", "C:With a date.txt")
        copy("C:With a date.txt", "A:DATED2.TXT")
        for d in "BC":
            assert shown_date(f"{d}:With a date.txt") == "2011-07-08  09:10", d
        back = os.stat(os.path.join(drive_a, "DATED2.TXT")).st_mtime
        # An older tdfsd can't be told a date.
        assert back == when if long_a else back > when, back
    s.run_cmd('rm "B:With a date.txt" "C:With a date.txt" A:DATED2.TXT')


def check_unix(s: QemuSession, drive_a: str, long_a: bool) -> None:
    """LS, CP and RM between FAT, tdfsd and a user area."""
    def do(command: str, *wanted: str) -> None:
        out = s.run_cmd(command)
        lines = out.replace("\r", "").split("\n")[1:-1]
        assert lines == list(wanted), (command, out)

    def on_a(top: str) -> dict[str, bytes]:
        found = {}
        for where, _, names in os.walk(os.path.join(drive_a, top)):
            for name in names:
                with open(os.path.join(where, name), "rb") as f:
                    found[os.path.relpath(os.path.join(where, name), os.path.join(drive_a, top))] = f.read()
        return found

    files = {"ONE.TXT": b"one", "INNER/TWO.DAT": BIG, "INNER/DEEPER/THREE.TXT": b"", "INNER/DEEPER/FOUR": b"4" * 128}
    os.makedirs(os.path.join(drive_a, "UNIX/INNER/DEEPER"))
    for name, data in files.items():
        with open(os.path.join(drive_a, "UNIX", name), "wb") as f:
            f.write(data)
    do('cp -r UNIX "B:Copy of it"')
    do('ls "B:Copy of it"', "INNER/  ONE.TXT")
    do('cp UNIX/ONE.TXT "B:Copy of it/inner/A long name.txt"')
    do('cp -r "B:Copy of it/" C:"Second one"')
    do('ls C:"second one/Inner" "C:Second one/*.txt"',
       "C:second one/Inner:", "A long name.txt  DEEPER/  TWO.DAT", "", "ONE.TXT")
    refused = [] if long_a else ["cp: C:/Second one/INNER/A long name.txt: not copied, the other drive has only names of 8 and 3 characters"]
    do('cp -r "C:Second one" NEW', *refused)
    with_long = files | ({"INNER/A long name.txt": b"one"} if long_a else {})
    assert on_a("NEW") == with_long, on_a("NEW").keys()
    do('cp "C:Second one/INNER/A long name.txt" NEW/LONG.TXT')
    assert on_a("NEW") == with_long | {"LONG.TXT": b"one"}
    do('cp -r UNIX "B:Copy of it"')
    do('ls "B:Copy of it"', "INNER/  ONE.TXT  UNIX/")

    # A user area has no directories.
    do('cp C:"Second one/INNER/*" 7A:',
       "cp: C:/Second one/INNER/DEEPER: is a directory, not copied", *refused)
    do('cp -r UNIX 7A:', "cp: A:/UNIX: not copied, the other drive has no directories")
    assert on_a("7") == {"TWO.DAT": BIG} | ({"A long name.txt": b"one"} if long_a else {})
    do("ls 7A:", "A long name.txt  TWO.DAT" if long_a else "TWO.DAT")
    out = s.run_cmd("ls -l 7A: UNIX")
    assert re.search(r"-rw +50123  \S.{15}  TWO.DAT", out), out
    assert re.search(r"-rw +3  20\d\d-\d\d-\d\d \d\d:\d\d  ONE.TXT", out), out
    assert re.search(r"drw +-  \S.{15}  INNER/", out), out

    do('mkdir "B:Copy of it/many"')
    do('cp "B:Many files/*" "B:Copy of it/many"')
    out = s.run_cmd('ls "B:Copy of it/many"')
    assert sorted(re.findall(r"Number \d+ of the many files.txt", out)) == sorted(f"Number {i} of the many files.txt" for i in range(MANY)), out

    # What has to stay.
    do("cp -r UNIX UNIX/INNER/NEW", "cp: A:/UNIX: can't be copied into itself")
    do("cp UNIX/ONE.TXT UNIX", "cp: A:/UNIX/ONE.TXT: is the same file")
    do("cp UNIX/ONE.TXT E:UNIX")
    do("rm UNIX", "rm: A:/UNIX: is a directory, not deleted")
    do("rm -rf B: .. UNIX/.", "rm: B:: not deleted, name what is in it", "rm: ..: not deleted, name what is in it",
       "rm: UNIX/.: not deleted, name what is in it")
    do("ls > LIST.TXT", "ls: > < and | are not available yet")
    s.run_cmd("rm -i UNIX/ONE.TXT", expect_prompt=b"A:/UNIX/ONE.TXT delete (y/n)? ")
    s.proc.stdin.write(b"N")
    s.proc.stdin.flush()
    s.wait_for(b"0A}")
    assert on_a("UNIX") == files

    s.run_cmd('SET "B:Copy of it/ONE.TXT" ;+R')
    do('rm -r "B:Copy of it"', "rm: B:/Copy of it/ONE.TXT: read-only, not deleted")
    do('ls "B:Copy of it"', "ONE.TXT")
    do('rm -rf "B:Copy of it" "C:Second one" NEW UNIX 7A:* none')
    do('ls "B:Copy of it"', "ls: B:Copy of it: File not found")
    assert not os.path.exists(os.path.join(drive_a, "NEW")) and not os.path.exists(os.path.join(drive_a, "UNIX"))
    assert on_a("7") == {}


def check_written(disk: str, offset: int, wanted: dict[str, bytes | None], stage: str) -> None:
    os.mkdir(stage)
    run_tool(["mcopy", "-s", "-i", mtools_spec(disk, offset), "::New here", stage])
    top = os.path.join(stage, "New here")
    found: dict[str, bytes | None] = {}
    for where, dirs, names in os.walk(top):
        for name in dirs:
            found[os.path.relpath(os.path.join(where, name), top)] = None
        for name in names:
            with open(os.path.join(where, name), "rb") as f:
                found[os.path.relpath(os.path.join(where, name), top)] = f.read()
    assert found == wanted, (sorted(found.items()), sorted(wanted.items()))


def run_arch(tmp: str, label: str) -> None:
    arch, platform, elf_name, ext, qemu, tpamb = {
        "RV64": ("ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf", "R64", ["qemu-system-riscv64", "-machine", "virt"], 16),
        "RV32": ("ARCH_RV32", "PLAT_QEMU_VIRT", "tdos-rv32.elf", "R32", ["qemu-system-riscv32", "-machine", "virt", *rv32_bios_args()], 8),
        "X64": ("ARCH_X86_64", "PLAT_PC", "tdos-x64.elf", "X64", ["qemu-system-x86_64", "-no-reboot", *EXTRA_X64], 16),
    }[label]
    elf, bin_dir = build_fat_bundle(tmp, f"{label}FILES", arch, platform, elf_name,
                                    "0x80,(0x0101), 0x00,(0x0000), 0x01,(0x0000), 0x02,(0x0000), 0x80,(0x0101)", tpamb=tpamb)
    drive_a = os.path.join(tmp, f"{label}_a")
    os.mkdir(drive_a)
    for name in ("FILETST", "CD", "RMDIR", "MKDIR", "DRIVE", "TYPE", "USER", "COPY", "RENAME", "SET", "SHUTDOWN", "CLONG", "DO", "VER", "DELETE", "DIR", "MOUNT", "SHOW", "DUMP", "LS", "CP", "RM"):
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
        long_a = "DRIVE 31" in s.run_cmd("FILETST D A:")
        if not long_a:
            m.fails("D A:", "NotSupported")
        m.fails("D P:", "NoDrive")

        check_lines(s, drive_a, long_a)
        check_short_paths(s, drive_a)

        # Three times, so that nothing stays open.
        for _ in range(3):
            assert m.run("X B:")[-1] == "ALL RIGHT"

        # The current directory.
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
        out = s.run_cmd("COPY B:README.TXT 0A:NOT.TXT", expect_prompt=b"3A}")
        assert "File not found" in out, out
        s.run_cmd("0:", expect_prompt=b"0A}")
        out = s.run_cmd("DRIVE B:")
        assert "(FAT)" in out, out
        assert before == [sha256_file(d) for d in disks[1:]], "reading has changed a disk"

        for args in ("FILES B:", "FILES C:", "FILES D:", "SERVER A:" if long_a else "SHORT A:"):
            out = s.run_cmd("CLONG " + args)
            assert "ALL RIGHT" in out and "WRONG" not in out, out
        # Also from the drive itself, where getcwd shows the long names.
        s.run_cmd("B:", expect_prompt=b"B}")
        for _ in range(2):
            out = s.run_cmd("A:CLONG FILES B:", expect_prompt=b"B}")
            assert "ALL RIGHT" in out and "WRONG" not in out, out
        s.run_cmd("A:", expect_prompt=b"0A}")

        written = [check_writing(m, d) for d in "BCD"]
        check_dates(s, drive_a, long_a)
        check_unix(s, drive_a, long_a)
        s.run_cmd("SET C: ;+R")
        out = s.run_cmd("cp ONCE.TXT C:")
        assert "cp: C:: the drive is read-only" in out, out
        for command in ("N C:/x", "U C:/README.TXT", "R C:/README.TXT|C:/x", "M C:/x"):
            m.fails(command, "ReadOnlyDisk")
        s.run_cmd("SET C: ;-R")
        m.fails("R C:/README.TXT|B:/README.NEW", "OtherDrive")
        rows = m.run("F D:/All that is left")
        assert int(rows[0].split()[1]) > 1_000_000, rows
        m.fails("N D:/One more", "DiskFull")
        m.fails("M D:/A directory", "DiskFull")
        s.proc.stdin.write(b"SHUTDOWN\r")
        s.proc.stdin.flush()
        s.proc.wait(timeout=15.0)
    finally:
        s.close()
    for i, disk in enumerate(disks):
        offset = PART_LBA * 512 if i == 0 else 0
        fsck(disk, offset)
        check_written(disk, offset, written[i], os.path.join(tmp, f"{label}_{i}_out"))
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
