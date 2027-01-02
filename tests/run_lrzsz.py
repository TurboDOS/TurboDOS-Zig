#!/usr/bin/env python3
"""RZ, SZ, RX, SX, RB and SB against the host lrzsz programs, on the console.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_lrzsz.py [rv64] [rv32] [x64]

The guest command uses the session console as the line. The host program runs
on a pseudo-terminal, and the test passes bytes between that and QEMU.
ONLY=word runs the tests with that word in their name.
"""

from __future__ import annotations

import os
import pty
import random
import select
import shutil
import subprocess
import sys
import tempfile
import termios
import time
import tty

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_tcpip  # noqa: E402
from run_services import ARCHS  # noqa: E402
from run_sessions import QemuSession, rv32_bios_args, start_tdfsd  # noqa: E402

PROGRAMS = ["RZ", "SZ", "RX", "SX", "RB", "SB", "TYPE", "SHUTDOWN"]
PAYLOAD = bytes(range(256)) + b"LRZSZ-TEST\x00\x1aEND" + bytes(range(50))
assert len(PAYLOAD) % 128 != 0


class Host:
    def __init__(self, m: run_tcpip.Machine, files: dict[str, bytes]):
        m.runs += 1
        self.m = m
        self.drive = os.path.join(m.tmp, f"drive{m.runs}")
        os.makedirs(self.drive)
        for prog in PROGRAMS:
            dst = os.path.join(self.drive, f"{prog}.{m.ext}")
            shutil.copy(os.path.join(m.bin, f"{prog}.{m.ext}"), dst)
            os.setxattr(dst, "user.turbodos.attr", b"\x10")
        with open(os.path.join(self.drive, "SERVICES.SYS"), "wb") as f:
            f.write(b"")
        for name, data in files.items():
            with open(os.path.join(self.drive, name), "wb") as f:
                f.write(data)
        tdfsd, udp, machine_udp = start_tdfsd(m.tmp, self.drive, f"lrz{m.runs}")
        self.net = run_tcpip.Network(udp, machine_udp)
        self.net.start()
        # The monitor of -nographic takes an escape byte, and a packet can hold any byte.
        cmd = [
            m.qemu, "-m", "128M", "-display", "none",
            "-chardev", "stdio,id=console,signal=off",
            "-serial", "chardev:console",
            "-kernel", m.elf,
        ]
        if m.arch == "x64":
            cmd += ["-no-reboot"]
        else:
            cmd += ["-machine", "virt", "-global", "virtio-mmio.force-legacy=false"]
            if m.arch == "rv32":
                cmd += rv32_bios_args()
        cmd += [
            "-netdev",
            f"socket,id=n0,udp=127.0.0.1:{self.net.port.getsockname()[1]},localaddr=127.0.0.1:{machine_udp}",
            "-device",
            f"{'virtio-net-pci' if m.arch == 'x64' else 'virtio-net-device'},netdev=n0,mac={run_tcpip.MAC.hex(':')}",
        ]
        self.sess = QemuSession(cmd, tdfsd)
        self.sess.wait_for(b"0A}")

    def close(self) -> None:
        self.net.running = False
        self.sess.close()

    def __enter__(self) -> Host:
        return self

    def __exit__(self, *_) -> None:
        self.close()

    def read_drive(self, name: str) -> bytes:
        path = os.path.join(self.drive, name)
        for _ in range(40):
            if os.path.exists(path):
                with open(path, "rb") as f:
                    return f.read()
            time.sleep(0.1)
        raise AssertionError(f"{name} is not on the drive: {os.listdir(self.drive)}")


def need_programs() -> None:
    missing = [name for name in ("rz", "sz", "rx", "sx", "rb", "sb") if not shutil.which(name)]
    if missing:
        raise SystemExit(f"needs {', '.join(missing)} (package lrzsz)")


def pump(sess: QemuSession, master: int, proc: subprocess.Popen, timeout: float) -> bytes:
    """Bytes between QEMU and the host program, until the guest prompt."""
    if sess.buf:
        os.write(master, bytes(sess.buf))
        sess.buf.clear()
    out = bytearray()
    deadline = time.monotonic() + timeout
    qemu_fd = sess.proc.stdout.fileno()
    while time.monotonic() < deadline:
        if b"0A}" in out:
            return bytes(out)
        wait = min(0.2, deadline - time.monotonic())
        ready, _, _ = select.select([qemu_fd, master], [], [], max(0.01, wait))
        if qemu_fd in ready:
            chunk = os.read(qemu_fd, 4096)
            if not chunk:
                raise RuntimeError(f"QEMU EOF during transfer:\n{out.decode('latin1', 'replace')}")
            out.extend(chunk)
            os.write(master, chunk)
        if master in ready:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                chunk = b""
            if chunk:
                sess.proc.stdin.write(chunk)
                sess.proc.stdin.flush()
        if proc.poll() is not None and b"0A}" in out:
            return bytes(out)
    err = b""
    if proc.stderr:
        err = proc.stderr.read() or b""
    raise RuntimeError(
        f"timeout, host rc={proc.poll()}\n"
        f"{out.decode('latin1', 'replace')}\n"
        f"{err.decode('latin1', 'replace')}"
    )


def run_pair(h: Host, guest: str, host_argv: list[str], cwd: str, timeout: float = 60.0) -> bytes:
    h.sess.proc.stdin.write(guest.encode("ascii") + b"\r")
    h.sess.proc.stdin.flush()
    h.sess.wait_for(b"ready\r\n", timeout=15)
    master, slave = pty.openpty()
    tty.setraw(slave)
    attrs = termios.tcgetattr(slave)
    attrs[3] &= ~(termios.ECHO | termios.ICANON | termios.ISIG)
    termios.tcsetattr(slave, termios.TCSANOW, attrs)
    proc = subprocess.Popen(
        host_argv,
        stdin=slave,
        stdout=slave,
        stderr=subprocess.PIPE,
        cwd=cwd,
    )
    os.close(slave)
    try:
        out = pump(h.sess, master, proc, timeout)
        proc.wait(timeout=10)
        if proc.returncode not in (0, None):
            err = proc.stderr.read() if proc.stderr else b""
            raise AssertionError(f"{host_argv} rc={proc.returncode}\n{err.decode('latin1', 'replace')}\n{out!r}")
        return out
    finally:
        if proc.poll() is None:
            proc.kill()
        os.close(master)


def host_file(cwd: str, name: str) -> bytes:
    want = name.lower()
    for got in os.listdir(cwd):
        if got.lower() == want:
            with open(os.path.join(cwd, got), "rb") as f:
                return f.read()
    raise AssertionError(f"{name} not in {cwd}: {os.listdir(cwd)}")


def test_zmodem(m: run_tcpip.Machine) -> None:
    cwd = os.path.join(m.tmp, f"host{m.runs + 1}")
    os.makedirs(cwd)
    with open(os.path.join(cwd, "in.bin"), "wb") as f:
        f.write(PAYLOAD)
    with Host(m, {"OUT.BIN": PAYLOAD}) as h:
        run_pair(h, "SZ OUT.BIN", ["rz", "-b", "-y"], cwd)
        assert host_file(cwd, "OUT.BIN") == PAYLOAD
        run_pair(h, "RZ -y", ["sz", "-b", os.path.join(cwd, "in.bin")], cwd)
        assert h.read_drive("IN.BIN") == PAYLOAD


def test_ymodem(m: run_tcpip.Machine) -> None:
    cwd = os.path.join(m.tmp, f"host{m.runs + 1}")
    os.makedirs(cwd)
    with open(os.path.join(cwd, "in.bin"), "wb") as f:
        f.write(PAYLOAD)
    with Host(m, {"OUT.BIN": PAYLOAD}) as h:
        run_pair(h, "SB OUT.BIN", ["rb", "-b", "-y"], cwd)
        assert host_file(cwd, "OUT.BIN") == PAYLOAD
        run_pair(h, "RB -y", ["sb", "-b", os.path.join(cwd, "in.bin")], cwd)
        assert h.read_drive("IN.BIN") == PAYLOAD


def test_xmodem(m: run_tcpip.Machine) -> None:
    cwd = os.path.join(m.tmp, f"host{m.runs + 1}")
    os.makedirs(cwd)
    with open(os.path.join(cwd, "in.bin"), "wb") as f:
        f.write(PAYLOAD)
    with Host(m, {"OUT.BIN": PAYLOAD}) as h:
        run_pair(h, "SX OUT.BIN", ["rx", "-b", "out.bin"], cwd)
        got = host_file(cwd, "out.bin")
        assert got[: len(PAYLOAD)] == PAYLOAD, got[:20]
        run_pair(h, "RX -y IN.BIN", ["sx", "-b", os.path.join(cwd, "in.bin")], cwd)
        got = h.read_drive("IN.BIN")
        assert got[: len(PAYLOAD)] == PAYLOAD, got[:20]


def quiet(h: Host, seconds: float = 1.0) -> bytes:
    """What the console shows while nobody types."""
    deadline = time.monotonic() + seconds
    fd = h.sess.proc.stdout.fileno()
    while (left := deadline - time.monotonic()) > 0:
        if select.select([fd], [], [], left)[0]:
            h.sess.buf.extend(os.read(fd, 4096))
    out = bytes(h.sess.buf)
    h.sess.buf.clear()
    return out


def test_ends(m: run_tcpip.Machine) -> None:
    """Nothing of a transfer is left for the command line, and Ctrl-X ends one without a partner."""
    cwd = os.path.join(m.tmp, f"host{m.runs + 1}")
    os.makedirs(cwd)
    big = random.Random(7).randbytes(50001)
    with Host(m, {"BIG.BIN": big, "OUT.BIN": PAYLOAD}) as h:
        run_pair(h, "SZ BIG.BIN OUT.BIN", ["rz", "-b", "-y"], cwd)
        assert host_file(cwd, "BIG.BIN") == big and host_file(cwd, "OUT.BIN") == PAYLOAD
        assert (left := quiet(h)) == b"", left
        for cmd in ("RZ", "SZ OUT.BIN", "RB", "SB OUT.BIN", "RX NEW.BIN", "SX OUT.BIN"):
            h.sess.proc.stdin.write(cmd.encode() + b"\r")
            h.sess.wait_for(b"ready\r\n")
            time.sleep(0.5)
            h.sess.proc.stdin.write(b"\x18" * 8)
            out = h.sess.wait_for(b"0A}", timeout=8)
            assert b"failed" in out, out
            assert (left := quiet(h, 0.3)) == b"", left
        assert not [x for x in os.listdir(h.drive) if "$" in x or x == "NEW.BIN"]


def test_names(m: run_tcpip.Machine) -> None:
    """Without -y an older file stays, and the command says so. A name that isn't there is an error."""
    cwd = os.path.join(m.tmp, f"host{m.runs + 1}")
    os.makedirs(cwd)
    for name in ("old.bin", "new.bin"):
        with open(os.path.join(cwd, name), "wb") as f:
            f.write(PAYLOAD)
    sent = [os.path.join(cwd, "old.bin"), os.path.join(cwd, "new.bin")]
    with Host(m, {"OLD.BIN": b"older"}) as h:
        for cmd, host in (("RZ", "sz"), ("RB", "sb")):
            out = run_pair(h, cmd, [host, "-b", *sent], cwd)
            assert b"Not replaced: " in out, out
            assert h.read_drive("OLD.BIN") == b"older"
            assert h.read_drive("NEW.BIN") == PAYLOAD
            os.unlink(os.path.join(h.drive, "NEW.BIN"))
        for cmd, answer in (
            ("RX OLD.BIN", "OLD.BIN is there already"),
            ("SZ NO.BIN", "File NO.BIN not found"),
            ("SB NO.BIN", "File NO.BIN not found"),
            ("SX NO.BIN", "File NO.BIN not found"),
        ):
            out = h.sess.run_cmd(cmd)
            assert answer in out, out


TESTS = [
    t
    for t in (test_zmodem, test_ymodem, test_xmodem, test_ends, test_names)
    if os.environ.get("ONLY", "") in t.__name__
]


def run_arch(arch: str, tmp: str) -> int:
    m = run_tcpip.Machine(arch, tmp)
    for test in TESTS:
        start = time.monotonic()
        test(m)
        print(f"{arch}: {test.__name__} passed ({time.monotonic() - start:.0f} s)", flush=True)
    return 0


def main() -> int:
    need_programs()
    archs = [a.lower() for a in sys.argv[1:]] or list(ARCHS)
    for arch in archs:
        if arch not in ARCHS:
            raise SystemExit(f"Unknown architecture {arch!r} (rv64, rv32 or x64)")
    failed = 0
    with tempfile.TemporaryDirectory(prefix="tdos-lrzsz-") as tmp:
        for arch in archs:
            os.makedirs(os.path.join(tmp, arch))
            try:
                run_arch(arch, os.path.join(tmp, arch))
            except Exception as err:  # noqa: BLE001 - report it and go on
                print(f"{arch}: FAIL {type(err).__name__}: {err}", flush=True)
                failed += 1
    print("FAILED" if failed else f"ALL LRZSZ TESTS PASSED ({', '.join(archs)})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
