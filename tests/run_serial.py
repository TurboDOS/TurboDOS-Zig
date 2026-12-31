#!/usr/bin/env python3
"""Serial ports with a session each (COMUART, SERIALD), end to end in QEMU on RV64, RV32
and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_serial.py [rv64] [rv32] [x64]

The PC has COM2 and COM3 (which shares its interrupt with the console) and a PCI card
with two ports, the RISC-V machines a card with one port and one with two. ONLY=word
runs the tests with that word in their name.
"""

import os
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_tcpip  # noqa: E402
from run_services import ARCHS, expect, shutdown, wait_state  # noqa: E402
from run_sessions import QemuSession  # noqa: E402

run_tcpip.PROGRAMS += ["SERIALD", "COMTST", "SESSION", "LOGON", "LOGOFF", "VER", "USER", "TYPE", "SPIN", "SHUTDOWN"]
USERS = "BARBARA,SHAZAM,5\nJOE,,0P\nANN,PW,7\n"
HELLO = "Press RETURN to log on\r\n"
# SERIALD doesn't listen just after it has said that.
DEAF = 1.5
# By architecture: the devices of QEMU, and the channel of each.
PORTS = {
    "x64": ([["isa-serial", "chardev"], ["isa-serial", "chardev"], ["pci-serial-2x", "chardev1", "chardev2"]], [0, 1, 3, 4]),
    "rv64": ([["pci-serial", "chardev"], ["pci-serial-2x", "chardev1", "chardev2"]], [0, 1, 2]),
}
PORTS["rv32"] = PORTS["rv64"]


class Line:
    """The other end of a serial port."""

    def __init__(self, path: str):
        self.s = socket.socket(socket.AF_UNIX)
        self.s.connect(path)
        self.buf = b""

    def send(self, data: bytes) -> None:
        self.s.sendall(data)

    def more(self, seconds: float) -> bytes:
        self.s.settimeout(max(0.01, seconds))
        try:
            part = self.s.recv(65536)
        except TimeoutError:
            return b""
        self.buf += part
        return part

    def wait(self, until: str, timeout: float = 20) -> str:
        deadline = time.monotonic() + timeout
        while until.encode() not in self.buf:
            left = deadline - time.monotonic()
            assert left > 0, f"{self.s.getpeername()}: {until!r} not in {self.buf[-2000:]!r}"
            self.more(left)
        end = self.buf.index(until.encode()) + len(until)
        out, self.buf = self.buf[:end], self.buf[end:]
        return out.decode("latin1")

    def cmd(self, keys: str, until: str, timeout: float = 20) -> str:
        self.send(keys.encode() + b"\r")
        return self.wait(until, timeout)

    def hello(self) -> None:
        self.wait(HELLO)
        time.sleep(DEAF)

    def log_on(self, name: str, password: str, until: str) -> str:
        self.cmd("", "Enter user id: ")
        self.cmd(name, "Enter password: ")
        return self.cmd(password, until)


class Host:
    def __init__(self, m: run_tcpip.Machine, services: str, files: dict[str, str] | None = None):
        devices, self.channels = PORTS[m.arch]
        # With a serial port among the devices, -nographic gives no console of its own.
        args, n = (["-serial", "mon:stdio"] if m.arch == "x64" else []), 0
        self.paths = []
        for name, *backends in devices:
            device = name
            for backend in backends:
                path = os.path.join(m.tmp, f"s{m.runs}-{n}")
                self.paths.append(path)
                args += ["-chardev", f"socket,id=s{n},path={path},server=on,wait=off"]
                device += f",{backend}=s{n}"
                n += 1
            args += ["-device", device]
        real = run_tcpip.QemuSession
        run_tcpip.QemuSession = lambda cmd, tdfsd: QemuSession(cmd + args, tdfsd)
        try:
            self.sess, self.net = m.start({"SERVICES.SYS": services, "USERID.SYS": USERS, **(files or {})})
        finally:
            run_tcpip.QemuSession = real
        for name in files or {}:  # for all users
            os.setxattr(os.path.join(m.tmp, f"drive{m.runs}", name), "user.turbodos.attr", b"\x10")
        deadline = time.monotonic() + 10
        while not all(os.path.exists(p) for p in self.paths):
            assert time.monotonic() < deadline
            time.sleep(0.05)
        self.lines = [Line(p) for p in self.paths]
        self.sess.wait_for(b"0A}")
        if services and "OFF" not in services:
            wait_state(self.sess, "SERIAL", "running", 15)

    def __enter__(self) -> "Host":
        return self

    def __exit__(self, *_: object) -> None:
        self.net.running = False
        self.sess.close()

    def listed(self) -> list[int]:
        return [int(n) for n in re.findall(r"^[ *] +(\d+)  ", self.sess.run_cmd("SESSION"), re.M) if int(n) > 10]

    def wait_listed(self, wanted: list[int], seconds: float = 5) -> None:
        deadline = time.monotonic() + seconds
        while (got := self.listed()) != wanted:
            assert time.monotonic() < deadline, f"sessions {got}, not {wanted}"
            time.sleep(0.2)


def service(host_channels: list[int], how: str = "") -> str:
    return "SERIAL,RESTART READY,SERIALD " + " ".join(f"{c}{how}" for c in host_channels) + "\n"


def test_users(m) -> None:
    """All ports at once, with the console, and one user after the other on a port."""
    channels = PORTS[m.arch][1]
    long = "".join(f"LINE {i:05d} OF A LONG FILE\n" for i in range(3000))
    with Host(m, service(channels, "=115200"), {"LONG.TXT": long}) as h:
        for line in h.lines:
            line.wait(HELLO)
        time.sleep(DEAF)
        first = h.lines[0]
        first.send(b"\x00\xffnoise")
        time.sleep(1)
        assert first.buf == b"", first.buf
        h.wait_listed([])
        out = first.cmd("", "Enter user id: ")
        assert "}" not in out, out
        expect(first.cmd("barbara", "Enter password: "), "barbara\r\n")
        assert "wrong" not in expect(first.cmd("wrong", "Enter password: "), "Incorrect password")
        first.cmd("shazam", "5A}")
        for line in h.lines[1:]:
            line.log_on("ann", "pw", "7A}")
        h.wait_listed([11 + i for i in range(len(channels))])
        expect(first.cmd("USER 0", "5A}"), "Privileged users only")

        # Each port gets every character of its own, while the others do the same.
        want = "TYPE LONG.TXT\r\n" + long.replace("\n", "\r\n")
        got: dict[int, str] = {}

        def read(i: int) -> None:
            got[i] = h.lines[i].cmd("TYPE LONG.TXT", f"{5 if i == 0 else 7}A}}", 90)

        threads = [threading.Thread(target=read, args=(i,)) for i in range(len(h.lines))]
        for t in threads:
            t.start()
        for _ in range(3):
            expect(h.sess.run_cmd("VER"), "VER\r\n")
        for t in threads:
            t.join()
        for i in range(len(h.lines)):
            assert got.get(i, "").startswith(want), f"port {channels[i]}: {got.get(i, '')[-200:]!r}"

        # Off, and on again as somebody else.
        out = first.cmd("LOGOFF", HELLO)
        assert "}" not in out, out
        time.sleep(DEAF)
        first.log_on("ann", "pw", "7A}")
        expect(h.sess.run_cmd("SERVICE LOG SERIAL"), f"BARBARA  from port {channels[0]}, session 11")


def test_return(m) -> None:
    """A session goes on without its port."""
    channel = PORTS[m.arch][1][0]
    with Host(m, service([channel])) as h:
        line = h.lines[0]
        line.hello()
        line.log_on("ann", "pw", "7A}")
        line.cmd("VER", "7A}")
        line.send(b"\x13D")
        expect(line.wait(HELLO), "The session goes on.")
        time.sleep(DEAF)
        h.wait_listed([11])
        # Another user isn't asked.
        line.log_on("barbara", "shazam", "5A}")
        line.cmd("LOGOFF", HELLO)
        time.sleep(DEAF)
        line.log_on("ann", "pw", "Your session 11 still runs. Go back to it (y/n)? ")
        line.send(b"y")
        line.wait("Y\r\n")
        line.cmd("", "7A}")
        h.wait_listed([11])
        # The service stops and comes back. The program in the session goes on.
        line.send(b"SPIN\r")
        line.wait("SPIN\r\n")
        h.sess.run_cmd("SERVICE STOP SERIAL")
        line.wait("The serial port server ends.")
        h.sess.run_cmd("SERVICE START SERIAL")
        line.hello()
        line.log_on("ann", "pw", "(y/n)? ")
        line.send(b"y")
        line.wait("Y\r\n")
        line.send(b"\x13\x03")
        line.wait("7A}")
        # The console ends it.
        h.sess.run_cmd("SESSION END 11")
        line.wait(HELLO)


def test_noise(m) -> None:
    """What was typed before SERIALD had the port, and a line that sends all back."""
    channel = PORTS[m.arch][1][0]
    with Host(m, service([channel]).replace("READY,", "OFF READY,")) as h:
        line = h.lines[0]
        line.send(b"before\r")
        time.sleep(0.5)
        h.sess.run_cmd("SERVICE START SERIAL")
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if part := line.more(0.2):
                line.send(part)
        assert line.buf.endswith(HELLO.encode()) and b"Enter" not in line.buf, line.buf
        assert h.listed() == [], h.listed()
        line.buf = b""
        line.log_on("ann", "pw", "7A}")


def test_channels(m) -> None:
    """The ports for programs: T-functions 34 to 40, and who may have them."""
    channels = PORTS[m.arch][1]
    with Host(m, service(channels[:1] + [15], "=9600/CTS")) as h:
        run = h.sess.run_cmd
        h.lines[0].wait(HELLO)
        expect(run("SERVICE LOG SERIAL"), f"Port {channels[0]} is there", "Port 15 is not there")
        # SERIALD has the first one, and nobody else can read it.
        expect(run(f"COMTST RATE {channels[0]} 5"), "NO CHANNEL")
        expect(run(f"SERIALD {channels[0]}"), "another program has this port")
        free, line = channels[1], h.lines[1]
        expect(run(f"COMTST SHOW {free}"), "RATE 14 OPTIONS 00")
        expect(run(f"COMTST RATE {free} 4F"), "RATE 15 OPTIONS 40")
        expect(run("COMTST SHOW 9"), "NO CHANNEL")
        line.send(b"k")
        expect(run(f"COMTST READ {free}"), "READ 6B")

        stop = threading.Event()

        def echo() -> None:
            while not stop.is_set():
                if part := line.more(0.1):
                    line.send(part)

        t = threading.Thread(target=echo)
        t.start()
        try:
            expect(run(f"COMTST LOOP {free} 4000", timeout=60), "ALL 16384 CAME BACK")
        finally:
            stop.set()
            t.join()
        for wrong in ("", "16", "0=9601", "0=9600/RTS", "0 0", "X"):
            expect(run(f"SERIALD {wrong}"), "Usage: SERIALD")
        # SERIALD ends when it is told to, and gives the port back.
        run("SERVICE STOP SERIAL")
        expect(run(f"COMTST SHOW {channels[0]}"), "RATE 14 OPTIONS 40")
        shutdown(h.sess)


TESTS = [t for t in (test_users, test_return, test_noise, test_channels) if os.environ.get("ONLY", "") in t.__name__]


def run_arch(arch: str, tmp: str) -> int:
    m = run_tcpip.Machine(arch, tmp, netfrm="PTYMGR\nCOMUART\n")
    for test in TESTS:
        start = time.monotonic()
        test(m)
        print(f"{arch}: {test.__name__} passed ({time.monotonic() - start:.0f} s)", flush=True)
    return 0


def main() -> int:
    if len(sys.argv) == 4 and sys.argv[1] == "--one":
        return run_arch(sys.argv[2], sys.argv[3])
    archs = [a.lower() for a in sys.argv[1:]] or list(ARCHS)
    for arch in archs:
        if arch not in ARCHS:
            raise SystemExit(f"Unknown architecture {arch!r} (rv64, rv32 or x64)")
    with tempfile.TemporaryDirectory(prefix="tdos-ser-") as tmp:
        procs = []
        for arch in archs:
            os.makedirs(os.path.join(tmp, arch))
            procs.append(subprocess.Popen([sys.executable, os.path.abspath(__file__), "--one", arch,
                                           os.path.join(tmp, arch)]))
        failed = [a for a, p in zip(archs, procs) if p.wait() != 0]
    print("FAILED: " + ", ".join(failed) if failed else f"ALL SERIAL TESTS PASSED ({', '.join(archs)})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
