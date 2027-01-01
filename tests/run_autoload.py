#!/usr/bin/env python3
"""COLDSTRT.AUT, WARMSTRT.AUT and AUTOLOAD, end to end in QEMU on RV64, RV32 and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_autoload.py [rv64] [rv32] [x64]

ONLY=word runs the tests with that word in their name. Needs mkfs.fat and mcopy.
"""

import concurrent.futures
import os
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_services  # noqa: E402
from run_logon import ID  # noqa: E402
from run_services import ARCHS, expect, services  # noqa: E402
from run_sessions import ENV_WITH_SBIN, ROOT, ZIG, QemuSession, make_par  # noqa: E402

run_services.PROGRAMS = ["AUTOLOAD", "RENAME", "VER", "USER", "SVCTST", "SESSION", "SERVICE", "DO", "DIR", "TYPE",
                         "DELETE", "LOGON", "LOGOFF"]
PROMPT = b"0A}"
GO_ON = b"Press RETURN to go on, or Ctrl-C for the prompt: "
GO_ON_USER = b"Press RETURN to go on: "


class Machine(run_services.Machine):
    """Four kernels: the normal one, one that asks who it is, one with other names, and
    one with drive A: on a FAT disk."""

    def build_all(self) -> None:
        modules, elf, self.ext, _ = ARCHS[self.arch]
        self.elfs = {}
        for name, autusr, extra in (("fat", "0x80", ""), ("auto", "0x80", 'SVCFN = 0,"SERVICES","SYS"\n'), ("logon", "0xFF", ""),
                                    ("names", "0x80", 'COLDFN = 1,"START","TXT"\nLDWARM = 0\n')):
            gen = os.path.join(self.tmp, f"{name}.GEN")
            with open(gen, "w") as f:
                f.write(f"{modules}\nSTDSLAVE\nCONUART\nCKTVIO\nSVCMGR\nDISK_VIRTIO\nVFS_FAT32\n")
            with open(os.path.join(self.tmp, f"{name}.PAR"), "w") as f:
                f.write(make_par("0x00,(0x0000)" if name == "fat" else "0x80,(0x0101)", tpamb=8).replace("AUTUSR = 0x80", f"AUTUSR = {autusr}") + extra)
            out = os.path.join(self.tmp, f"out-{name}")
            subprocess.run([ZIG, "build", f"-Dgen={gen}", "-p", out], cwd=ROOT, check=True)
            self.elfs[name] = os.path.join(out, "bin", elf)

    def build(self, par_extra: str, autusr: str = "0x80") -> str:
        return self.elfs[self.kernel]

    def begin(self, files: dict[str, bytes], kernel: str = "auto") -> QemuSession:
        self.kernel, self.files = kernel, files
        return self.start({"SERVICES.SYS": "S,,SVCTST SLEEP\n"})

    def program(self, name: str) -> bytes:
        with open(os.path.join(os.path.dirname(self.elfs["auto"]), f"{name}.{self.ext}"), "rb") as f:
            return f.read()

    def devices(self) -> list[str]:
        for name, data in self.files.items():
            path = os.path.join(self.drive, name)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "wb") as f:
                f.write(data)
        if self.kernel != "fat":
            return []
        img = os.path.join(self.tmp, "fat.img")
        with open(img, "wb") as f:
            f.truncate(64 << 20)
        subprocess.run(["mkfs.fat", "-F", "16", img], check=True, env=ENV_WITH_SBIN, stdout=subprocess.DEVNULL)
        files = [os.path.join(self.drive, f) for f in os.listdir(self.drive)]
        subprocess.run(["mcopy", "-i", img, *files, "::"], check=True)
        dev = "virtio-blk-pci" if self.arch == "x64" else "virtio-blk-device"
        return ["-drive", f"if=none,id=d0,format=raw,file={img}", "-device", f"{dev},drive=d0"]


def key(sess: QemuSession, keys: bytes, until: bytes) -> str:
    sess.proc.stdin.write(keys)
    sess.proc.stdin.flush()
    return sess.wait_for(until).decode("latin1")


def test_cold(m: Machine) -> None:
    """Commands at the start, once, and only in the first session."""
    sess = m.begin({"COLDSTRT.AUT": b"VER\r\nSVCTST KEY\r\n\r\nUSER\r\n" + b"\x1a" * 40})
    try:
        out = sess.wait_for(b"SVCTST KEY 0\r\n").decode()
        expect(out, "Link up", "BDOS=")
        assert "}" not in out, out  # no prompt before
        out = expect(key(sess, b"x", PROMPT), "GOT 120", "Current user: 0")  # the keyboard is the user's
        assert "BDOS=" not in expect(sess.run_cmd("SESSION NEW ;S"), "Session 2 ready")
        assert services(sess)["S"][0] == "running"

        # AUTOLOAD makes such a file.
        expect(sess.run_cmd("AUTOLOAD"), "Usage")
        expect(sess.run_cmd("AUTOLOAD VER|USER | DIR *.SYS"), "Auto load file created")
        with open(os.path.join(m.drive, "AUTOLOAD.AUT"), "rb") as f:
            assert f.read().rstrip(b"\x1a") == b"VER\\USER \\ DIR *.SYS\r\n"
        expect(sess.run_cmd("AUTOLOAD SVCTST AUTO 0"), "Auto load file created")  # in place of the old one
        with open(os.path.join(m.drive, "AUTOLOAD.AUT"), "rb") as f:
            assert f.read().rstrip(b"\x1a") == b"SVCTST AUTO 0\r\n"
        long = "X" * (1023 - len("AUTOLOAD "))  # as long as a line can be
        expect(sess.run_cmd("AUTOLOAD " + long), "Auto load file created")
        with open(os.path.join(m.drive, "AUTOLOAD.AUT"), "rb") as f:
            assert f.read().rstrip(b"\x1a") == long.encode() + b"\r\n"
        expect(sess.run_cmd("AUTOLOAD SVCTST AUTO 0"), "Auto load file created")

        # As WARMSTRT.AUT, a new session runs it. It turns itself off with T-17.
        sess.run_cmd("RENAME AUTOLOAD.AUT WARMSTRT.AUT")
        assert "SVCTST" not in sess.run_cmd("USER")
        out = expect(sess.run_cmd("SESSION NEW ;S"), "Session 3 ready", "SVCTST AUTO 0")
        assert out.count("SVCTST") == 1, out
        assert "SVCTST" not in sess.run_cmd("USER")
        assert sess.run_cmd("SVCTST AUTO 1").count("AUTO 0") == 1  # on again, so the file runs
    finally:
        sess.close()


def test_program(m: Machine) -> None:
    """A program as the file, a file of another machine, and one that is too long."""
    sess = m.begin({"COLDSTRT.AUT": m.program("VER"), "WARMSTRT.AUT": b"\x01\x20\x00\x00\x00\x20" + bytes(500)})
    try:
        out = expect(sess.wait_for(PROMPT).decode(), "BDOS=")
        assert "STRT" not in out and out.count("BDOS=") == 1, out
    finally:
        sess.close()
    sess = m.begin({"COLDSTRT.AUT": b"\x01\x20\x00\x00\x00\x20" + bytes(500), "WARMSTRT.AUT": b"VER\r\n" * 300})
    try:
        out = expect(sess.wait_for(PROMPT).decode(), "WARMSTRT.AUT is too long")
        assert "COLDSTRT" not in out and "BDOS=" not in out, out
        assert "STRT" not in sess.run_cmd("USER")
    finally:
        sess.close()


def test_warm(m: Machine) -> None:
    """The file for the warm start runs again and again, but not after an error by itself."""
    sess = m.begin({"WARMSTRT.AUT": b"SVCTST KEY\r\n", "X.DO": b"USER\r\nVER\r\n"})
    menu = b"SVCTST KEY 0\r\n"
    try:
        assert "}" not in sess.wait_for(menu).decode()
        for k in (b"a", b"b"):
            assert "}" not in expect(key(sess, k, menu), f"GOT {k[0]}")
        out = key(sess, b"\x13\x03", GO_ON)  # Ctrl-S Ctrl-C
        assert "}" not in out, out
        assert "}" not in key(sess, b"\r", menu)
        key(sess, b"\x13\x03", GO_ON)
        key(sess, b"\x03", PROMPT)
        assert "SVCTST" not in sess.run_cmd("USER")
        # A do-file and the rest of a line come first.
        out = sess.run_cmd("SVCTST AUTO 1\\DO X\\USER", menu)
        assert out.count("Current user") == 2 and out.index("BDOS=") < out.rindex("Current user"), out
    finally:
        sess.close()

    # A command that doesn't exist.
    sess = m.begin({"WARMSTRT.AUT": b"NOSUCH\\VER"})
    try:
        assert sess.wait_for(GO_ON).decode().count("not found") == 1
        time.sleep(1)
        assert key(sess, b"\r", GO_ON).count("not found") == 1
        key(sess, b"\x03", PROMPT)
    finally:
        sess.close()


def test_esc(m: Machine) -> None:
    """Esc during the start skips the file, and the services too."""
    sess = m.begin({"COLDSTRT.AUT": b"VER\r\n"})
    try:
        sess.wait_for(b"TurboDOS-Zig")
        out = expect(key(sess, b"\x1b", PROMPT), "COLDSTRT.AUT skipped: Esc was pressed")
        assert "BDOS=" not in out, out
        time.sleep(1.5)
        assert services(sess)["S"][0] == "off"
    finally:
        sess.close()


def test_logon(m: Machine) -> None:
    """With LOGON: the start-up file before it, and the user's own file after it."""
    sess = m.begin({"31/COLDSTRT.AUT": b"USER\r\n", "31/WARMSTRT.AUT": b"SVCTST KEY\r\n",
                    "31/USERID.SYS": b"BARBARA,PW,5\r\nJOE,,0P\r\n", "5/WARMSTRT.AUT": b"SVCTST KEY\r\n"}, "logon")
    menu = b"SVCTST KEY 0\r\n"
    try:
        out = expect(sess.wait_for(ID).decode(), "Current user: 31", "System log on")
        assert "SVCTST" not in out and "}" not in out, out
        sess.run_cmd("barbara", b"Enter password: ")
        assert "}" not in sess.run_cmd("PW", menu)
        # A user without privileges stays in it.
        for _ in range(2):
            assert "}" not in key(sess, b"\x13\x03", GO_ON_USER)
            assert "}" not in key(sess, b"\x03", GO_ON_USER)
            assert "}" not in key(sess, b"\r", menu)
    finally:
        sess.close()
    sess = m.begin({"31/USERID.SYS": b"BARBARA,PW,5\r\nJOE,,0P\r\n", "5/WARMSTRT.AUT": b"LOGOFF\r\n",
                    "31/COLDSTRT.AUT": b"DO START\\VER\r\n", "31/START.DO": b"USER\r\nVER\r\n"}, "logon")
    try:
        out = expect(sess.wait_for(ID).decode(), "Do-file ended: nobody is logged on")
        assert "BDOS=" not in out, out
        time.sleep(1)  # LOGON reads nothing of it
        assert "Invalid" not in key(sess, b"\r", ID)
        assert "STRT" not in sess.run_cmd("joe", PROMPT)
        assert "}" not in sess.run_cmd("LOGOFF", ID)[7:]
        sess.run_cmd("barbara", b"Enter password: ")
        assert "}" not in sess.run_cmd("PW", ID)  # it is on again for the next user
    finally:
        sess.close()


def test_names(m: Machine) -> None:
    """Another name in the .PAR file, and the warm start turned off."""
    sess = m.begin({"START.TXT": b"USER", "COLDSTRT.AUT": b"VER", "WARMSTRT.AUT": b"VER"}, "names")
    try:
        out = expect(sess.wait_for(PROMPT).decode(), "Current user: 0")
        assert "BDOS=" not in out, out
        sess.run_cmd("SVCTST AUTO 1")
        assert "BDOS=" not in sess.run_cmd("USER")
    finally:
        sess.close()


def test_fat(m: Machine) -> None:
    """Drive A: is a FAT disk, where a file can end anywhere."""
    prompt = b"\nA}"
    sess = m.begin({"COLDSTRT.AUT": b"USER\nUSER"}, "fat")
    try:
        assert sess.wait_for(prompt).count(b"Current user: 0") == 2
    finally:
        sess.close()
    sess = m.begin({"COLDSTRT.AUT": m.program("USER"), "WARMSTRT.AUT": b"VER\\SVCTST AUTO 0\n"}, "fat")
    try:
        out = expect(sess.wait_for(prompt).decode(), "Current user: 0", "BDOS=")
        assert out.index("Current user") < out.index("BDOS="), out
        sess.run_cmd("AUTOLOAD VER", prompt)
        expect(sess.run_cmd("TYPE AUTOLOAD.AUT", prompt), "\nVER\r\n")
        # A file that never waits leaves time for the other sessions.
        sess.run_cmd("AUTOLOAD A:", prompt)
        sess.run_cmd("RENAME WARMSTRT.AUT OLD.AUT", prompt)
        sess.run_cmd("RENAME AUTOLOAD.AUT WARMSTRT.AUT", prompt)
        sess.run_cmd("SESSION NEW ;S", b"Session 2 ready")
        time.sleep(0.5)
        key(sess, b"\x131", b"}")
        start = time.monotonic()
        expect(sess.run_cmd("VER", b"node=0x0120)\r\n", timeout=10), "BDOS=")
        assert time.monotonic() - start < 3
        key(sess, b"\x132", b"\n")
        key(sess, b"\x13\x03", GO_ON)
    finally:
        sess.close()


TESTS = (test_cold, test_program, test_warm, test_esc, test_logon, test_names, test_fat)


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
    with tempfile.TemporaryDirectory(prefix="tdos-autoload-") as tmp:
        with concurrent.futures.ThreadPoolExecutor() as pool:
            failed = sum(pool.map(lambda a: run_arch(a, tmp, only), archs))
    print(f"{failed} FAILED" if failed else f"ALL AUTOLOAD TESTS PASSED ({', '.join(archs)})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
