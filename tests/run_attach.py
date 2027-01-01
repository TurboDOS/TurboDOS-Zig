#!/usr/bin/env python3
"""ATTACHD and tdfsd's client `tdattach`, end to end in QEMU on RV64, RV32 and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_attach.py [rv64] [rv32] [x64]

`tdattach` is the one in `scripts/` beside tdfsd, or the one that TDATTACH names.
ONLY=word runs the tests with that word in their name.
"""

import concurrent.futures
import importlib.machinery
import importlib.util
import os
import pty
import random
import re
import select
import signal
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_tcpip  # noqa: E402
from run_services import ARCHS, expect, wait_state  # noqa: E402
from run_sessions import TDFSD_BIN  # noqa: E402
from run_tcpip import Machine  # noqa: E402

TDATTACH = os.environ.get("TDATTACH", os.path.join(os.path.dirname(os.path.abspath(TDFSD_BIN)), "scripts", "tdattach"))
run_tcpip.PROGRAMS += ["ATTACHD", "SESSION", "LOGON", "LOGOFF", "USER", "SPIN", "WAITKEY"]
SERVICES = "ATTACHD,RESTART READY,ATTACHD\n"
USERS = "BARBARA,SHAZAM,5\nJOE,,0P\nANN,PW,7\n"
QUESTION = "Your session 11 still runs. Go back to it (y/n)? "

loader = importlib.machinery.SourceFileLoader("tdattach", TDATTACH)
tdattach = importlib.util.module_from_spec(importlib.util.spec_from_loader("tdattach", loader))
sys.dont_write_bytecode = True
loader.exec_module(tdattach)


class Client:
    """`tdattach` in a terminal of its own."""

    def __init__(self, host: "Host", *args: str):
        self.buf = b""
        self.status: int | None = None
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.execv(sys.executable, [sys.executable, "-B", TDATTACH, "-s", host.server, *args, host.node])

    def __enter__(self) -> "Client":
        return self

    def __exit__(self, *_: object) -> None:
        self.kill()

    def kill(self) -> None:
        if self.status is None:
            os.kill(self.pid, signal.SIGKILL)
            self.status = os.waitpid(self.pid, 0)[1]
            os.close(self.fd)

    def send(self, data: bytes) -> None:
        os.write(self.fd, data)

    def more(self, seconds: float) -> bool:
        if not select.select([self.fd], [], [], max(0, seconds))[0]:
            raise AssertionError(f"nothing more after {self.buf[-400:]!r}")
        try:
            part = os.read(self.fd, 65536)
        except OSError:  # the program has ended
            part = b""
        self.buf += part
        return part != b""

    def wait(self, until: str, timeout: float = 20) -> str:
        deadline = time.monotonic() + timeout
        while until.encode() not in self.buf:
            assert self.more(deadline - time.monotonic()), f"{until!r} not in {self.buf!r}"
        end = self.buf.index(until.encode()) + len(until)
        out, self.buf = self.buf[:end], self.buf[end:]
        return out.decode("latin1")

    def cmd(self, keys: str, until: str, timeout: float = 20) -> str:
        self.send(keys.encode() + b"\r")
        return self.wait(until, timeout)

    def rest(self, timeout: float = 20) -> str:
        """Everything until `tdattach` ends."""
        deadline = time.monotonic() + timeout
        while self.more(deadline - time.monotonic()):
            pass
        self.status = os.waitpid(self.pid, 0)[1]
        os.close(self.fd)
        return self.buf.decode("latin1")

    def log_on(self, name: str, password: str | None, until: str) -> str:
        self.wait("Enter user id: ")
        out = self.cmd(name, "Enter password: ") if password is not None else ""
        return out + self.cmd(password if password is not None else name, until)


class Host:
    """The machine, its network and its tdfsd."""

    def __init__(self, m: Machine, services: str = SERVICES):
        self.sess, self.net = m.start({"SERVICES.SYS": services, "USERID.SYS": USERS,
                                       "LONG.TXT": "".join(f"LINE {i:05d} OF A LONG FILE\n" for i in range(3000))})
        with open(os.path.join(m.tmp, f"net{m.runs}_tdfsd.conf")) as f:
            self.server = re.search(r"listen = (\S+)", f.read())[1]
        self.sess.wait_for(b"0A}")
        self.node = "0120"
        if services:
            wait_state(self.sess, "ATTACHD", "running", 15)

    def __enter__(self) -> "Host":
        return self

    def __exit__(self, *_: object) -> None:
        self.net.running = False
        self.sess.close()

    def link(self):
        host, port = self.server.split(":")
        return tdattach.Link(host, int(port))

    def tool(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, "-B", TDATTACH, "-s", self.server, *args, self.node],
                              capture_output=True, text=True, timeout=60)

    def wait_listed(self, wanted: list[int], seconds: float = 5) -> None:
        deadline = time.monotonic() + seconds
        while (got := [int(n) for n in re.findall(r"^[ *] +(\d+)  ", self.sess.run_cmd("SESSION"), re.M)
                       if int(n) > 10]) != wanted:
            assert time.monotonic() < deadline, f"sessions {got}, not {wanted}"
            time.sleep(0.2)


def test_users(m: Machine) -> None:
    """Log on, work, log off."""
    with Host(m) as h:
        with Client(h) as c:
            expect(c.wait("Enter user id: "), f"Attached to {h.node}, session 11.", "Session 11 ready", "System log on")
            expect(c.cmd("nobody", "Enter user id: "), "nobody\r\n", "Invalid user id")
            c.cmd("barbara", "Enter password: ")
            out = expect(c.cmd("wrong", "Enter password: "), "Incorrect password")
            assert "wrong" not in out, out
            c.cmd("shazam", "5A}")
            expect(c.cmd("VER", "5A}"), "VER\r\n", "TurboDOS")
            expect(c.cmd("USER 0", "5A}"), "Privileged users only")
            log = h.sess.run_cmd("SERVICE LOG ATTACHD")
            assert re.search(r"BARBARA  from machine 01[0-9A-F]{2}, session 11\r", log), log
            c.send(b"LOGOFF\r")
            assert "}" not in c.rest(), c.buf
        with Client(h) as c:  # nobody logs on
            for _ in range(5):
                c.cmd("x", "\n")
            expect(c.rest(), "Unable to log on")
        expect(h.sess.run_cmd("SERVICE LOG ATTACHD"), "No log-on from machine 01")
        h.wait_listed([])
        with Client(h) as c:
            c.log_on("joe", None, "0A}")
            start = time.monotonic()
            out = c.cmd("TYPE LONG.TXT", "0A}", 60)
            print(f"{m.arch}: a file of 78 KB on the screen took {time.monotonic() - start:.1f} s", flush=True)
            assert "".join(f"LINE {i:05d} OF A LONG FILE\r\n" for i in range(3000)) in out, "the file came wrong"
            # The attention key of the session, and of tdattach (Ctrl-] A).
            for keys in (b"\x13", b"\x1da"):
                c.send(b"SPIN\r")
                time.sleep(0.5)
                c.send(keys + b"\x03")
                c.wait("0A}")
            # Many keys wait. They are thrown away after some time.
            c.send(b"SPIN\r")
            time.sleep(0.5)
            c.send(b"x" * 900 + b"\x13\x03")
            c.wait("0A}", 60)
        # Commands without a terminal.
        out = h.tool("--new", "-c", "joe", "-c", "USER")
        assert out.returncode == 0, out
        expect(out.stdout, "Current user: 0")
        out = h.tool("-p", r"0A}|7A}|: ", "-c", "ann", "-c", "pw", "-c", "USER")
        assert out.returncode == 0, out
        expect(out.stdout, "Current user: 7")


def test_return(m: Machine) -> None:
    """Sessions go on without tdattach, and only their user gets them back."""
    with Host(m) as h:
        with Client(h) as c:
            c.log_on("barbara", "shazam", "5A}")
            c.send(b"WAITKEY\r")
            time.sleep(1)
            c.send(b"\x1dd")
            expect(c.rest(), "Session 11 goes on.")
            assert c.status == 0, c.status
        time.sleep(1)  # as long as it knows who has left
        h.wait_listed([11])
        out = h.tool("--status").stdout
        expect(out, "0120 session 11: in use", "0120 session 12: free", "0120 session 18: free")
        assert "BARBARA" not in out, "it tells names to strangers"
        with Client(h, "-n", "11") as c:
            out = c.log_on("ann", "pw", "7A}")
            expect(out, "Session 11 is not there, not yours, or in use.")
            assert "still runs" not in out, out
            c.send(b"LOGOFF\r")
            c.rest()
        with Client(h) as c:
            out = c.log_on("barbara", "shazam", QUESTION)
            assert "}" not in out, out
            c.send(b"y")
            time.sleep(0.5)
            c.send(b" ")  # for WAITKEY
            c.wait("5A}")
            h.wait_listed([11])
            c.send(b"\x13D")  # the other way to leave
            expect(c.rest(), "The session goes on. Log on again to come back.")
        with Client(h, "-n", "11") as c:  # no question
            c.log_on("barbara", "shazam", "\n")
            c.cmd("", "5A}")
            h.wait_listed([11])
            with Client(h, "--new") as d:  # and none here
                out = d.log_on("barbara", "shazam", "5A}")
                assert "still runs" not in out, out
                h.wait_listed([11, 12])
                d.send(b"LOGOFF\r")
                d.rest()
            # tdattach is stopped (Ctrl-Z, or a computer that sleeps). After 10 seconds
            # the session is free.
            os.kill(c.pid, signal.SIGSTOP)
            with Client(h) as d:
                assert "still runs" not in d.log_on("barbara", "shazam", "5A}")
                d.send(b"LOGOFF\r")
                d.rest()
            time.sleep(11)
            with Client(h) as d:
                d.log_on("barbara", "shazam", QUESTION)
                d.send(b"Y")
                h.wait_listed([11])
                # When tdattach goes on, it has to log on again.
                os.kill(c.pid, signal.SIGCONT)
                assert "still runs" not in c.log_on("barbara", "shazam", "5A}")
                h.wait_listed([11, 12])
                for x in (c, d):
                    x.cmd("", "5A}")
                    x.send(b"LOGOFF\r")
                    x.rest()
        # The service stops while somebody is there, and starts again.
        with Client(h) as c:
            c.log_on("barbara", "shazam", "5A}")
            h.sess.run_cmd("SERVICE STOP ATTACHD")
            c.rest()
        h.wait_listed([11])
        expect(h.tool("--status").stderr, "no ATTACH module")
        h.sess.run_cmd("SERVICE START ATTACHD")
        wait_state(h.sess, "ATTACHD", "running", 15)
        with Client(h) as c:
            c.log_on("barbara", "shazam", QUESTION)
            h.sess.run_cmd("SESSION END 11")
            c.send(b"y")
            expect(c.wait("5A}"), "It has ended.")


def test_limits(m: Machine) -> None:
    """Strangers can't take all places, and nobody disturbs the others."""
    with Host(m) as h, Client(h) as first:
        first.log_on("joe", None, "0A}")
        strangers = [Client(h) for _ in range(4)]
        for c in strangers:
            c.wait("Enter user id: ")
        with Client(h) as c:
            expect(c.rest(), "no session is free")
        for c in strangers:
            c.send(b"\x1dd")
            assert "goes on" not in c.rest(), c.buf
        h.wait_listed([11])
        others = []
        for _ in range(7):
            c = Client(h)
            c.log_on("ann", "pw", "7A}")
            others.append(c)
        with Client(h) as c:
            expect(c.rest(), "no session is free")
        start = time.monotonic()
        for _ in range(20):
            expect(first.cmd("USER", "0A}"), "Current user: 0")
        print(f"{m.arch}: 20 commands beside 7 others took {time.monotonic() - start:.1f} s", flush=True)
        for c in others:
            c.kill()
        # Callers that never pause.
        stop = threading.Event()

        def ask() -> None:
            link = h.link()
            while not stop.is_set():
                link.tfunc(int(h.node, 16), 41, 6, 11, b"")

        with concurrent.futures.ThreadPoolExecutor() as pool:
            asking = [pool.submit(ask) for _ in range(4)]
            try:
                start = time.monotonic()
                for _ in range(5):
                    first.cmd("USER", "0A}")
                took = time.monotonic() - start
                h.sess.run_cmd("SERVICE STOP ATTACHD")
                first.rest()
            finally:
                stop.set()
        for a in asking:
            a.result()
        print(f"{m.arch}: 5 commands beside 4 callers without a pause took {took:.1f} s", flush=True)
        assert took < 5, took


def test_console(m: Machine) -> None:
    """Joining the session on the machine's own console."""
    with Host(m) as h:
        s = h.sess

        def quiet() -> bytes:
            """What has come to the machine's own screen."""
            time.sleep(1)
            s.proc.stdin.flush()
            while select.select([s.proc.stdout.fileno()], [], [], 0)[0]:
                s.buf += os.read(s.proc.stdout.fileno(), 65536)
            out = bytes(s.buf)
            s.buf.clear()
            return out

        def type_here(keys: bytes) -> None:
            s.proc.stdin.write(keys)
            s.proc.stdin.flush()

        with Client(h, "-n", "1") as c:
            expect(c.log_on("ann", "pw", "7A}"), "Session 1 is not there, not yours, or in use.")
            c.send(b"LOGOFF\r")
            c.rest()
        type_here(b"VE")  # a line that is not finished
        s.wait_for(b"VE")
        with Client(h, "-n", "1") as c:
            c.log_on("joe", None, "0A}VE")
            c.send(b"R\r")
            expect(c.wait("0A}"), "TurboDOS")
            expect(s.wait_for(b"0A}").decode("latin1"), "R\r\n", "TurboDOS")
            type_here(b"USER\r")
            expect(c.wait("0A}"), "USER\r\n", "Current user: 0")
            s.wait_for(b"0A}")
            expect(h.tool("--status").stdout, "0120 session 1: in use", "0120 session 11: free")
            expect(s.run_cmd("SERVICE LOG ATTACHD"), "JOE      joins session 1")
            c.wait("0A}")
            # All of a long file, on both.
            c.send(b"TYPE LONG.TXT\r")
            want = "".join(f"LINE {i:05d} OF A LONG FILE\r\n" for i in range(3000))
            # Both must be read at the same time: else tdattach is late with its calls.
            with concurrent.futures.ThreadPoolExecutor() as pool:
                here = pool.submit(s.wait_for, b"LINE 02999 OF A LONG FILE\r\n", 90)
                there = c.wait("0A}", 90)
            assert want in here.result().decode("latin1"), "the file came wrong on the console"
            assert want in there, "the file came wrong in tdattach"
            quiet()
            # The attention key on either side stops the program on both.
            for typist in (c.send, type_here):
                c.send(b"SPIN\r")
                time.sleep(0.7)
                typist(b"\x13\x03")
                c.wait("0A}")
                s.wait_for(b"0A}")
            # D on the machine's keyboard means nobody there, and a digit from outside
            # doesn't change the machine's screen.
            s.run_cmd("SESSION NEW")
            c.wait("0A}")
            type_here(b"\x13D\x11")
            c.send(b"\x132")
            c.wait("[Can't go to session 2]")
            c.wait("0A}")
            c.send(b"\r")
            c.wait("0A}")
            assert b"Session 2" not in quiet()
            # The machine's screen goes to another session and comes back.
            type_here(b"\x132")
            s.wait_for(b"0A}")
            expect(c.cmd("USER", "0A}"), "Current user: 0")
            assert quiet() == b"", "output of session 1 on the screen of session 2"
            c.send(b"VE")
            c.wait("VE")
            time.sleep(0.5)
            type_here(b"\x131")
            s.wait_for(b"[Session 1]")
            expect(quiet().decode("latin1"), "0A}VE")
            type_here(b"R\r")
            expect(c.wait("0A}"), "TurboDOS")
            s.wait_for(b"0A}")
            # A client that sleeps holds up the console for 10 seconds at most.
            os.kill(c.pid, signal.SIGSTOP)
            type_here(b"TYPE LONG.TXT\r")
            assert want in s.wait_for(b"LINE 02999 OF A LONG FILE\r\n", 60).decode("latin1")
            os.kill(c.pid, signal.SIGCONT)
            c.log_on("joe", None, "0A}")
            c.send(b"\x13d")
            expect(c.rest(), "The session goes on.")
        quiet()
        with Client(h, "-n", "1") as c:
            c.log_on("joe", None, "0A}")
            # Ctrl-S at the machine's keyboard holds after tdattach has gone.
            type_here(b"\x13")
            time.sleep(0.5)
            c.send(b"\x1dd")
            c.rest()
            type_here(b"L")
            s.wait_for(b"ID  USR  DRV  STATE")
            type_here(b"\x11")
        quiet()
        with Client(h, "-n", "1") as c:
            c.log_on("joe", None, "0A}")
            # The session ends, and session 2 gets the screen.
            c.send(b"SESSION END 1\r")
            c.rest()
        expect(s.run_cmd("\rUSER") + quiet().decode("latin1"), "Current user: 0")


def test_protocol(m: Machine) -> None:
    """What tdattach itself doesn't do."""
    with Host(m) as h:
        node = int(h.node, 16)
        link = h.link()

        def call(fn: int, bh: int = 0, record: bytes = b"") -> tuple[int, bytes]:
            return link.tfunc(node, 41, fn, bh, record)

        # The kernel's own modules are not for others.
        for name in (b"SESCTL", b"SVCCTL", b"DISKIO", b"CONCTL", b"nothing"):
            assert call(0, 0, name)[0] == 0, name
        for fn in list(range(33, 256)) + [7, 20, 32]:
            assert call(fn)[0] == 0xFF, fn
        base, _ = call(0, 0, b"ATTACH")
        assert base == 1, base
        # Not attached.
        for fn in (0, 1, 2, 3, 4):
            assert call(base + fn, 0, b"FROM")[0] == 0xFF, fn
        assert call(base, 0xFF, b"FROM\x30\x01\x05")[0] == 0xFD
        al, r = call(base, 0xFF, b"FROM\x30\x01\xff")
        assert al == 0xFD and r[:7] == b"ATTACH\x03" and r[14] == 0 and r[16:18] == bytes([18, 1]), (al, r)
        # A client of version 1: no record, one character at a time.
        assert call(base, 0xFF)[0] == 0xFB

        def until(text: bytes, keys: bytes = b"") -> bytes:
            out, end = b"", time.monotonic() + 10
            while text not in out:
                assert time.monotonic() < end, out
                al, r = call(base + 1, keys[0] if keys else 0xFF)
                assert al in (0, 1) and r[0] < 128, (al, r)
                keys = keys[1:] if al == 0 else keys
                out += r[1:1 + r[0]]
                time.sleep(0.01)
            return out

        until(b"Enter user id: ")
        until(b"0A}", b"joe\r")
        # Too much at once: all or nothing. The program that runs takes nothing.
        until(b"SPIN\r\n", b"SPIN\r")
        for _ in range(12):
            al, r = call(base + 1, 0xFF, b"FROM" + bytes(12) + bytes([100]) + b"x" * 100)
        assert al == 1, al
        assert call(base + 4)[0] == 0  # attention, before all of that
        assert call(base + 1, 0x03)[0] in (0, 1)
        until(b"0A}")
        # Another process of the same machine is somebody else, whatever it claims.
        other = h.link()
        assert other.tfunc(node, 41, base + 1, 0xFF, b"FROM" + link.node.to_bytes(2, "little"))[0] == 0xFF
        # Attached again: a new session, and the old one stays.
        assert call(base, 0xFF)[0] == 0xFB
        until(b"Enter user id: ")
        until(QUESTION.encode(), b"joe\r")
        # Nonsense.
        rnd = random.Random(7)
        for _ in range(1500):
            call(rnd.choice([0, 1, 2, 3, 4, 5, 6, 7, 40]), rnd.randrange(256), rnd.randbytes(128))
        link.tfunc(node, 0)
        wait_state(h.sess, "ATTACHD", "running", 1)
        time.sleep(11)  # until they are forgotten
        with Client(h) as c:
            c.log_on("ann", "pw", "7A}")
        # Only one program can be this module.
        expect(h.sess.run_cmd("ATTACHD"), "It runs already")
        h.sess.run_cmd("SERVICE STOP ATTACHD")
        assert call(0, 0, b"ATTACH")[0] == 0


TESTS = tuple(t for t in (test_users, test_return, test_limits, test_console, test_protocol)
              if os.environ.get("ONLY", "") in t.__name__)


def run_arch(arch: str, tmp: str) -> int:
    m = Machine(arch, tmp, netfrm="PTYMGR\nUSRSUP\n")
    for test in TESTS:
        test(m)
        print(f"{arch}: {test.__name__} passed", flush=True)
    return 0


def main() -> int:
    if len(sys.argv) == 4 and sys.argv[1] == "--one":
        return run_arch(sys.argv[2], sys.argv[3])
    archs = [a.lower() for a in sys.argv[1:]] or list(ARCHS)
    for arch in archs:
        if arch not in ARCHS:
            raise SystemExit(f"Unknown architecture {arch!r} (rv64, rv32 or x64)")
    with tempfile.TemporaryDirectory(prefix="tdos-attach-") as tmp:
        procs = []
        for arch in archs:
            os.makedirs(os.path.join(tmp, arch))
            procs.append(subprocess.Popen([sys.executable, os.path.abspath(__file__), "--one", arch,
                                           os.path.join(tmp, arch)]))
        failed = [a for a, p in zip(archs, procs) if p.wait() != 0]
    print("FAILED: " + ", ".join(failed) if failed else f"ALL ATTACH TESTS PASSED ({', '.join(archs)})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
