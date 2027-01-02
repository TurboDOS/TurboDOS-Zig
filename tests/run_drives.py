#!/usr/bin/env python3
"""The drives, user areas and search drive of each session (module DRVTBL), end to end in
QEMU on RV64, RV32 and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_drives.py [rv64] [rv32] [x64]

The program DRVTST makes the calls and is also the LOGON of this test. Needs mkfs.fat and
mtype (mtools).
"""

import concurrent.futures
import os
import select
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_services  # noqa: E402
from run_services import ARCHS, expect, shutdown  # noqa: E402
from run_sessions import ENV_WITH_SBIN, ROOT, ZIG, QemuSession, has_longname, make_par  # noqa: E402

run_services.PROGRAMS = ["DRVTST", "SESSION", "SHUTDOWN", "VER", "USER", "TYPE", "DIR", "CD", "DO", "MOUNT"]
ASK = b"USER? "
REFUSED = "SET 1, OWN 1, AREAS 1, SEARCH 1, MACHINE 1, START 1"
GONE = REFUSED.replace("1", "FF")  # no T-41 at all for a program that has logged its user off


class Machine(run_services.Machine):
    """A: and C: are two directories of the server, B: is a FAT disk, D: is not assigned."""

    def build(self, par_extra: str, autusr: str = "0x80") -> str:
        modules, elf, self.ext, _ = ARCHS[self.arch]
        gen = os.path.join(self.tmp, "DRV.GEN")
        with open(gen, "w") as f:
            f.write(f"{modules}\nSTDSLAVE\nCONUART\nCKTVIO\nDISK_VIRTIO\nVFS_FAT32\n")
        with open(os.path.join(self.tmp, "DRV.PAR"), "w") as f:
            f.write(make_par("0x80,(0x0101), 0x00,(0x0000), 0x81,(0x0101)", tpamb=8).replace(
                "AUTUSR = 0x80", f"AUTUSR = {autusr}"))
        out = os.path.join(self.tmp, "out")
        subprocess.run([ZIG, "build", f"-Dgen={gen}", "-p", out], cwd=ROOT, check=True)
        return os.path.join(out, "bin", elf)

    def devices(self) -> list[str]:
        """Fills the drives, just before the machine starts."""
        shutil.copy(os.path.join(self.drive, f"DRVTST.{self.ext}"), os.path.join(self.drive, f"LOGON.{self.ext}"))
        other = os.path.join(self.tmp, "other")
        os.makedirs(os.path.join(other, "SUB"))
        os.makedirs(os.path.join(self.drive, "3"))
        for path, text in ((self.drive, "FIRST DIRECTORY"), (other, "SECOND DIRECTORY"),
                           (os.path.join(other, "SUB"), "BELOW THE SECOND"),
                           (os.path.join(self.drive, "3"), "LIBRARY OF USER 3")):
            file = os.path.join(path, "WHO.TXT")
            with open(file, "w") as f:
                f.write(text + "\r\n")
            os.setxattr(file, "user.turbodos.attr", b"\x10")
        with open(os.path.join(other, "T.DO"), "w") as f:
            f.write("DRVTST SET D FF 0000\r\nDRVTST SET C FF 0000\r\n")
        self.img = os.path.join(self.tmp, "b.img")
        with open(self.img, "wb") as f:
            f.truncate(16 << 20)
        subprocess.run(["mkfs.fat", "-F", "16", self.img], check=True, env=ENV_WITH_SBIN, stdout=subprocess.DEVNULL)
        dev = "virtio-blk-pci" if self.arch == "x64" else "virtio-blk-device"
        return ["-drive", f"if=none,id=d0,format=raw,file={self.img}", "-device", f"{dev},drive=d0"]


def log_on(sess: QemuSession, key: bytes, prompt: bytes = b"0A}") -> str:
    """The answer for LOGON, one key."""
    sess.proc.stdin.write(key)
    sess.proc.stdin.flush()
    return sess.wait_for(prompt).decode("latin1")


def settle(sess: QemuSession) -> None:
    """Leaves out what comes now, up to the prompt that waits."""
    time.sleep(0.5)
    sess.buf.clear()
    while select.select([sess.proc.stdout], [], [], 0)[0] and os.read(sess.proc.stdout.fileno(), 4096):
        pass


def go(sess: QemuSession, number: int) -> None:
    """To another session, which shows its last lines again."""
    sess.proc.stdin.write(b"\x13%d" % number)
    sess.proc.stdin.flush()
    sess.wait_for(b"[Session %d]" % number)
    settle(sess)


def test_sessions(m: Machine, sess: QemuSession) -> None:
    """Each session has its own drives, and only the machine's table is for all."""
    sess.wait_for(ASK)
    expect(log_on(sess, b"P"), "LOGON true")
    expect(sess.run_cmd("DRVTST SHOW"), "A=80:0101 B=00:0000 C=81:0101 D=FF:", "AREAS 0 SEARCH FF")
    expect(sess.run_cmd("DRVTST SET D 81 0101"), "SET 0")
    expect(sess.run_cmd("TYPE D:WHO.TXT"), "SECOND DIRECTORY")
    # The same letter, another place. The directory of the old one is left.
    sess.run_cmd("CD D:SUB")
    expect(sess.run_cmd("TYPE D:WHO.TXT"), "BELOW THE SECOND")
    expect(sess.run_cmd("DRVTST SET D 80 0101"), "SET 0")
    expect(sess.run_cmd("TYPE D:WHO.TXT"), "FIRST DIRECTORY")
    expect(sess.run_cmd("DRVTST SET D 81 0101"), "SET 0")
    expect(sess.run_cmd("TYPE D:WHO.TXT"), "SECOND DIRECTORY")
    for wrong in ("B 80 0101", "B 01 0000", "B 00 0001", "D 05 0000", "D 90 0101"):
        expect(sess.run_cmd(f"DRVTST SET {wrong}"), "SET 3")
    for wrong in ("B 80 0101", "B FF 0000"):
        expect(sess.run_cmd(f"DRVTST MACHINE {wrong}"), "MACHINE 3")

    sess.run_cmd("SESSION NEW ;S", ASK)
    expect(log_on(sess, b"P"), "LOGON true")
    expect(sess.run_cmd("DRVTST SHOW"), "C=81:0101 D=FF:")
    expect(sess.run_cmd("DRVTST SET C FF 0000"), "SET 0")
    out = sess.run_cmd("TYPE C:WHO.TXT")
    assert "SECOND" not in out, out
    go(sess, 1)
    expect(sess.run_cmd("TYPE C:WHO.TXT"), "SECOND DIRECTORY")

    # The machine's table is for sessions that begin later.
    expect(sess.run_cmd("DRVTST MACHINE D 80 0101"), "MACHINE 0")
    expect(sess.run_cmd("DRVTST SHOW"), "D=81:0101")
    go(sess, 2)
    expect(sess.run_cmd("DRVTST SHOW"), "D=FF:")
    sess.run_cmd("SESSION NEW ;S", ASK)
    expect(log_on(sess, b"P"), "LOGON true")
    expect(sess.run_cmd("TYPE D:WHO.TXT"), "FIRST DIRECTORY")
    expect(sess.run_cmd("DRVTST START"), "START 0")
    expect(sess.run_cmd("DRVTST SHOW"), "D=80:0101")
    expect(sess.run_cmd("DRVTST OWN"), "OWN 0")
    expect(sess.run_cmd("DRVTST SHOW"), "D=FF:")
    go(sess, 1)


def test_commands(m: Machine, sess: QemuSession) -> None:
    """MOUNT changes the drives, and DIR says where they are. Both are C sources shared with the Z80 and the 8086."""
    sess.run_cmd("MOUNT RESTORE")
    expect(sess.run_cmd("MOUNT DISPLAY"), "A: remote 0101 A:", "B: local", "C: remote 0101 B:", "D: offline", "P: offline")
    expect(sess.run_cmd("MOUNT D: AS B: ON B1"), "D: remote 0101 B:, TDFSD, ", "K free")
    expect(sess.run_cmd("TYPE D:WHO.TXT"), "SECOND DIRECTORY")
    expect(sess.run_cmd("DIR D:SUB"), "Directory of D:/SUB       TDFSD  remote 0101 B:", " 18   WHO.TXT", "1 FILE 2K, ")
    expect(sess.run_cmd("DIR B:"), "Directory of B:/          FAT    local", "No file")
    expect(sess.run_cmd("MOUNT D: OFFLINE"), "D: offline")
    expect(sess.run_cmd("DIR D:"), "Invalid drive")
    expect(sess.run_cmd("MOUNT B: AS A: ON 0101"), "That is a local drive")
    expect(sess.run_cmd("MOUNT D: AS A: ON 01G1"), "Invalid node")
    expect(sess.run_cmd("MOUNT D: AS A: ON B"), "Invalid node")
    expect(sess.run_cmd("MOUNT D: AS A:"), "MOUNT DISPLAY")
    expect(sess.run_cmd("MOUNT D: AS A: ON 0101 ;M"), "D: remote 0101 A:")
    expect(sess.run_cmd("MOUNT DISPLAY"), "D: offline")
    expect(sess.run_cmd("MOUNT RESTORE"), "Drives as the machine's")
    expect(sess.run_cmd("MOUNT DISPLAY"), "D: remote 0101 A:")
    expect(sess.run_cmd("MOUNT RESTORE ;M"), "Drives as at the start")
    sess.run_cmd("MOUNT RESTORE")


def test_list(m: Machine, sess: QemuSession) -> None:
    """DIR sorts, adds up, stops at a full screen and goes to a user area."""
    many = os.path.join(m.tmp, "other", "MANY")
    os.makedirs(os.path.join(many, "ZDIR"))
    for i in reversed(range(150)):
        with open(os.path.join(many, f"F{i:03}.X"), "wb") as f:
            f.write(b"x" * (3000 if i == 7 else 1))
    os.utime(os.path.join(many, "F007.X"), (1766000000, 1766000000))
    more = b"<CR> to Continue "
    first = sess.run_cmd("DIR C:MANY", more)
    lines = first.replace("\r", "").split("\n")
    at = next(i for i, line in enumerate(lines) if line.endswith("    <DIR>          ZDIR"))
    shown = time.strftime("%Y-%m-%d  %H:%M", time.localtime(1766000000))
    assert lines[at + 8] == f"{shown}           3,000   F007.X", lines[at + 8]
    assert len(lines) == at + 20, first
    rest = first
    for page in range(7):
        sess.proc.stdin.write(b"\r")
        sess.proc.stdin.flush()
        rest = sess.wait_for(more if page < 6 else b"0A}").decode("latin1")
    expect(rest, "  F149.X", "1 SUBDIRECTORY, 150 FILES 302K, ", "K free")
    sess.run_cmd("DIR C:MANY", more)
    sess.proc.stdin.write(b"\x03")
    sess.proc.stdin.flush()
    out = sess.wait_for(b"0A}").decode("latin1")
    assert "F149" not in out and " FILES " not in out, out
    expect(sess.run_cmd("DIR C:MANY/F007.X ;D"), f"{shown}           3,000   F007.X", "1 FILE 4K, ")
    os.chmod(os.path.join(many, "F008.X"), 0o444)
    expect(sess.run_cmd("DIR C:MANY/F008.X"), "               1 R F008.X")
    # A user area has no directories. Its files are shown one a line too, but with an older tdfsd,
    # which tells no dates of them, in the columns of a CP/M drive
    long = has_longname()
    expect(sess.run_cmd("DIR 3A:"), "Directory of A: user 3 ", "   WHO.TXT" if long else "WHO     .TXT    2K")
    area = os.path.join(m.tmp, "other", "4")
    os.mkdir(area)
    for i in range(150):
        with open(os.path.join(area, f"F{i:03}.X"), "wb") as f:
            f.write(b"x" * (3000 if i == 7 else 1))
    os.utime(os.path.join(area, "F007.X"), (1766000000, 1766000000))
    first = sess.run_cmd("DIR 4C:", more)
    lines = first.replace("\r", "").split("\n")
    at = next(i for i, line in enumerate(lines) if "F000" in line)
    if long:
        assert lines[at + 7] == f"{shown}           3,000   F007.X", lines[at + 7]
    else:
        expect(lines[at], "F000    .X      2K  F019    .X      2K  F038    .X      2K  F057    .X      2K")
        expect(lines[at + 7], "F007    .X      4K")
        assert len(lines) == at + 20, first
    rest = first
    for page in range(7 if long else 1):
        sess.proc.stdin.write(b"\r")
        sess.proc.stdin.flush()
        rest = sess.wait_for(more if long and page < 6 else b"0A}").decode("latin1")
    expect(rest, "  F149.X" if long else "F149    .X  ", "150 FILES 302K, ")
    expect(sess.run_cmd("DIR A:3"), "No file")
    expect(sess.run_cmd("DIR 40A:"), "Invalid user number")
    # 3 is a user area and not listed; the others only look like one. A file of 1,000K or more keeps its blank
    other = os.path.join(m.tmp, "other")
    names = ("3", "3.TXT", "10.D", "01")
    for name in names:
        os.mkdir(os.path.join(other, name))
    with open(os.path.join(other, "BIG.DAT"), "wb") as f:
        f.truncate(1200 * 1024)
    out = sess.run_cmd("DIR C:")
    listed = [line[36:] for line in out.replace("\r", "").split("\n") if "<DIR>" in line]
    assert {"01", "10.D", "3.TXT"} <= set(listed) and "3" not in listed, out
    expect(out, "       1,228,800   BIG.DAT")
    for name in names:
        os.rmdir(os.path.join(other, name))
    os.remove(os.path.join(other, "BIG.DAT"))


def test_do_file(m: Machine, sess: QemuSession) -> None:
    """The drive of a running do-file stays, other drives can change."""
    expect(sess.run_cmd("DRVTST SET D 81 0101"), "SET 0")
    sess.run_cmd("DO D:T.DO", b"SET 4, ")
    sess.wait_for(b"SET 0, ")
    settle(sess)
    expect(sess.run_cmd("DRVTST SHOW"), "C=FF:", "D=81:0101")
    expect(sess.run_cmd("DRVTST OWN"), "OWN 0")


def test_search(m: Machine, sess: QemuSession) -> None:
    c = b"0C}"
    sess.run_cmd("C:", c)
    expect(sess.run_cmd("VER", c), "TurboDOS")
    expect(sess.run_cmd("A:DRVTST SEARCH 0", c), "SEARCH 0")
    out = sess.run_cmd("VER", c)
    assert "TurboDOS" not in out, out
    expect(sess.run_cmd("A:DRVTST SEARCH 1", c), "SEARCH 0")
    expect(sess.run_cmd("VER", c), "TurboDOS")
    expect(sess.run_cmd("A:DRVTST SEARCH 11", c), "SEARCH 3")
    sess.run_cmd("A:")


def test_user(m: Machine, sess: QemuSession) -> None:
    """LOGON limits a normal user, who can't change that, and the log-off ends it."""
    expect(sess.run_cmd("DRVTST OFF", ASK), "LOGOFF true", GONE)
    five = b"5A}"
    expect(log_on(sess, b"N", five), "SET 0, AREAS 0, SEARCH 0, LOGON true", REFUSED)
    expect(sess.run_cmd("DRVTST TRY", five), REFUSED)
    expect(sess.run_cmd("DRVTST SHOW", five), "C=FF:0000 D=FF:", "AREAS 3 5 SEARCH 1")
    expect(sess.run_cmd("MOUNT RESTORE", five), "Only a privileged user can change drives")
    expect(sess.run_cmd("DIR 7A:", five), "Non-privileged user")
    out = sess.run_cmd("TYPE C:WHO.TXT", five)
    assert "SECOND" not in out, out
    for number in (0, 7, 31):
        expect(sess.run_cmd(f"USER {number}", b"}"), "Privileged users only")
    sess.run_cmd("USER 3", b"3A}")
    expect(sess.run_cmd("TYPE WHO.TXT", b"3A}"), "LIBRARY OF USER 3")
    sess.run_cmd("USER 5", five)
    expect(sess.run_cmd("DRVTST OFF", ASK), "LOGOFF true", GONE)
    expect(log_on(sess, b"P"), "LOGON true")
    expect(sess.run_cmd("DRVTST SHOW"), "C=81:0101", "AREAS 0 SEARCH FF")


def test_buffers(m: Machine, sess: QemuSession) -> None:
    """What a program has written still reaches a local disk that its session takes offline."""
    expect(sess.run_cmd("DRVTST KEEP B:KEPT.DAT"), "KEPT 0")
    out = sess.run_cmd("DIR B:")
    assert "KEPT" not in out.replace("DIR B:", ""), out
    shutdown(sess)
    data = subprocess.run(["mtype", "-i", m.img, "::KEPT.DAT"], check=True, capture_output=True).stdout
    assert data == b"W" * 1024, data


TESTS = (test_sessions, test_commands, test_list, test_do_file, test_search, test_user, test_buffers)


def run_arch(arch: str, tmp: str) -> int:
    """One machine for all tests, which go on from each other."""
    machine = Machine(arch, tmp)
    machine.conf_extra = f"drive B = {os.path.join(machine.tmp, 'other')}\n"
    sess = None
    try:
        sess = machine.start({}, "0xFF")
        for test in TESTS:
            start = time.monotonic()
            test(machine, sess)
            print(f"{arch} {test.__name__}: PASS ({time.monotonic() - start:.0f} s)", flush=True)
        return 0
    except Exception as err:  # noqa: BLE001 - report it and let the other machines go on
        line = err.__traceback__.tb_next.tb_lineno
        print(f"{arch}: FAIL in line {line}: {type(err).__name__} {err}", flush=True)
        return 1
    finally:
        if sess:
            sess.close()


def main() -> int:
    archs = [a.lower() for a in sys.argv[1:]] or list(ARCHS)
    for arch in archs:
        if arch not in ARCHS:
            raise SystemExit(f"Unknown architecture {arch!r} (rv64, rv32 or x64)")
    with tempfile.TemporaryDirectory(prefix="tdos-drives-") as tmp:
        with concurrent.futures.ThreadPoolExecutor() as pool:
            failed = sum(pool.map(lambda a: run_arch(a, tmp), archs))
    print(f"{failed} FAILED" if failed else f"ALL DRIVE TESTS PASSED ({', '.join(archs)})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
