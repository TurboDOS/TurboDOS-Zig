#!/usr/bin/env python3
"""Pseudo terminals (PTYMGR), end to end in QEMU on RV64, RV32 and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_terminals.py [rv64] [rv32] [x64]

The program PTYTST holds terminals: it types what this script says, and prints
what the sessions answer between << and >>, with | for a new line. Needs mkfs.fat and mcopy (mtools).
"""

import concurrent.futures
import os
import re
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_services  # noqa: E402
from run_services import ARCHS, expect, shutdown, wait_state  # noqa: E402
from run_sessions import ENV_WITH_SBIN, ROOT, ZIG, QemuSession, make_par  # noqa: E402

run_services.PROGRAMS += ["PTYTST", "SESTST", "SPIN", "WAITKEY", "ECHOD"]
SERVICES = "HOLDER, RESTART READY OFF, PTYTST SERVICE\n"
PTY = b"PTY>"


class Machine(run_services.Machine):
    def build(self, par_extra: str, autusr: str = "0x80") -> str:
        modules, elf, self.ext, _ = ARCHS[self.arch]
        out = os.path.join(self.tmp, "out")
        elf = os.path.join(out, "bin", elf)
        if not os.path.exists(elf):
            gen = os.path.join(self.tmp, "PTY.GEN")
            with open(gen, "w") as f:
                f.write(f"{modules}\nSTDSLAVE\nCONUART\nCKTVIO\nSVCMGR\nPTYMGR\nDISK_VIRTIO\nVFS_FAT32\n")
            with open(os.path.join(self.tmp, "PTY.PAR"), "w") as f:
                f.write(make_par("0x80,(0x0101), 0x00,(0x0000)", tpamb=8) + par_extra)
            subprocess.run([ZIG, "build", f"-Dgen={gen}", "-p", out], cwd=ROOT, check=True)
        return elf

    def devices(self) -> list[str]:
        """Drive B: with a file that can't be read."""
        img = os.path.join(self.tmp, "bad.img")
        with open(img, "wb") as f:
            f.truncate(16 << 20)
        subprocess.run(["mkfs.fat", "-F", "16", img], check=True, env=ENV_WITH_SBIN, stdout=subprocess.DEVNULL)
        text = os.path.join(self.tmp, "BAD.TXT")
        with open(text, "wb") as f:
            f.write(b"THIS CAN'T BE READ\r\n" * 20)
        subprocess.run(["mcopy", "-i", img, text, "::BAD.TXT"], check=True)
        # Its second sector can't be read, in the middle of a picture.
        with open(text, "wb") as f:
            start = b"\x1b_Ga=T,i=000;"
            f.write(start + bytes(65 + i % 26 for i in range(512 - len(start))) + b"PICTURE THAT CAN'T BE READ")
        subprocess.run(["mcopy", "-i", img, text, "::ERR.PIC"], check=True)
        with open(img, "rb") as f:
            data = f.read()
            sectors = [data.index(t) // 512 for t in (b"THIS CAN'T", b"PICTURE THAT")]
        conf = os.path.join(self.tmp, "bad.conf")
        with open(conf, "w") as f:
            for sector in sectors:
                f.write(f'[inject-error]\nevent = "none"\niotype = "read"\nerrno = "5"\nsector = "{sector}"\n')
        dev = "virtio-blk-pci" if self.arch == "x64" else "virtio-blk-device"
        return ["-drive", f"if=none,id=d0,format=raw,file=blkdebug:{conf}:{img}", "-device", f"{dev},drive=d0"]


def holder(sess: QemuSession) -> None:
    sess.run_cmd("PTYTST HOLD", PTY)


def do(sess: QemuSession, cmd: str, *parts: str, timeout: float = 25) -> str:
    """One command of PTYTST HOLD. Returns what it printed."""
    out = sess.run_cmd(cmd, PTY, timeout)
    return expect(out[out.index("\n") + 1:], *parts)


def sessions(sess: QemuSession) -> dict[int, list[str]]:
    out = sess.run_cmd("SESSION")
    return {int(m[1]): m[2].split() for m in re.finditer(r"^[ *] +(\d+)  (.*)\r$", out, re.M)}


def test_calls(m: Machine, sess: QemuSession) -> None:
    out = expect(sess.run_cmd("PTYTST ARGS", timeout=40), "8 TERMINALS", "ARGS DONE")
    assert "BAD" not in out, out
    # Nothing is left over, also when a session ends while it starts.
    expect(sess.run_cmd("PTYTST CYCLE 60", timeout=60), "CYCLES DONE")
    assert list(sessions(sess)) == [1]


def test_session(m: Machine, sess: QemuSession) -> None:
    holder(sess)
    do(sess, "S", "STARTED 11")
    do(sess, "X 11 0A}", "<<Session 11 ready|", "0A}>>")
    do(sess, "I 11", "HELD true READY 1 UP 1 USER 0 FLAGS 2 SIZE 80 24 LEAVE 0")
    do(sess, "Z 11 132 50")
    do(sess, "W 11 PTYTST SIZE~r")
    do(sess, "X 11 }", "<<PTYTST SIZE|SIZE 132 50|")
    # Two at once, each with its own output. 12 has a user of its own.
    do(sess, "S 5 0 JOHN", "STARTED 12")
    do(sess, "X 12 5A}", "5A}>>")
    do(sess, "I 12", "USER 5 FLAGS 0", "NAME JOHN")
    do(sess, "W 11 VER~r")
    do(sess, "W 12 PTYTST START~r")
    do(sess, "X 12 5A}", "NotPrivileged")
    do(sess, "X 11 0A}", "TurboDOS")

    # What one session may do to another.
    do(sess, "W 11 PTYTST CLAIM 1~r")
    do(sess, "X 11 0A}", "|Busy|")  # it has the machine's own console
    do(sess, "W 11 PTYTST CLAIM 12~r")
    do(sess, "X 11 0A}", "|Busy|")
    do(sess, "W 11 SESTST PTY 12 X~r")
    do(sess, "X 11 0A}", "PTY FEED FAIL")
    do(sess, "W 11 SESSION SWITCH 11~r")
    do(sess, "X 11 0A}", "not found")
    do(sess, "W 11 SESSION NEW ;S~r")
    do(sess, "X 11 0A}", "Failed")
    do(sess, "W 12 SESSION NEW~r")
    do(sess, "X 12 5A}", "Failed")
    for n in (1, 11):
        do(sess, f"W 12 SESSION END {n}~r")
        do(sess, "X 12 5A}", "Not your session")
    do(sess, "W 11 SESSION~r")
    out = do(sess, "X 11 0A}", "UART")
    assert out.count("HELD") == 2, out

    # A session ends itself, and the number stays taken until it is released.
    do(sess, "W 12 SESSION END 12~r")
    do(sess, "X 12 NEVER", "Ended <<")
    do(sess, "I 12", "HELD true READY 1 UP 0")
    do(sess, "S", "STARTED 13")
    do(sess, "R 12")
    do(sess, "O 12 1", ">> NotHeld")
    do(sess, "S", "STARTED 12")
    # The holder ends one whose program hangs. The other one doesn't notice it.
    do(sess, "W 13 SPIN~r")
    do(sess, "O 13 1")
    do(sess, "E 13")
    do(sess, "X 13 NEVER", "Ended <<")
    # Another session ends it, and does not wait for the holder.
    start = time.monotonic()
    do(sess, "W 11 SESSION END 12~r")
    do(sess, "X 11 0A}", "Session 12 ended")
    assert time.monotonic() - start < 3
    sess.run_cmd("Q")


def test_output(m: Machine, sess: QemuSession) -> None:
    """Nothing is lost while somebody holds it, however slow."""
    holder(sess)
    do(sess, "S", "STARTED 11")
    do(sess, "X 11 0A}")
    do(sess, "W 11 SVCTST LINES 6000~r")
    time.sleep(2)
    do(sess, "L 11 0 2999", "ALL LINES TO 2999")
    time.sleep(1)
    start = time.monotonic()
    do(sess, "L 11 3000 5999", "ALL LINES TO 5999", timeout=60)
    print(f"{m.arch}: 3000 lines in {time.monotonic() - start:.2f} s", flush=True)
    do(sess, "X 11 0A}")
    # A program that waits for its reader can be stopped, and ended.
    for stop in ("~S~C", ""):
        do(sess, "W 11 SVCTST LINES 6000~r")
        time.sleep(0.5)
        do(sess, f"W 11 {stop}" if stop else "E 11")
        out = do(sess, "X 11 0A}" if stop else "X 11 NEVER", "<<", "" if stop else "Ended <<")
        assert "LINE 5000" not in out and len(out) < 3000, out
    do(sess, "R 11")

    # Without a holder it runs on. The next one sees the end of the output.
    do(sess, "S", "STARTED 11")
    do(sess, "X 11 0A}")
    do(sess, "W 11 SVCTST LINES 6000~r")
    time.sleep(0.5)
    do(sess, "R 11")
    time.sleep(2)
    do(sess, "C 11")
    do(sess, "O 11 1", "LINE 5999|", "0A}>>")
    # After a quiet time it is the line where the session was left.
    do(sess, "W 11 DIR X")
    do(sess, "X 11 DIR X")
    do(sess, "R 11")
    do(sess, "C 11")
    out = do(sess, "O 11 1", "<<", "0A}DIR X>>")
    assert "LINE" not in out, out
    sess.run_cmd("Q")


def test_keys(m: Machine, sess: QemuSession) -> None:
    holder(sess)
    do(sess, "S", "STARTED 11")
    do(sess, "X 11 0A}")
    # Typed ahead stays typed ahead, and Ctrl-S works at once.
    do(sess, "W 11 SPIN~r")
    do(sess, "O 11 1")
    do(sess, "W 11 VER~r~S")
    do(sess, "O 11 1", "<<~07>>")
    do(sess, "W 11 1~S~Q")  # a digit is for the machine's own console
    do(sess, "O 11 1", "<<~07|[Can't go to session 1]|~07>>")
    do(sess, "W 11 ~SL~Q")
    do(sess, "O 11 1", "ID  USR", "* 11    0")
    do(sess, "W 11 ~S~C")
    do(sess, "O 11 1", "^C|", "0A}>>")  # Ctrl-C forgets what was typed ahead
    do(sess, "W 11 SVCTST LINES 300~rVER~r~S~Q")
    out = do(sess, "X 11 0A}", "LINE 299|")
    # On a busy computer, one read can bring the output of both commands.
    if "TurboDOS" not in out:
        do(sess, "X 11 0A}", "TurboDOS")
    # The prompt comes back after the list.
    do(sess, "W 11 TYPE X~SL~Q")
    do(sess, "O 11 1", "0A}TYPE X>>")
    do(sess, "W 11 ~X")
    do(sess, "O 11 1")

    # Also with more typed ahead than there is room for.
    do(sess, "W 11 SPIN~r")
    do(sess, "O 11 1")
    for _ in range(2):
        do(sess, "W 11 " + "X" * 110, "TYPED 110")
    do(sess, "W 11 " + "X" * 110, "FULL AFTER 35")
    do(sess, "W 11 ~S~C", "TYPED 2")
    do(sess, "O 11 1", "^C|", "0A}>>")
    do(sess, "E 11")
    do(sess, "X 11 NEVER", "Ended <<")
    do(sess, "R 11")

    # Ctrl-S D: the user wants to disconnect. The program goes on.
    do(sess, "S", "STARTED 11")
    do(sess, "X 11 0A}")
    do(sess, "W 11 WAITKEY~r")
    do(sess, "O 11 1")
    do(sess, "W 11 ~SD")
    do(sess, "X 11 NEVER", "LEAVE")
    do(sess, "I 11", "LEAVE 1")
    do(sess, "R 11")
    do(sess, "I 11", "HELD false READY 0 UP 1", "LEAVE 0")
    do(sess, "C 11")
    do(sess, "W 11 k")
    do(sess, "X 11 0A}")
    do(sess, "E 11")
    # On the machine's own console it only rings the bell.
    sess.proc.stdin.write(b"\x13D\x11")
    sess.wait_for(b"\x07\x07", 5)
    sess.run_cmd("Q")


def test_ends(m: Machine, sess: QemuSession) -> None:
    """The holder crashes, and sessions of the machine's own console are held."""
    holder(sess)
    do(sess, "S", "STARTED 11")
    do(sess, "X 11 0A}")
    do(sess, "W 11 SPIN~r")
    do(sess, "O 11 1")
    expect(sess.run_cmd("F"), "fault")
    rows = sessions(sess)
    assert rows[11][3] == "DET", rows
    holder(sess)
    do(sess, "C 11")
    do(sess, "W 11 ~S~C")
    do(sess, "O 11 1", "^C|", "0A}>>")  # its program was still running

    # 11 holds session 2 of the machine's own console.
    do(sess, "W 11 SESSION NEW~r")
    do(sess, "X 11 0A}", "Session 2 started")
    do(sess, "W 11 PTYTST HOLD~r")
    do(sess, "X 11 PTY~g")
    do(sess, "W 11 C 2~r")
    do(sess, "X 11 PTY~g")
    do(sess, "W 11 X 2 0A}~r")
    do(sess, "X 11 PTY~g", "Session 2 ready")
    sess.run_cmd("Q")
    expect(sess.run_cmd("SESSION SWITCH 2"), "not found")
    sess.proc.stdin.write(b"\x132")
    assert b"[Session" not in sess.wait_for(b"[Can't go to session 2]\r\n0A}", 5)
    # Session 1 ends: the machine's own console needs session 2, and 11 loses it.
    sess.proc.stdin.write(b"SESSION END 1\r")
    sess.wait_for(b"0A}")
    expect(sess.run_cmd("VER"), "TurboDOS")
    rows = sessions(sess)
    assert rows[2][3] == "UART" and rows[11][3] == "DET" and 1 not in rows, rows
    # The last one can't end, although there is 11.
    expect(sess.run_cmd("SESSION END 2"), "Cannot end the last")
    holder(sess)
    do(sess, "C 11")
    do(sess, "W 11 O 2 1~r")
    do(sess, "X 11 PTY~g")  # the prompt that was left
    do(sess, "X 11 PTY~g", "NotHeld")
    sess.run_cmd("Q")
    expect(sess.run_cmd("SESSION END 11"), "Session 11 ended")
    expect(sess.run_cmd("SESSION NEW"), "Session 1 started")


def test_disk_error(m: Machine, sess: QemuSession) -> None:
    holder(sess)
    do(sess, "S", "STARTED 11")
    do(sess, "X 11 0A}")
    do(sess, "W 11 TYPE B:BAD.TXT~r")
    do(sess, "X 11 Abort]", "Read Error, Drive B")
    do(sess, "W 11 R")
    do(sess, "X 11 Abort]", "Read Error, Drive B")
    do(sess, "W 11 A")
    do(sess, "X 11 0A}")
    # Nobody is there any more: it must not hold up the disk.
    do(sess, "W 11 TYPE B:BAD.TXT~r")
    do(sess, "X 11 Abort]")
    do(sess, "R 11")
    time.sleep(1)
    do(sess, "C 11")
    do(sess, "O 11 1", "0A}>>")
    # Somebody is there, but doesn't answer.
    do(sess, "W 11 TYPE B:BAD.TXT~r")
    do(sess, "X 11 Abort]")
    start = time.monotonic()
    do(sess, "O 11 5", "<<>>")
    do(sess, "O 11 60", "0A}>>", timeout=75)
    assert time.monotonic() - start > 55
    do(sess, "E 11")
    sess.run_cmd("Q")


def test_service(m: Machine, sess: QemuSession) -> None:
    sess.run_cmd("SERVICE START HOLDER")
    wait_state(sess, "HOLDER", "running", 10)
    time.sleep(1)
    rows = sessions(sess)
    assert rows[11][3] == "HELD", rows
    start = time.monotonic()
    sess.run_cmd("SERVICE STOP HOLDER")
    assert time.monotonic() - start < 2.5
    expect(sess.run_cmd("SERVICE LOG HOLDER"), "Session 11 ready|")  # and its prompt
    expect(sess.wait_for(b"0A}").decode(), "ASKED TO STOP")
    assert sessions(sess)[11][3] == "DET"
    # It finds its session again.
    sess.run_cmd("SERVICE START HOLDER")
    wait_state(sess, "HOLDER", "running", 10)
    rows = sessions(sess)
    assert rows[11][3] == "HELD" and len(rows) == 2 + (1 in rows and 2 in rows), rows
    assert shutdown(sess) < 10


def test_pictures(m: Machine, sess: QemuSession) -> None:
    """Pictures are long codes (ESC _ ... ESC \\): nothing may come in between, and
    each one has its end. PTYTST checks every letter of them."""
    holder(sess)
    do(sess, "S", "STARTED 11")
    do(sess, "X 11 0A}")

    def look(seconds: int, *parts: str) -> str:
        out = do(sess, f"G 11 {seconds}", *parts, timeout=seconds + 30)
        assert "BAD" not in out and "OPEN" not in out, out
        return out

    def start(args: str) -> None:
        """Then Ctrl-S. The program waits in the middle of the first piece for its reader."""
        do(sess, f"W 11 PTYTST PIC {args}~r")
        time.sleep(0.5)
        do(sess, "W 11 ~S")

    def whole(out: str, first: int, last: int) -> None:
        """All pieces from `first` to `last`, in order, whatever text is between them."""
        for m in re.finditer(r"\[(\d+)-(\d+)\]", out):
            assert int(m[1]) == first, out
            first = int(m[2]) + 1
        assert first == last + 1 and "PART" not in out, out

    do(sess, "W 11 PTYTST PIC 40 4100~r")
    whole(look(20, "PICTURE DONE|", "0A}"), 0, 39)
    # Ctrl-S, the list and Ctrl-Q while it writes: the bell waits for the end of a piece.
    start("40 4100")
    out = look(3)
    assert "]~07>>" in out, out
    do(sess, "W 11 L~Q")
    out += look(20, "ID  USR", "PICTURE DONE|")
    whole(out, 0, 39)
    # Ctrl-C.
    start("400 4100")
    out = look(3)
    do(sess, "W 11 ~C")
    out += look(20, "^C|", "0A}")
    assert "PART" not in out and "DONE" not in out, out
    # The program ends in the middle of a piece, or crashes: the prompt is text again.
    for how, text in (("END", "0A}"), ("FAULT", "Program fault")):
        do(sess, f"W 11 PTYTST PIC 3 4100 {how}~r")
        look(20, "[0-1][PART 2", text, "0A}")
    # It computes in the middle of a piece, for ever: Ctrl-S works all the same.
    start("1 4100 SPIN")
    look(4, "|[PART 2", "]~07>>")
    do(sess, "W 11 ~C")
    look(20, "^C|", "0A}")
    # It goes on after that: the rest of the piece is not for the terminal.
    start("1 4100 KEY")
    look(4, "|[PART 2", "]~07>>")
    do(sess, "W 11 ~Qk")
    assert "[" not in look(20, "PICTURE DONE|", "0A}").split("]")[-1]
    # A disk error asks in the middle of a piece.
    do(sess, "W 11 TYPE B:ERR.PIC~r")
    look(3, "[PART 499]", "Read Error, Drive B")
    do(sess, "W 11 A")
    look(20, "0A}")
    # Nobody holds it, then somebody comes: a piece without its start is left out.
    for size in (4100, 100):
        do(sess, f"W 11 PTYTST PIC {400000 // size} {size}~r")
        for _ in range(3):
            do(sess, "R 11")
            time.sleep(0.1)
            do(sess, "C 11")
            out = look(1)
            assert not re.search("<<[A-Z]{3}", out) or "DONE" in out, out
        do(sess, "R 11")
        time.sleep(3)
        do(sess, "C 11")
        out = look(20, "0A}")
        assert not re.search("[A-Z]{15}", out), out
    do(sess, "E 11")
    sess.run_cmd("Q")

    # The machine's own console, and a switch to another session.
    expect(sess.run_cmd("SESSION NEW"), "Session 2 started")
    for keys in (b"\x13L\x11", b"\x132"):
        sess.proc.stdin.write(b"PTYTST PIC 100 4100\r")
        raw = sess.wait_for(b"i=3;")
        sess.proc.stdin.write(keys)
        if keys[1:] == b"2":
            raw += sess.wait_for(b"0A}")
            assert b"[Session 2]" in raw
            time.sleep(1)
            sess.proc.stdin.write(b"\x131")
        raw += sess.wait_for(b"PICTURE DONE") + sess.wait_for(b"0A}")
        pieces = re.findall(rb"\x1b_Ga=T,i=(\d+);([^\x1b]*)\x1b\\", raw)
        for n, text in pieces:
            assert text == bytes(65 + (int(n) + i) % 26 for i in range(4100)), (n, text)
        assert not re.search(rb"[A-Z]{15}", re.sub(rb"\x1b_.*?\x1b\\", b"", raw, flags=re.S)), raw
        assert b"ID  USR" in raw or len(pieces) < 100
        assert b"ID  USR" not in raw or [int(n) for n, _ in pieces] == list(range(100))


TESTS = (test_calls, test_session, test_output, test_keys, test_ends, test_disk_error, test_service, test_pictures)


def run_arch(arch: str, tmp: str, only: str) -> int:
    machine = Machine(arch, tmp)
    machine.build('SVCFN = 0,"SERVICES","SYS"\n')
    failed = 0
    for test in TESTS:
        if only not in test.__name__:
            continue
        start = time.monotonic()
        sess = machine.start({"SERVICES.SYS": SERVICES})
        try:
            sess.wait_for(b"0A}")
            test(machine, sess)
            print(f"{arch} {test.__name__}: PASS ({time.monotonic() - start:.0f} s)", flush=True)
        except Exception as err:  # noqa: BLE001 - report it and go on with the next test
            line = err.__traceback__.tb_next.tb_lineno
            print(f"{arch} {test.__name__}: FAIL in line {line}: {type(err).__name__} {err}", flush=True)
            failed += 1
        finally:
            sess.close()
    return failed


def main() -> int:
    only = os.environ.get("ONLY", "")
    archs = [a.lower() for a in sys.argv[1:]] or list(ARCHS)
    for arch in archs:
        if arch not in ARCHS:
            raise SystemExit(f"Unknown architecture {arch!r} (rv64, rv32 or x64)")
    with tempfile.TemporaryDirectory(prefix="tdos-terminals-") as tmp:
        with concurrent.futures.ThreadPoolExecutor() as pool:
            failed = sum(pool.map(lambda a: run_arch(a, tmp, only), archs))
    print(f"{failed} FAILED" if failed else f"ALL TERMINAL TESTS PASSED ({', '.join(archs)})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
