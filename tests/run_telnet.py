#!/usr/bin/env python3
"""The Telnet server TELNETD, end to end in QEMU on RV64, RV32 and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_telnet.py [rv64] [rv32] [x64]

It has the network of run_sockets.py and needs the same tools. The last test uses
the program `telnet` if it is installed. ONLY=word runs the tests with that word in
their name.
"""

import os
import re
import shutil
import socket
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_sockets  # noqa: E402
import run_tcpip  # noqa: E402
from run_services import expect, wait_state  # noqa: E402
from run_sockets import HERE, THERE  # noqa: E402
from run_tcpip import CONFIG, Machine  # noqa: E402
from run_view import PICTURES, png, received  # noqa: E402

run_tcpip.PROGRAMS += ["TELNETD", "SESSION", "LOGON", "LOGOFF", "VER", "USER", "PTYTST", "SPIN", "WAITKEY", "SESTST", "SETATTN", "RAW8TST", "VIEW"]
SERVICES = "TCPIP,RESTART READY,TCPIP\nTELNETD,RESTART READY AFTER=TCPIP,TELNETD\n"
USERS = "BARBARA,SHAZAM,5\nJOE,,0P\nANN,PW,7\n"
IAC, DONT, DO, WONT, WILL, SB, AYT, SE = 255, 254, 253, 252, 251, 250, 246, 240
HELLO = bytes([IAC, WILL, 1, IAC, WILL, 3, IAC, DO, 31])


class Client:
    def __init__(self, port: int = 23, hello: bool = True):
        self.s = socket.create_connection((THERE, port), timeout=10)
        self.buf = b""
        if hello:
            assert self.wait(HELLO) == HELLO

    def __enter__(self) -> "Client":
        return self

    def __exit__(self, *_: object) -> None:
        self.s.close()

    def send(self, data: bytes) -> None:
        self.s.sendall(data)

    def wait(self, until: bytes, timeout: float = 15) -> bytes:
        deadline = time.monotonic() + timeout
        while until not in self.buf:
            self.s.settimeout(max(0.01, deadline - time.monotonic()))
            try:
                part = self.s.recv(65536)
            except TimeoutError:
                part = b""
            assert part, f"{until!r} not in {self.buf!r}"
            self.buf += part
        end = self.buf.index(until) + len(until)
        out, self.buf = self.buf[:end], self.buf[end:]
        return out

    def cmd(self, keys: str, until: str, timeout: float = 15) -> str:
        self.send(keys.encode() + b"\r\n")
        return self.wait(until.encode(), timeout).decode("latin1")

    def rest(self, timeout: float = 15) -> str:
        """Everything until the server closes the connection."""
        self.s.settimeout(timeout)
        while part := self.s.recv(65536):
            self.buf += part
        return self.buf.decode("latin1")

    def log_on(self, name: str, password: str | None, until: str) -> str:
        self.wait(b"Enter user id: ")
        out = self.cmd(name, "Enter password: ") if password is not None else ""
        return out + self.cmd(password if password is not None else name, until)


def begin(m: Machine, services: str = SERVICES):
    sess, net = m.start({"SERVICES.SYS": services, "TCPIP.CFG": CONFIG, "USERID.SYS": USERS,
                         "LONG.TXT": "".join(f"LINE {i:05d} OF A LONG FILE\n" for i in range(3000))})
    sess.wait_for(b"0A}")
    if "TELNETD" in services:
        wait_state(sess, "TELNETD", "running", 15)
    return sess, net


def listed(sess) -> list[int]:
    return [int(n) for n in re.findall(r"^[ *] +(\d+)  ", sess.run_cmd("SESSION"), re.M) if int(n) > 10]


def wait_listed(sess, wanted: list[int], seconds: float = 5) -> None:
    deadline = time.monotonic() + seconds
    while (got := listed(sess)) != wanted:
        assert time.monotonic() < deadline, f"sessions {got}, not {wanted}"
        time.sleep(0.2)


def test_users(m: Machine) -> None:
    """Log on, log off, and what the protocol does to text."""
    sess, net = begin(m)
    try:
        with Client() as c:
            out = c.wait(b"Enter user id: ").decode()
            expect(out, "Session 11 ready\r\n", "System log on\r\n")
            assert "}" not in out, out
            expect(c.cmd("nobody", "Enter user id: "), "nobody\r\n", "Invalid user id")
            c.cmd("barbara", "Enter password: ")
            out = expect(c.cmd("wrong", "Enter password: "), "Incorrect password")
            assert "wrong" not in out, out
            c.cmd("shazam", "5A}")
            assert c.cmd("VER", "5A}").startswith("VER\r\n")
            expect(c.cmd("USER 0", "5A}"), "Privileged users only")
            # The size of the window, and AYT in the middle of a line.
            c.send(bytes([IAC, WILL, 31, IAC, SB, 31, 0, 132, 0, 50, IAC, SE]))
            c.send(b"PTYTST " + bytes([IAC, AYT]) + b"SIZE\r\x00")
            out = expect(c.wait(b"5A}").decode("latin1"), "SIZE 132 50\r\n")
            expect(out, "[Yes]")
            expect(sess.run_cmd("SERVICE LOG TELNETD"), f"BARBARA  from {HERE}, session 11")
            # Ctrl-S at the machine's own console stops nobody else.
            sess.proc.stdin.write(b"\x13")
            time.sleep(1)
            for _ in range(3):
                expect(c.cmd("USER", "5A}"), "Current user: 5")
            sess.proc.stdin.write(b"L")
            expect(sess.wait_for(b"11    5").decode("latin1"), "STATE")
            sess.proc.stdin.write(b"\x11")
            sess.wait_for(b"0A}")
            expect(sess.run_cmd("USER"), "Current user: 0")
            c.send(b"LOGOFF\r\n")
            assert "}" not in c.rest(), c.buf
        with Client() as c:  # nobody logs on
            for _ in range(5):
                c.wait(b"Enter user id: ")
                c.send(b"x\r\n")
            expect(c.rest(), "Unable to log on")
        expect(sess.run_cmd("SERVICE LOG TELNETD"), f"No log-on from {HERE}")
        with Client() as c:
            c.wait(b"Enter user id: ")
        wait_listed(sess, [])
        with Client() as c:
            c.log_on("joe", None, "0A}")
            c.send(b"TYPE LONG.TXT\r\n")
            out = c.wait(b"0A}", 60)
            for i in (0, 1500, 2999):
                assert f"LINE {i:05d} OF A LONG FILE\r\n".encode() in out
            assert out.count(b"LINE") == 3000, out.count(b"LINE")
            # Ctrl-S Ctrl-C ends a program that never asks for a key.
            c.send(b"SPIN\r\n")
            time.sleep(0.5)
            c.send(b"\x13\x03")
            c.wait(b"0A}")
            # The same while many keys wait, which are thrown away after some time.
            c.send(b"SPIN\r\n")
            time.sleep(0.5)
            c.send(b"x" * 3000 + b"\x13\x03")
            c.wait(b"0A}", 60)
            c.send(b"\x13\x03")
            time.sleep(0.5)
            c.buf = b""
            expect(c.cmd("\r\nUSER", "Current user: 0"))
    finally:
        net.running = False
        sess.close()


def test_return(m: Machine) -> None:
    """Sessions go on without a connection, and only their user gets them back."""
    sess, net = begin(m)
    question = "Your session 11 still runs. Go back to it (y/n)? "
    try:
        with Client() as c:
            c.log_on("barbara", "shazam", "5A}")
            c.send(b"WAITKEY\r\n")
            time.sleep(1)
            c.send(b"\x13D")
            expect(c.rest(), "The session goes on. Log on again to come back.")
        wait_listed(sess, [11])
        with Client() as c:
            out = c.log_on("ann", "pw", "7A}")
            assert "still runs" not in out, out
            c.send(b"LOGOFF\r\n")
            c.rest()
        with Client() as c:
            out = c.log_on("barbara", "shazam", question)
            assert "}" not in out, out
            c.send(b"n")
            c.wait(b"5A}")
        # This one was cut off. Now there are two.
        wait_listed(sess, [11, 12])
        with Client() as c:
            c.log_on("barbara", "shazam", question)
            c.send(b"xN")
            c.wait(question.replace("11", "12").encode())
            c.send(b"y")
            c.wait(b"5A}")
            wait_listed(sess, [11, 12])
            expect(c.cmd("USER", "5A}"), "Current user: 5")
            c.send(b"LOGOFF\r\n")
            c.rest()
        # The service stops and starts again.
        sess.run_cmd("SERVICE STOP TELNETD")
        wait_listed(sess, [11])
        sess.run_cmd("SERVICE START TELNETD")
        wait_state(sess, "TELNETD", "running", 15)
        with Client() as c:
            c.log_on("barbara", "shazam", question)
            c.send(b"Y")
            time.sleep(0.5)
            c.send(b" ")  # for WAITKEY, which has run all the time
            c.wait(b"5A}")
            # TCPIP stops, and the server waits for it.
            sess.run_cmd("SERVICE STOP TCPIP")
            c.s.settimeout(10)
            try:
                c.rest()
            except ConnectionResetError:
                pass
        wait_listed(sess, [11])
        sess.run_cmd("SERVICE START TCPIP")
        wait_state(sess, "TCPIP", "running", 15)
        time.sleep(1)  # until the server has looked again
        with Client() as c:
            c.log_on("barbara", "shazam", question)
            # The session ends while the question is there.
            sess.run_cmd("SESSION END 11")
            c.send(b"y")
            expect(c.wait(b"5A}").decode("latin1"), "It has ended.")
            sess.run_cmd("SESSION END 12")
            c.rest()
        wait_listed(sess, [])
    finally:
        net.running = False
        sess.close()


def test_limits(m: Machine) -> None:
    """Strangers can't take all places, and nobody disturbs the others."""
    sess, net = begin(m)
    try:
        with Client() as first:
            first.log_on("joe", None, "0A}")
            strangers = [Client() for _ in range(4)]
            for c in strangers:
                c.wait(b"Enter user id: ")
            with Client(hello=False) as c:
                expect(c.rest(), "All sessions are in use. Try again later.")
            for c in strangers:
                c.s.close()
            wait_listed(sess, [11])
            others = []
            for _ in range(7):
                c = Client()
                c.log_on("ann", "pw", "7A}")
                others.append(c)
            with Client(hello=False) as c:
                expect(c.rest(), "All sessions are in use. Try again later.")
            # One doesn't read what it gets, one sends nonsense.
            others[0].s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
            others[0].send(b"TYPE LONG.TXT\r\n" * 3)
            others[1].send(os.urandom(200_000).replace(b"\x13", b""))
            start = time.monotonic()
            for i in range(20):
                expect(first.cmd(f"USER", "0A}"), "Current user: 0")
            print(f"{m.arch}: 20 commands beside others took {time.monotonic() - start:.1f} s", flush=True)
            for c in others:
                c.s.close()
            expect(first.cmd("USER", "0A}"), "Current user: 0")
            expect(sess.run_cmd("SERVICE"), "TELNETD")
            wait_state(sess, "TELNETD", "running", 1)
    finally:
        net.running = False
        sess.close()


def test_picture(m: Machine) -> None:
    """VIEW in a terminal that knows pictures, with a window of its own."""
    sess, net = begin(m)
    try:
        file, want, n = png(200, 150, 6, 8)
        with open(os.path.join(m.tmp, f"drive{m.runs}", "P.PNG"), "wb") as f:
            f.write(file)
        with Client() as c:
            c.log_on("joe", None, "0A}")
            for rows, size in ((31, (200, 150)), (16, (100, 75))):
                c.send(bytes([IAC, WILL, 31, IAC, SB, 31, 0, 100, 0, rows, IAC, SE]) + b"VIEW P.PNG\r\n")
                c.wait(b"\x1b[c")
                c.send(PICTURES % (5, 2))
                got = received(c.wait(b"0A}"))
                assert got[:3] == (*size, n) and (size[0] < 200 or got[3] == want), got[:3]
    finally:
        net.running = False
        sess.close()


def test_binary(m: Machine) -> None:
    """All 256 bytes, both ways, with a real client if there is one."""
    sess, net = begin(m, SERVICES.replace("TELNETD\n", "TELNETD 2323\n"))
    try:
        with Client(2323) as c:
            c.log_on("joe", None, "0A}")
            c.send(bytes([IAC, DO, 0, IAC, WILL, 0]))
            c.wait(bytes([IAC, WILL, 0, IAC, DO, 0]))
            c.send(b"RAW8TST LOOP\r")
            c.wait(b"RAW8_READY\r\n")
            data = bytes(range(256))
            c.send(data.replace(b"\xff", b"\xff\xff"))
            got = c.wait(data.replace(b"\xff", b"\xff\xff"), 20)
            assert got == data + b"\xff", got
            expect(c.wait(b"0A}").decode("latin1"), "RAW8_DONE")
        if telnet := shutil.which("telnet"):
            p = subprocess.Popen([telnet, THERE, "2323"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            for keys in (b"ann\r", b"pw\r", b"VER\r", b"LOGOFF\r"):
                time.sleep(1)
                p.stdin.write(keys)
                p.stdin.flush()
            out = p.communicate(timeout=20)[0].decode("latin1")
            expect(out, "System log on", "7A}VER", "TurboDOS")
    finally:
        net.running = False
        sess.close()


run_sockets.TESTS = tuple(t for t in (test_users, test_return, test_limits, test_picture, test_binary)
                          if os.environ.get("ONLY", "") in t.__name__)
run_sockets.NETFRM = "NETFRM\nSOCMGR\nPTYMGR\n"
run_sockets.NAME = "TELNET"

if __name__ == "__main__":
    sys.exit(run_sockets.main(os.path.abspath(__file__)))
