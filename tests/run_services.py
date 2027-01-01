#!/usr/bin/env python3
"""Services (SVCMGR, SERVICE) end-to-end in QEMU on RV64, RV32 and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_services.py [rv64] [rv32] [x64]

The architectures run at the same time. Each one starts its machine four times:

1. A services file with programs that work, crash, hang, need more memory than
   they have, read the keyboard or don't exist, and with bad lines.
2. Esc during the start, and a machine without enough memory for all.
3. A user without privileges.
4. The file server goes away and comes back.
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
from run_sessions import (  # noqa: E402
    ROOT, TDFSD_BIN, ZIG, QemuSession, make_par, rv32_bios_args, start_tdfsd,
)

ARCHS = {
    "rv64": ("ARCH_RV64\nPLAT_QEMU_VIRT", "tdos-rv64.elf", "R64", "qemu-system-riscv64"),
    "rv32": ("ARCH_RV32\nPLAT_QEMU_VIRT", "tdos-rv32.elf", "R32", "qemu-system-riscv32"),
    "x64": ("ARCH_X86_64\nPLAT_PC", "tdos-x64.elf", "X64", "qemu-system-x86_64"),
}

PROGRAMS = ["SERVICE", "SVCTST", "SESSION", "SHUTDOWN", "VER", "DO", "USER", "TYPE"]


class Machine:
    """One architecture: its kernel and programs, and one run at a time."""

    def __init__(self, arch: str, tmp: str):
        self.arch = arch
        self.tmp = os.path.join(tmp, arch)
        os.makedirs(self.tmp)
        self.runs = 0
        self.conf_extra = ""  # more lines for the configuration of tdfsd

    def build(self, par_extra: str, autusr: str = "0x80") -> str:
        modules, elf, ext, _ = ARCHS[self.arch]
        name = f"SVC{self.runs}"
        gen = os.path.join(self.tmp, f"{name}.GEN")
        with open(gen, "w") as f:
            f.write(f"{modules}\nSTDSLAVE\nCONUART\nCKTVIO\nSVCMGR\n")
        with open(os.path.join(self.tmp, f"{name}.PAR"), "w") as f:
            f.write(make_par("0x80,(0x0101)", tpamb=8).replace("AUTUSR = 0x80", f"AUTUSR = {autusr}") + par_extra)
        out = os.path.join(self.tmp, "out")
        subprocess.run([ZIG, "build", f"-Dgen={gen}", "-p", out], cwd=ROOT, check=True)
        self.ext = ext
        return os.path.join(out, "bin", elf)

    def start(self, files: dict[str, str], autusr: str = "0x80") -> QemuSession:
        elf = self.build('SVCFN = 0,"SERVICES","SYS"\n', autusr)
        self.runs += 1
        self.drive = os.path.join(self.tmp, f"drive{self.runs}")
        os.makedirs(self.drive)
        for prog in PROGRAMS:
            dst = os.path.join(self.drive, f"{prog}.{self.ext}")
            shutil.copy(os.path.join(os.path.dirname(elf), f"{prog}.{self.ext}"), dst)
            os.setxattr(dst, "user.turbodos.attr", b"\x10")
        for name, text in files.items():
            with open(os.path.join(self.drive, name), "wb") as f:
                f.write(text.replace("\n", "\r\n").encode("ascii"))
        self.tag = f"{self.arch}{self.runs}"
        tdfsd, udp, qemu_udp = start_tdfsd(self.tmp, self.drive, self.tag, self.conf_extra)
        is_x64 = self.arch == "x64"
        cmd = [ARCHS[self.arch][3], "-m", "128M", "-nographic", "-kernel", elf]
        if is_x64:
            cmd += ["-no-reboot"]
        else:
            cmd += ["-machine", "virt", "-global", "virtio-mmio.force-legacy=false"]
            if self.arch == "rv32":
                cmd += rv32_bios_args()
        mac = {"rv64": "a1", "rv32": "a2", "x64": "a3"}[self.arch]
        cmd += [
            "-netdev", f"socket,id=n0,udp=127.0.0.1:{udp},localaddr=127.0.0.1:{qemu_udp}",
            "-device", f"{'virtio-net-pci' if is_x64 else 'virtio-net-device'},netdev=n0,mac=52:54:00:00:08:{mac}",
        ]
        return QemuSession(cmd + self.devices(), tdfsd)

    def devices(self) -> list[str]:
        return []

    def restart_tdfsd(self, sess: QemuSession) -> None:
        sess.tdfsd = subprocess.Popen(
            [TDFSD_BIN, "-c", os.path.join(self.tmp, f"{self.tag}_tdfsd.conf")],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )


def services(sess: QemuSession, prompt: bytes = b"0A}") -> dict[str, list[str]]:
    """The SERVICE list: name -> [state, rest of the line]."""
    out = sess.run_cmd("SERVICE", prompt)
    rows = {}
    for line in out.splitlines():
        m = re.match(r"([A-Z0-9]+) +([a-z]+)  (.*)", line)
        if m:
            rows[m.group(1)] = [m.group(2), m.group(3)]
    assert rows, f"no list in:\n{out}"
    return rows


def wait_state(sess: QemuSession, name: str, state: str, seconds: float, prompt: bytes = b"0A}") -> list[str]:
    deadline = time.monotonic() + seconds
    while True:
        row = services(sess, prompt)[name]
        if row[0] == state:
            return row
        assert time.monotonic() < deadline, f"{name} is {row}, not {state}"
        time.sleep(0.5)


def expect(text: str, *parts: str) -> str:
    for part in parts:
        assert part in text, f"{part!r} not in:\n{text}"
    return text


def shutdown(sess: QemuSession, seconds: float = 15) -> float:
    start = time.monotonic()
    sess.proc.stdin.write(b"SHUTDOWN\r")
    sess.proc.stdin.flush()
    sess.proc.wait(timeout=seconds)
    return time.monotonic() - start


FILE_1 = """; services of the test
UP,     READY RESTART, SVCTST READY 100
AFTR,   AFTER=UP,      SVCTST LINES 600
CRASH,  RESTART,       SVCTST FAULT
HANG,   ,              SVCTST SPIN
BIG,    MEM=2,         SVCTST MEM 4
KEY,    ,              SVCTST KEY
GONE,   ,              NOSUCH
BAD,    FAST,          VER
LATE,   OFF,           DO TWICE
NINTH,  ,              VER
no commas
"""


def test_kinds(m: Machine) -> None:
    sess = m.start({"SERVICES.SYS": FILE_1, "TWICE.DO": "SVCTST EXIT 0\nVER\nUSER 3\n"})
    try:
        sess.wait_for(b"0A}")
        sess.run_cmd("VER")  # the prompt works while services start
        time.sleep(1.5)
        row = services(sess)
        assert row["UP"][0] in ("starting", "running") and row["HANG"][0] == "running", row
        if row["UP"][0] == "starting":
            assert row["AFTR"][0] == "waiting", row
        wait_state(sess, "UP", "running", 5)
        wait_state(sess, "AFTR", "ended", 5)
        row = services(sess)
        assert row["BIG"][0] == "failed" and "program fault" in row["BIG"][1], row
        assert row["KEY"][0] == "failed" and "it read the keyboard" in row["KEY"][1], row
        assert row["GONE"][0] == "failed" and "command not found" in row["GONE"][1], row
        assert row["LATE"][0] == "off" and "NINTH" not in row and "BAD" not in row, row
        assert row["CRASH"][0] == "pausing" or "program fault" in row["CRASH"][1], row

        expect(sess.run_cmd("SERVICE LOG"), "line 9 skipped: unknown option",
               "line 11 skipped: there are more than 8", "line 12 skipped: a line is",
               "UP ready", "AFTR ended")
        log = expect(sess.run_cmd("SERVICE LOG AFTR"), "LINE 599\r\n", "AFTR ended")
        assert "LINE 0\r" not in log and "LINE 550\r" in log, "the log keeps the newest 4 KB"
        expect(sess.run_cmd("SERVICE LOG GONE"), "NOSUCH <-- Command not found")

        # A do-file in a service, twice, and what the user can get wrong.
        for _ in range(2):
            expect(sess.run_cmd("SERVICE START late"), "LATE started and ended")
        expect(sess.run_cmd("SERVICE LOG LATE", b"LATE ended]\r\n0A}"), "SVCTST EXIT 0", "TurboDOS-Zig 0.1", "3A}")
        expect(sess.run_cmd("SERVICE START GONE"), "GONE failed: command not found", "Service problem: type SERVICE")
        assert "Service problem" not in sess.run_cmd("VER") + sess.run_cmd("VER"), "one notice is enough"
        expect(sess.run_cmd("SERVICE START UP"), "UP is already running")
        expect(sess.run_cmd("SERVICE STOP KEY"), "KEY is not running")
        expect(sess.run_cmd("SERVICE STOP NOBODY"), "NOBODY is not a service")
        expect(sess.run_cmd("SERVICE START"), "Usage:")

        # Services are not sessions of users.
        out = sess.run_cmd("SESSION")
        assert len(re.findall(r"(?m)^[ *] +\d+ ", out)) == 1, out
        expect(sess.run_cmd("SESSION END 101"), "Session 101 not found")
        expect(sess.run_cmd("SESSION SWITCH 104"), "Session 104 not found")

        # A polite end, a hanging program, and a restart.
        expect(sess.run_cmd("SERVICE STOP UP"), "UP stopped")
        expect(sess.run_cmd("SERVICE LOG UP"), "ASKED TO STOP")
        expect(sess.run_cmd("SERVICE STOP HANG"), "HANG stopped")
        expect(sess.run_cmd("SERVICE START UP"), "UP started")
        wait_state(sess, "UP", "running", 5)
        expect(sess.run_cmd("SERVICE RESTART UP"), "UP started")
        for i in range(12):
            expect(sess.run_cmd("SERVICE START HANG"), "HANG started")
            expect(sess.run_cmd("SERVICE STOP HANG"), "HANG stopped")

        # 1 + 5 + 15 seconds of pauses, then it has failed for good.
        row = wait_state(sess, "CRASH", "failed", 40)
        assert re.search(r" 3  program fault", row[1]), row
        wait_state(sess, "UP", "running", 5)
        sess.run_cmd("SERVICE START HANG")
        took = shutdown(sess)
        assert took < 5, f"shutdown took {took:.1f} s"
    finally:
        sess.close()


def test_escape_and_memory(m: Machine) -> None:
    text = (
        "A,,SVCTST SLEEP\nB,MEM=150,SVCTST MEM 140\nC,MEM=6,SVCTST MEM 7\n"
        "D,MEM=6,SVCTST MEM 4\nE,,SVCTST STUBBORN\nF,,SVCTST RAWKEY\nG,,SVCTST EXIT 7"
    )
    sess = m.start({"SERVICES.SYS": text})
    try:
        sess.wait_for(b"TurboDOS-Zig")
        sess.proc.stdin.write(b"\x1b")
        sess.proc.stdin.flush()
        sess.wait_for(b"0A}")
        time.sleep(1.5)
        assert {r[0] for r in services(sess).values()} == {"off"}
        expect(sess.run_cmd("SERVICE LOG"), "not started: Esc was pressed")
        expect(sess.run_cmd("SERVICE START A"), "A started")
        # B needs more than the machine has, C more than its MEM=. A goes on.
        sess.run_cmd("SERVICE START B")
        wait_state(sess, "B", "failed", 20)
        expect(sess.run_cmd("SERVICE LOG B"), "not enough memory")
        sess.run_cmd("SERVICE START C")
        wait_state(sess, "C", "failed", 20)
        expect(sess.run_cmd("SERVICE LOG C"), "program fault")
        assert services(sess)["A"][0] == "running"
        expect(sess.run_cmd("SERVICE START D"), "D started and ended")
        expect(sess.run_cmd("SERVICE START F"), "F failed: it read the keyboard")
        expect(sess.run_cmd("SERVICE START G"), "G failed: return code 7")
        # The stubborn one is asked, gets 5 seconds, and is then ended.
        expect(sess.run_cmd("SERVICE START E"), "E started")
        start = time.monotonic()
        expect(sess.run_cmd("SERVICE STOP E"), "E stopped")
        assert 4 < time.monotonic() - start < 9
        expect(sess.run_cmd("SERVICE LOG E"), "did not end by itself")
        sess.run_cmd("SERVICE START E")
        took = shutdown(sess)
        assert 4 < took < 10, f"shutdown took {took:.1f} s"
    finally:
        sess.close()


def test_unprivileged(m: Machine) -> None:
    sess = m.start({"SERVICES.SYS": "A,,SVCTST SLEEP\nB,,NOSUCH\n"}, autusr="0x03")
    try:
        prompt = b"3A}"
        sess.wait_for(prompt)
        time.sleep(1.5)
        for op in ("START B", "STOP A", "RESTART A"):
            out = sess.run_cmd(f"SERVICE {op}", prompt)
            expect(out, "Privileged users only")
            assert "Service problem" not in out
        assert services(sess, prompt)["A"][0] == "running"
    finally:
        sess.close()


def test_server_lost(m: Machine) -> None:
    text = "A,RESTART,SVCTST SLEEP\nB,RESTART,SVCTST EXIT 1\nC,READY RESTART,SVCTST READY 10\n"
    sess = m.start({"SERVICES.SYS": text})
    try:
        sess.wait_for(b"0A}")
        time.sleep(3)
        sess.tdfsd.kill()
        sess.tdfsd.wait()
        time.sleep(30)  # longer than all pauses of B together
        m.restart_tdfsd(sess)
        time.sleep(12)
        sess.buf.clear()
        sess.proc.stdin.write(b"\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"0A}", timeout=30)
        row = services(sess)
        assert row["A"][0] == "running" and row["C"][0] == "running", row
        wait_state(sess, "B", "failed", 40)
        expect(sess.run_cmd("SERVICE RESTART C"), "C started")
        shutdown(sess)
    finally:
        sess.close()


TESTS = [test_kinds, test_escape_and_memory, test_unprivileged, test_server_lost]


def run_arch(arch: str, tmp: str) -> list[str]:
    machine = Machine(arch, tmp)
    failed = []
    for test in TESTS:
        start = time.monotonic()
        try:
            test(machine)
            print(f"{arch} {test.__name__}: PASS ({time.monotonic() - start:.0f} s)", flush=True)
        except Exception as err:  # noqa: BLE001 - report it and go on with the next test
            print(f"{arch} {test.__name__}: FAIL: {err}", flush=True)
            failed.append(f"{arch} {test.__name__}")
    return failed


def main() -> int:
    archs = [a.lower() for a in sys.argv[1:]] or list(ARCHS)
    for arch in archs:
        if arch not in ARCHS:
            raise SystemExit(f"Unknown architecture {arch!r} (rv64, rv32 or x64)")
    with tempfile.TemporaryDirectory(prefix="tdos-services-") as tmp:
        with concurrent.futures.ThreadPoolExecutor() as pool:
            failed = sum(pool.map(lambda a: run_arch(a, tmp), archs), [])
    print("FAILED: " + ", ".join(failed) if failed else f"ALL SERVICE TESTS PASSED ({', '.join(archs)})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
