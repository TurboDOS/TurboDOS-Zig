#!/usr/bin/env python3
"""LOGON, LOGOFF and T-function 14, end to end in QEMU on RV64, RV32 and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_logon.py [rv64] [rv32] [x64]

ONLY=word runs the tests with that word in their name. Needs mkfs.fat and mcopy.
"""

import concurrent.futures
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_services  # noqa: E402
from run_services import ARCHS, expect  # noqa: E402
from run_sessions import ENV_WITH_SBIN, ROOT, ZIG, QemuSession, make_par  # noqa: E402
from run_terminals import do, holder  # noqa: E402

PROGRAMS = ["LOGON", "LOGOFF", "PTYTST", "SESSION", "SHUTDOWN", "VER", "USER", "TYPE", "DIR", "COPY", "DELETE",
            "RENAME", "CD", "MKDIR", "RMDIR", "SPIN", "WAITKEY"]
USERS = """; test users
Barbara, Shazam, 5, b:
JOE,,0P
CAROL,pw,7,,VER\\USER
OLDPW,x,
"""
ID = b"Enter user id: "
PASSWORD = b"Enter password: "
RETURN = b"Press RETURN to log on: "


class Machine(run_services.Machine):
    """Three kernels: LOGON on the console, an automatic user, and drive A: on a FAT disk."""

    def build_all(self) -> None:
        modules, self.elf_name, self.ext, _ = ARCHS[self.arch]
        remote, fat = "0x80,(0x0101)", "0x00,(0x0000)"
        self.elfs = {}
        for name, autusr, drives in (("console", "0xFF", f"{remote}, {remote}"),
                                     ("auto", "0x80", f"{remote}, {remote}"),
                                     ("fat", "0xFF", f"{fat}, {remote}")):
            gen = os.path.join(self.tmp, f"{name}.GEN")
            with open(gen, "w") as f:
                f.write(f"{modules}\nSTDSLAVE\nCONUART\nCKTVIO\nPTYMGR\nDISK_VIRTIO\nVFS_FAT32\n")
            with open(os.path.join(self.tmp, f"{name}.PAR"), "w") as f:
                f.write(make_par(drives, tpamb=8).replace("AUTUSR = 0x80", f"AUTUSR = {autusr}"))
            out = os.path.join(self.tmp, f"out-{name}")
            subprocess.run([ZIG, "build", f"-Dgen={gen}", "-p", out], cwd=ROOT, check=True)
            self.elfs[name] = os.path.join(out, "bin", self.elf_name)

    def build(self, par_extra: str, autusr: str = "0x80") -> str:
        return self.elfs[self.kernel]

    def begin(self, kernel: str, users: str | None = USERS, log: str | None = "") -> QemuSession:
        self.kernel = kernel
        self.users, self.log = users, log
        run_services.PROGRAMS = PROGRAMS
        return self.start({"PUBLIC.TXT": "FOR ALL\n", "PRIVATE.TXT": "USER 0 ONLY\n"})

    def devices(self) -> list[str]:
        """Fills the libraries of the users on drive A:, just before the machine starts."""
        os.setxattr(os.path.join(self.drive, "PUBLIC.TXT"), "user.turbodos.attr", b"\x10")
        lib = os.path.join(self.drive, "31")
        os.makedirs(lib)
        os.makedirs(os.path.join(self.drive, "5"))
        for name, text in (("USERID.SYS", self.users), ("SYSLOG.SYS", self.log)):
            if text is not None:
                with open(os.path.join(lib, name), "wb") as f:
                    f.write(text.replace("\n", "\r\n").encode())
        with open(os.path.join(self.drive, "5", "OWN.TXT"), "wb") as f:
            f.write(b"BARBARAS FILE\r\n")
        if self.kernel != "fat":
            return []
        img = os.path.join(self.tmp, "fat.img")
        with open(img, "wb") as f:
            f.truncate(64 << 20)
        subprocess.run(["mkfs.fat", "-F", "16", img], check=True, env=ENV_WITH_SBIN, stdout=subprocess.DEVNULL)
        files = [os.path.join(self.drive, f) for f in os.listdir(self.drive) if "." in f]
        files += [os.path.join(lib, f) for f in os.listdir(lib)]
        subprocess.run(["mcopy", "-i", img, *files, "::"], check=True)
        subprocess.run(["mmd", "-i", img, "::SUB"], check=True)
        subprocess.run(["mattrib", "-i", img, "+s", f"::VER.{self.ext}", f"::RENAME.{self.ext}",
                        f"::MKDIR.{self.ext}", f"::LOGOFF.{self.ext}", f"::CD.{self.ext}", f"::TYPE.{self.ext}"], check=True)
        dev = "virtio-blk-pci" if self.arch == "x64" else "virtio-blk-device"
        return ["-drive", f"if=none,id=d0,format=raw,file={img}", "-device", f"{dev},drive=d0"]

    def log_lines(self) -> list[str]:
        with open(os.path.join(self.drive, "31", "SYSLOG.SYS"), "rb") as f:
            data = f.read()
        assert len(data) % 64 == 0, data
        return [data[i:i + 62].decode() for i in range(0, len(data), 64)]


def raw(sess: QemuSession, keys: bytes, until: bytes, timeout: float = 25) -> str:
    sess.proc.stdin.write(keys)
    sess.proc.stdin.flush()
    return sess.wait_for(until, timeout).decode("latin1")


def log_on(sess: QemuSession, name: str, password: str | None, prompt: bytes, activity: str | None = "Test") -> str:
    out = sess.run_cmd(name, PASSWORD) if password is not None else ""
    typed = password if password is not None else name
    if activity is not None:
        out += sess.run_cmd(typed, b"Enter activity: ")
        typed = activity
    return out + sess.run_cmd(typed, prompt)


def test_console(m: Machine) -> None:
    """The first user of the console and what they may do."""
    sess = m.begin("console", log="\x1a" * 5)
    try:
        expect(sess.wait_for(ID).decode(), "System log on")
        expect(sess.run_cmd("nobody", ID), "Invalid user id")
        expect(sess.run_cmd("OLDPW", ID), "Invalid user id")  # its line is wrong
        assert "wrong" not in sess.run_cmd("barbara", PASSWORD) + (out := sess.run_cmd("wrong", PASSWORD)), out
        expect(out, "Incorrect password")
        out = raw(sess, b"shxx\x08\x7fazam\r", b"Enter activity: ")
        assert "azam" not in out, out
        expect(sess.run_cmd("Payroll", b"5B}"), "Payroll")

        five = b"5B}"
        expect(sess.run_cmd("USER", five), "Current user: 5")
        for cmd in ("USER 0", "0:", "0A:"):
            out = expect(sess.run_cmd(cmd, b"}"), "Privileged users only")
            sess.run_cmd("B:", five)
        expect(sess.run_cmd("TYPE A:OWN.TXT", five), "BARBARAS FILE")
        expect(sess.run_cmd("TYPE A:PUBLIC.TXT", five), "FOR ALL")
        expect(sess.run_cmd("TYPE A:PRIVATE.TXT", five), "File not found")
        for name in ("USERID.SYS", "SYSLOG.SYS"):
            expect(sess.run_cmd(f"TYPE A:{name}", five), "File not found")
        # The user number in a name never leads to the wrong files.
        expect(sess.run_cmd("DELETE 0A:OWN.TXT ;N", five), "Invalid user number")
        expect(sess.run_cmd("RENAME 0A:OWN.TXT X.TXT", five), "Invalid user number")
        expect(sess.run_cmd("COPY 31A:USERID.SYS A:STOLEN.TXT", five), "Invalid user number")
        expect(sess.run_cmd("COPY A:OWN.TXT 0A:NEW.TXT", five), "Invalid user number")
        expect(sess.run_cmd("MKDIR A:NEWDIR", five))
        expect(sess.run_cmd("SHUTDOWN", five), "Shutdown failed")
        expect(sess.run_cmd("LOGON", five), "You are logged on")
        files = set(os.listdir(m.drive))
        assert "PRIVATE.TXT" in files and not {"NEWDIR", "NEW.TXT", "newdir", "new.txt"} & files, files
        assert os.listdir(os.path.join(m.drive, "5")) == ["OWN.TXT"]

        # A program that logs its user off gets nothing out of it.
        out = sess.run_cmd("PTYTST AFTER", ID)
        expect(out, "LOGOFF true LOGON false", "USERID  SYS 255 255 255", "SYSLOG  SYS 0 0 255", "PUBLIC  TXT 255 255 255")
        expect(out, "READ 255 255 NOTHING", "DO 255")
        assert "TurboDOS" not in out, out
        log_on(sess, "barbara", "shazam", five, "Payroll")
        out = sess.run_cmd("PTYTST MAKEDIR", five)
        assert not [f for f in os.listdir(m.drive) if f.upper().startswith("DIR") and "." not in f], out

        # The rest of the line does not run for the next user.
        out = sess.run_cmd("LOGOFF\\VER", ID)
        assert "TurboDOS" not in out, out
        log_on(sess, "joe", None, b"0A}", "")
        expect(sess.run_cmd("USER 5", b"5A}"))
        expect(sess.run_cmd("USER 0"))
        # The current directory is not for the next user.
        sess.run_cmd("PTYTST MAKEDIR")
        sess.run_cmd("CD DIRP", b"0A/DIRP}")
        sess.run_cmd("LOGOFF", ID)
        log_on(sess, "joe", None, b"0A}")
        # A new session has nobody logged on.
        sess.run_cmd("SESSION NEW ;S", ID)
        out = log_on(sess, "CAROL", "pw", b"7A}")
        out += sess.run_cmd("", b"7A}")
        expect(out, "TurboDOS", "Current user: 7")
        lines = m.log_lines()
        assert re.fullmatch(r"\d\d [A-Z][a-z]{2} \d\d\d\d:\d\d:\d\dBARBARA 05 ON Payroll {24}", lines[0]), lines
        del lines[1]
        assert lines[1].endswith(" " * 8 + "05 OFF--------   LOG  OFF   ---------"), lines
        assert [x[17:31] for x in lines[2:]] == ["JOE     00 ON ", "        00 OFF", "JOE     00 ON ", "CAROL   07 ON "], lines
        sess.run_cmd("LOGOFF", ID)
        log_on(sess, "joe", None, b"0A}")
        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.wait(timeout=20)
    finally:
        sess.close()


def test_leaving(m: Machine) -> None:
    """Nobody gets past LOGON, and it can always be tried again."""
    sess = m.begin("console", log=None)
    try:
        sess.wait_for(ID)
        raw(sess, b"\x03", RETURN)
        sess.run_cmd("VER", ID)  # only RETURN counts
        raw(sess, b"bar\x13", b"\x07")  # Ctrl-S Ctrl-C, the attention key
        out = raw(sess, b"\x03", RETURN)
        raw(sess, b"\x03", RETURN)
        sess.run_cmd("", ID)
        out = ""
        for name in ("x", "toolongname", "a\tb", ";"):
            out += sess.run_cmd(name, ID)
        out += sess.run_cmd("y", RETURN)
        expect(out, "Unable to log on")
        assert out.count("Invalid user id") == 5 and "}" not in out, out
        # Without a log there is no question about the activity.
        sess.run_cmd("", ID)
        log_on(sess, "barbara", "shazam", b"5B}", None)
        sess.run_cmd("LOGOFF", ID)
        # No file of users.
        users = os.path.join(m.drive, "31", "USERID.SYS")
        os.rename(users, users + "X")
        expect(sess.run_cmd("joe", RETURN), "Unable to log on")
        os.rename(users + "X", users)
        sess.run_cmd("", ID)
        # LOGON itself is missing. It can also be in the library of user 31.
        logon = os.path.join(m.drive, f"LOGON.{m.ext}")
        shutil.move(logon, logon + "X")
        raw(sess, b"\x03", RETURN)
        expect(sess.run_cmd("", RETURN), "not found")
        shutil.move(logon + "X", os.path.join(m.drive, "31", f"LOGON.{m.ext}"))
        sess.run_cmd("", ID)
        log_on(sess, "joe", None, b"0A}", None)
    finally:
        sess.close()


def test_terminal(m: Machine) -> None:
    """Sessions of pseudo terminals that begin with LOGON, beside an automatic user."""
    sess = m.begin("auto", log=None)
    try:
        sess.wait_for(b"0A}")
        expect(sess.run_cmd("LOGON"), "You are logged on")
        sess.run_cmd("LOGOFF")  # the automatic user is back
        expect(sess.run_cmd("USER"), "Current user: 0")
        sess.run_cmd("MKDIR SUB")
        sess.run_cmd("CD SUB", b"0A/SUB}")
        sess.run_cmd("LOGOFF", b"0A}")
        sess.run_cmd("CD SUB", b"0A/SUB}")
        sess.run_cmd("MKDIR DIR2", b"0A/SUB}")
        holder(sess)
        # Each session has its own directory.
        for _ in range(2):
            do(sess, "S", "STARTED 11")
            do(sess, "X 11 0A}")
            do(sess, "W 11 CD SUB/DIR2~r")
            do(sess, "X 11 0A/SUB/DIR2}")
            do(sess, "W 11 CD~r")
            do(sess, "X 11 A:/SUB/DIR2")
            do(sess, "E 11")
            do(sess, "X 11 NEVER", "Ended <<")
            do(sess, "R 11")
        do(sess, "S LOGON", "STARTED 11")
        do(sess, "X 11 id:", "System log on")
        do(sess, "I 11", "UP 1", "FLAGS 4")
        do(sess, "W 11 barbara~r")
        do(sess, "X 11 word:")
        do(sess, "W 11 shazam~r")
        do(sess, "X 11 5B}")
        do(sess, "I 11", "USER 5 FLAGS 0", "NAME BARBARA")
        do(sess, "W 11 SHUTDOWN~r")
        do(sess, "X 11 5B}", "Shutdown failed")
        do(sess, "W 11 LOGOFF~r")
        do(sess, "X 11 NEVER", "Ended <<")
        do(sess, "R 11")
        # It ends as well when nobody has logged on.
        do(sess, "S LOGON", "STARTED 11")
        do(sess, "X 11 id:")
        do(sess, "E 11")
        do(sess, "X 11 NEVER", "Ended <<")
        do(sess, "R 11")
        do(sess, "S LOGON", "STARTED 11")
        for _ in range(5):
            do(sess, "X 11 id:")
            do(sess, "W 11 nobody~r")
        do(sess, "X 11 NEVER", "Unable to log on", "Ended <<")
        do(sess, "R 11")
        # The program has checked the user. The session still ends with the log-off.
        do(sess, "S 5 0 JOHN", "STARTED 11")
        do(sess, "X 11 5A}")
        do(sess, "W 11 LOGOFF~r")
        do(sess, "X 11 NEVER", "Ended <<")
        # Nothing of this has moved the console out of its directory.
        sess.run_cmd("Q", b"0A/SUB}")
        expect(sess.run_cmd("CD", b"0A/SUB}"), "A:/SUB")
    finally:
        sess.close()


def test_fat(m: Machine) -> None:
    """Everything on a FAT disk, which has only user 0."""
    sess = m.begin("fat")
    try:
        sess.wait_for(ID)
        sess.run_cmd("barbara", PASSWORD)
        sess.run_cmd("shazam", b"Enter activity: ")
        sess.run_cmd("One", b"5B}")
        sess.run_cmd("A:", b"\nA}")
        expect(sess.run_cmd("VER", b"\nA}"), "TurboDOS")
        for name in ("USERID.SYS", "PRIVATE.TXT"):
            expect(sess.run_cmd(f"TYPE {name}", b"\nA}"), "File not found")
        out = sess.run_cmd("RENAME PRIVATE.TXT MINE.TXT", b"\nA}")
        assert "renamed" not in out, out
        sess.run_cmd("MKDIR MYDIR", b"\nA}")
        # LOGON and its files are not looked for in this directory.
        sess.run_cmd("CD SUB", b"\nA/SUB}")
        sess.run_cmd("LOGOFF", ID)
        sess.run_cmd("joe", b"Enter activity: ")
        sess.run_cmd("Two", b"\nA}")
        out = expect(sess.run_cmd("DIR PR*", b"\nA}"), "PRIVATE") + sess.run_cmd("DIR M*", b"\nA}")
        assert "MYDIR" not in out and "MINE" not in out, out
        sess.run_cmd("LOGOFF", ID)
        sess.run_cmd("joe", b"Enter activity: ")
        sess.run_cmd("Three", b"\nA}")
        out = sess.run_cmd("TYPE SYSLOG.SYS", b"\nA}")
        assert re.findall(r"\d\d:\d\d:\d\d(.{8})(\d\d) (ON |OFF)", out) == [
            ("BARBARA ", "05", "ON "), ("JOE     ", "00", "ON "), (" " * 8, "00", "OFF"), ("JOE     ", "00", "ON "),
        ], out
    finally:
        sess.close()


TESTS = (test_console, test_leaving, test_terminal, test_fat)


def run_arch(arch: str, tmp: str, only: str) -> int:
    machine = Machine(arch, tmp)
    machine.build_all()
    failed = 0
    for test in TESTS:
        if only not in test.__name__:
            continue
        start = time.monotonic()
        try:
            test(machine)
            print(f"{arch} {test.__name__}: PASS ({time.monotonic() - start:.0f} s)", flush=True)
        except Exception as err:  # noqa: BLE001 - report it and go on with the next test
            line = err.__traceback__.tb_next.tb_lineno
            print(f"{arch} {test.__name__}: FAIL in line {line}: {type(err).__name__} {err}", flush=True)
            failed += 1
    return failed


def main() -> int:
    only = os.environ.get("ONLY", "")
    archs = [a.lower() for a in sys.argv[1:]] or list(ARCHS)
    for arch in archs:
        if arch not in ARCHS:
            raise SystemExit(f"Unknown architecture {arch!r} (rv64, rv32 or x64)")
    with tempfile.TemporaryDirectory(prefix="tdos-logon-") as tmp:
        with concurrent.futures.ThreadPoolExecutor() as pool:
            failed = sum(pool.map(lambda a: run_arch(a, tmp, only), archs))
    print(f"{failed} FAILED" if failed else f"ALL LOGON TESTS PASSED ({', '.join(archs)})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
