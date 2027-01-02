#!/usr/bin/env python3
"""A tdfsd that stops answering in the middle of a command, in QEMU on RV64, RV32 and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_server_gone.py [rv64] [rv32] [x64]

All frames between the machine and its private tdfsd go through this script, which
cuts the connection at a chosen request. The machine must then ask "Not Ready Error,
Drive A [Retry, Abort]". After Retry the command has to give what it gives without
the interruption, in the same directory, also if tdfsd was started again meanwhile.
"""

import concurrent.futures
import os
import select
import socket
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from run_sessions import QemuSession, free_port, has_longname  # noqa: E402
import run_services  # noqa: E402

run_services.PROGRAMS = ["DIR", "COPY", "DELETE", "CD", "USER", "VER"]
QUESTION = b"[Retry, Abort] "

# T-41 with the function: the module LONGNAME has base 0x10, and FATDIR, for an older tdfsd, 1
NEXT, DELETE = ("T", 41, 0x13), ("T", 41, 0x18)
OLD_NEXT, OLD_SEARCH, OLD_DELETE = ("T", 41, 6), ("C", 18, None), ("C", 19, None)


class Wire:
    """Carries the frames between QEMU and tdfsd, and can be cut."""

    def __init__(self, tdfsd_port: int, qemu_port: int):
        self.port = free_port(socket.SOCK_DGRAM)
        self.qemu = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.qemu.bind(("127.0.0.1", self.port))
        self.server = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.server.bind(("127.0.0.1", 0))
        self.qemu_addr, self.server_addr = ("127.0.0.1", qemu_port), ("127.0.0.1", tdfsd_port)
        self.lock = threading.Lock()
        self.is_cut = False
        self.cut_at = None
        self.count = 0
        self.cut_done = threading.Event()
        self.closed = False
        threading.Thread(target=self.run, daemon=True).start()

    def cut_on(self, request: tuple, count: int) -> None:
        with self.lock:
            self.cut_at, self.count = request, count
            self.cut_done.clear()

    def set_cut(self, on: bool) -> None:
        with self.lock:
            self.is_cut = on

    def sees(self, frame: bytes) -> None:
        """A frame from the machine: is it the request to cut at?"""
        if self.cut_at is None or len(frame) < 18 + 19 or frame[16] != 1:
            return
        msg = frame[18:]
        kind, func, sub = self.cut_at
        if msg[12] != func or ("T" if msg[18] & 0x20 else "C") != kind or (sub is not None and msg[16] != sub):
            return
        self.count -= 1
        if self.count == 0:
            self.cut_at, self.is_cut = None, True
            self.cut_done.set()

    def run(self) -> None:
        while not self.closed:
            for s in select.select([self.qemu, self.server], [], [], 0.5)[0]:
                try:
                    frame = s.recv(2048)
                except ConnectionRefusedError:
                    continue
                with self.lock:
                    if s is self.qemu:
                        self.sees(frame)
                    if self.is_cut:
                        continue
                try:
                    if s is self.qemu:
                        self.server.sendto(frame, self.server_addr)
                    else:
                        self.qemu.sendto(frame, self.qemu_addr)
                except OSError:
                    pass


class Machine(run_services.Machine):
    def boot(self) -> QemuSession:
        original = run_services.start_tdfsd

        def start(*args):
            tdfsd, udp, qemu_udp = original(*args)
            self.wire = Wire(udp, qemu_udp)
            self.fill()
            return tdfsd, self.wire.port, qemu_udp

        run_services.start_tdfsd = start
        try:
            sess = self.start({})
        finally:
            run_services.start_tdfsd = original
        sess.wait_for(b"0A}")
        return sess

    def fill(self) -> None:
        """The same names everywhere, so that a command in the wrong directory shows."""
        for place, files in {"": 60, "SUB": 40, "1": 50, "2": 0}.items():
            os.makedirs(os.path.join(self.drive, place), exist_ok=True)
            for i in range(files):
                with open(os.path.join(self.drive, place, f"F{i:03}.TXT"), "w") as f:
                    f.write(f"{place} {i}")

    def names(self, place: str) -> set[str]:
        return {n for n in os.listdir(os.path.join(self.drive, place)) if n.startswith("F") and n.endswith(".TXT")}


def type_keys(sess: QemuSession, keys: bytes) -> None:
    sess.proc.stdin.write(keys)
    sess.proc.stdin.flush()


def cut_during(m: Machine, sess: QemuSession, command: str, request: tuple, count: int, restart: bool) -> None:
    """Types the command, cuts the connection at the request and lets the machine ask.
    Then the connection is back, and the next key is the answer."""
    m.wire.cut_on(request, count)
    type_keys(sess, command.encode() + b"\r")
    asked = sess.wait_for(QUESTION, timeout=30)
    assert m.wire.cut_done.is_set() and b"Not Ready Error, Drive A" in asked, asked
    if restart:
        sess.tdfsd.kill()
        sess.tdfsd.wait()
        m.restart_tdfsd(sess)
    else:
        type_keys(sess, b"R")  # still no server: it asks again
        sess.wait_for(QUESTION, timeout=30)
    m.wire.set_cut(False)
    time.sleep(4)


def dir_output(sess: QemuSession, prompt: bytes = b"0A}") -> str:
    """What DIR shows up to the prompt, with RETURN after each full screen."""
    more, out, end = b"<CR> to Continue ", b"", time.monotonic() + 30
    while True:
        try:
            return (out + sess.wait_for(prompt, timeout=0.5)).decode()
        except RuntimeError:
            if time.monotonic() > end:
                raise
        if more in sess.buf:
            out += sess.wait_for(more)
            type_keys(sess, b"\r")


def check_files(out: str, count: int) -> None:
    found = [i for i in range(100) if f"F{i:03}" in out]
    assert found == list(range(count)), f"{len(found)} of {count} files in:\n{out}"
    # The last line of a DIR that got to its end
    assert "K free" in out, out


def run_all(m: Machine) -> None:
    listing, search, delete = (NEXT, NEXT, DELETE) if has_longname() else (OLD_NEXT, OLD_SEARCH, OLD_DELETE)
    sess = m.boot()
    try:
        type_keys(sess, b"DIR\r")
        check_files(dir_output(sess), 60)
        for restart in (False, True):
            cut_during(m, sess, "DIR", listing, 20, restart)
            type_keys(sess, b"R")
            check_files(dir_output(sess), 60)
        print(f"{m.arch}: DIR: PASS", flush=True)

        # Abort ends the command, and the next one works.
        cut_during(m, sess, "DIR", listing, 20, False)
        type_keys(sess, b"A")
        out = sess.wait_for(b"0A}").decode()
        assert "^C" in out and "K free" not in out, out
        type_keys(sess, b"DIR\r")
        check_files(dir_output(sess), 60)
        print(f"{m.arch}: Abort: PASS", flush=True)

        # User areas: with an older server C-17 and C-18, which it answers with its next match
        cut_during(m, sess, "COPY 1A:*.TXT 2A: ;N", search, 30, True)
        type_keys(sess, b"R")
        sess.wait_for(b"0A}", timeout=60)
        assert m.names("2") == m.names("1") and len(m.names("1")) == 50, m.names("2")
        print(f"{m.arch}: COPY: PASS", flush=True)

        # In a directory: the server has forgotten it.
        inside = b"0A/SUB}"
        sess.run_cmd("CD SUB", inside)
        cut_during(m, sess, "DIR", listing, 20, True)
        type_keys(sess, b"R")
        check_files(dir_output(sess, inside), 40)
        cut_during(m, sess, "DELETE F00*.TXT ;N", delete, 4, True)
        type_keys(sess, b"R")
        out = sess.wait_for(inside).decode()
        assert len(m.names("SUB")) == 30 and len(m.names("")) == 60, out
        print(f"{m.arch}: DELETE in a directory: PASS", flush=True)

        # Between two commands nobody notices.
        sess.tdfsd.kill()
        sess.tdfsd.wait()
        m.restart_tdfsd(sess)
        time.sleep(4)
        out = sess.run_cmd("DELETE F01*.TXT ;N", inside)
        assert len(m.names("SUB")) == 20 and len(m.names("")) == 60, out
        print(f"{m.arch}: restart between commands: PASS", flush=True)

        # The directory has gone: the program ends and deletes nothing in the root.
        m.wire.cut_on(delete, 4)
        type_keys(sess, b"DELETE F*.TXT ;N\r")
        sess.wait_for(QUESTION, timeout=30)
        sess.tdfsd.kill()
        sess.tdfsd.wait()
        os.rename(os.path.join(m.drive, "SUB"), os.path.join(m.drive, "OLD"))
        m.restart_tdfsd(sess)
        m.wire.set_cut(False)
        time.sleep(4)
        type_keys(sess, b"R")
        out = sess.wait_for(b"0A}").decode()
        assert "^C" in out and len(m.names("")) == 60, out
        type_keys(sess, b"DIR\r")
        check_files(dir_output(sess), 60)
        print(f"{m.arch}: directory gone: PASS", flush=True)
    finally:
        m.wire.closed = True
        sess.close()


def run_arch(arch: str, tmp: str) -> bool:
    try:
        run_all(Machine(arch, tmp))
        return True
    except Exception as err:  # noqa: BLE001 - the other architectures go on
        print(f"{arch}: FAIL: {err}", flush=True)
        return False


def main() -> int:
    archs = [a.lower() for a in sys.argv[1:]] or list(run_services.ARCHS)
    with tempfile.TemporaryDirectory(prefix="tdos-gone-") as tmp:
        # One after the other: `boot` changes a function of `run_services` for a moment.
        ok = all([run_arch(arch, tmp) for arch in archs])
    print("ALL PASSED" if ok else "FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
