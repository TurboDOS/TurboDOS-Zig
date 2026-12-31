#!/usr/bin/env python3
"""TCP connections of programs (SOCMGR, TCPIP, ECHOD), end to end in QEMU on
RV64, RV32 and x86-64, with the TCP of Linux at the other end.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_sockets.py [rv64] [rv32] [x64]

Each machine gets a network namespace with a TAP interface, so nothing of the
host's network is used or changed. This needs `unshare` (util-linux), `ip`
(iproute2), /dev/net/tun and the right to make a user namespace. FUZZ_SECONDS
(default 10) says how long to send random and damaged packets.
"""

import concurrent.futures
import errno
import fcntl
import os
import random
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_tcpip  # noqa: E402
from run_services import ARCHS, expect, services, wait_state  # noqa: E402
from run_tcpip import CONFIG, MAC, Machine, checksum, ipv4  # noqa: E402

FUZZ_SECONDS = float(os.environ.get("FUZZ_SECONDS", "10"))
TAP_MAC = bytes.fromhex("020000000001")
HERE = "10.99.0.1"
THERE = "10.99.0.2"
SERVICES = "TCPIP,RESTART READY,TCPIP\nECHOD,RESTART READY AFTER=TCPIP,ECHOD\n"


class TapNetwork(run_tcpip.Network):
    """Passes frames between the machine, tdfsd and a TAP interface."""

    def __init__(self, tdfsd_udp: int, machine_udp: int):
        super().__init__(tdfsd_udp, machine_udp)
        self.tap = os.open("/dev/net/tun", os.O_RDWR)
        fcntl.ioctl(self.tap, 0x400454CA, struct.pack("16sH22x", b"tap0", 0x0002 | 0x1000))  # TAP, no header
        for cmd in (f"link set tap0 address {TAP_MAC.hex(':')} up", f"addr add {HERE}/24 dev tap0"):
            subprocess.run(["ip", *cmd.split()], check=True)
        self.loss = 0.0

    def run(self) -> None:
        fds = [self.port, self.uplink, self.tap]
        while self.running:
            for s in select.select(fds, [], [], 0.2)[0]:
                try:
                    frame = os.read(self.tap, 2048) if s is self.tap else s.recv(65536)
                    if s is self.uplink:
                        self.port.sendto(frame, self.machine)
                    elif s is self.port and frame[12:14] == b"\x88\xb5":
                        self.uplink.sendto(frame, self.tdfsd)
                    elif random.random() < self.loss:
                        pass
                    elif s is self.tap:
                        self.raw(frame)
                    else:
                        os.write(self.tap, frame)
                except OSError:
                    pass
        os.close(self.tap)


run_tcpip.Network = TapNetwork
run_tcpip.PROGRAMS += ["ECHOD", "SOCTST"]


def connect(port: int = 7, timeout: float = 10) -> socket.socket:
    return socket.create_connection((THERE, port), timeout=timeout)


def echo(size: int, timeout: float = 20, half_close: bool = True) -> None:
    data = random.randbytes(size)
    with connect(timeout=timeout) as s:
        got = bytearray()

        def read() -> None:
            while len(got) < size and (part := s.recv(65536)):
                got.extend(part)

        t = threading.Thread(target=read)
        t.start()
        s.sendall(data)
        if half_close:
            s.shutdown(socket.SHUT_WR)
        t.join(timeout)
        assert got == data, f"sent {size} bytes, got {len(got)}"
        if half_close:
            assert s.recv(1) == b"", "no end of the data"


def fails_with(want: int, call) -> None:
    try:
        call()
    except OSError as err:
        assert err.errno == want, err
    else:
        raise AssertionError(f"no {errno.errorcode[want]}")


def tcp_frame(src: bytes, port: int, dst_port: int, seq: int, ack: int, flags: int, data: bytes = b"") -> bytes:
    seg = struct.pack(">HHIIBBHHH", port, dst_port, seq, ack, 0x50, flags, 8192, 0, 0) + data
    pseudo = src + bytes([10, 99, 0, 2]) + struct.pack(">HH", 6, len(seg))
    seg = seg[:16] + struct.pack(">H", checksum(pseudo + seg)) + seg[18:]
    return MAC + TAP_MAC + b"\x08\0" + ipv4(src, bytes([10, 99, 0, 2]), 6, seg)


def test_server(m: Machine) -> None:
    sess, net = m.start({"SERVICES.SYS": SERVICES, "TCPIP.CFG": CONFIG})
    try:
        sess.wait_for(b"0A}")
        wait_state(sess, "ECHOD", "running", 15)
        for size in (0, 1, 1460, 1461, 100_000):
            echo(size)
        start = time.monotonic()
        echo(1_000_000, 60)
        print(f"{m.arch}: 1 MB there and back in {time.monotonic() - start:.1f} s", flush=True)
        fails_with(errno.ECONNREFUSED, lambda: connect(99))

        with concurrent.futures.ThreadPoolExecutor(20) as pool:
            list(pool.map(lambda _: echo(20_000, 30), range(60)))
        for _ in range(100):  # more than there are sockets, one after the other
            echo(10, half_close=False)

        # One that sends and never reads holds up nobody else.
        with connect() as slow:
            slow.setblocking(False)
            sent = 0
            for _ in range(20):
                try:
                    while True:
                        sent += slow.send(bytes(65536))
                except BlockingIOError:
                    time.sleep(0.05)
            echo(50_000)
            slow.setblocking(True)
            slow.shutdown(socket.SHUT_WR)
            got = 0
            while part := slow.recv(65536):
                got += len(part)
            assert got == sent, f"{got} of {sent}"

        # The other side goes away in the middle.
        for _ in range(40):
            s = connect()
            s.sendall(bytes(5000))
            s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            s.close()
        echo(1000)

        # Requests from machines that don't exist.
        for i in range(200):
            net.raw(tcp_frame(bytes([10, 99, 0, 50 + i % 100]), 1000 + i, 7, i, 0, 2))
        start = time.monotonic()
        while True:
            try:
                echo(1000, 5)
                break
            except OSError:
                assert time.monotonic() - start < 40, "nobody can connect after requests from nowhere"
                time.sleep(0.2)
        print(f"{m.arch}: connected {time.monotonic() - start:.1f} s after 200 false requests", flush=True)

        net.loss = 0.03
        with concurrent.futures.ThreadPoolExecutor(4) as pool:
            list(pool.map(lambda _: echo(30_000, 60, half_close=False), range(8)))
        net.loss = 0

        fuzz(m, sess, net)

        # TCPIP ends: connections break, and the service comes back by itself.
        s = connect()
        s.sendall(b"abc")
        assert s.recv(3) == b"abc"
        expect(sess.run_cmd("SERVICE RESTART TCPIP"), "TCPIP started")
        fails_with(errno.ECONNRESET, lambda: s.recv(1) or connect(99))
        start = time.monotonic()
        while True:
            try:
                echo(1000, 2)
                break
            except OSError:
                assert time.monotonic() - start < 15, sess.run_cmd("SERVICE LOG ECHOD")
                time.sleep(0.1)
        s = connect()
        expect(sess.run_cmd("SERVICE STOP ECHOD"), "ECHOD stopped")
        assert s.recv(1) == b"", "no end after the service was stopped"
        fails_with(errno.ECONNREFUSED, connect)
        assert all(row[0] in ("running", "stopped") for row in services(sess).values()), services(sess)
    finally:
        net.running = False
        sess.close()


def fuzz(m: Machine, sess, net: TapNetwork) -> None:
    """Random packets for port 7 and for connections that are open meanwhile."""
    seed = random.randrange(1 << 32)
    rnd = random.Random(seed)
    peer = bytes([10, 99, 0, 1])
    deadline = time.monotonic() + FUZZ_SECONDS
    sent = 0
    while time.monotonic() < deadline:
        conns = []
        for _ in range(4):
            try:
                conns.append(connect(timeout=1))
            except OSError:
                pass
        for _ in range(2000):
            if rnd.random() < 0.3:
                frame = run_tcpip.random_frame(rnd)
            else:
                src = peer if rnd.random() < 0.7 else bytes([10, 99, 0, rnd.randrange(3, 20)])
                port = rnd.choice(conns).getsockname()[1] if conns and rnd.random() < 0.7 else rnd.randrange(1, 65536)
                frame = tcp_frame(src, port, 7, rnd.randrange(1 << 32), rnd.randrange(1 << 32),
                                  rnd.choice([2, 16, 17, 18, 24, 4, 20, rnd.randrange(256)]),
                                  rnd.randbytes(rnd.choice([0, 1, 40, 1400])))
                if rnd.random() < 0.3:
                    frame = bytes(frame[:46]) + bytes([rnd.randrange(256)]) + bytes(frame[47:])
            net.raw(frame)
            sent += 1
            if sent % 20 == 0:
                time.sleep(0.004)
        for s in conns:
            s.close()
    start = time.monotonic()
    while True:
        # Some of them were false ARP packets: say again who we are.
        net.raw(b"\xff" * 6 + TAP_MAC + b"\x08\x06" + run_tcpip.arp(1, TAP_MAC, peer, bytes(6), bytes([10, 99, 0, 2])))
        try:
            echo(20_000, 5)
            break
        except (OSError, AssertionError):
            if time.monotonic() - start > 15:
                raise AssertionError(f"no echo after random packets, seed {seed}\n{sess.run_cmd('SERVICE LOG TCPIP')}")
            time.sleep(0.2)
    rows = services(sess)
    log = sess.run_cmd("SERVICE LOG TCPIP")
    assert rows["TCPIP"][0] == "running" and "internal error" not in log, f"seed {seed}: {rows}\n{log}"
    print(f"{m.arch}: {sent} random packets, no crash, echo again after {time.monotonic() - start:.1f} s", flush=True)


def serve(port: int, handler, rcvbuf: int = 0) -> None:
    listener = socket.create_server((HERE, port))
    if rcvbuf:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)

    def loop() -> None:
        while True:
            s, _ = listener.accept()
            threading.Thread(target=handler, args=(s,), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()


def echo_back(s: socket.socket) -> None:
    with s:
        while part := s.recv(65536):
            s.sendall(part)


def send_and_reset(s: socket.socket) -> None:
    s.sendall(bytes(12_000))
    time.sleep(0.03)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    s.close()


def test_programs(m: Machine) -> None:
    sess, net = m.start({"SERVICES.SYS": "TCPIP,RESTART READY OFF,TCPIP\n", "TCPIP.CFG": CONFIG})
    try:
        sess.wait_for(b"0A}")
        expect(sess.run_cmd("SOCTST INFO"), "INFO: NoNetwork")
        expect(sess.run_cmd("ECHOD"), "TCPIP does not run")
        sess.run_cmd("SERVICE START TCPIP")
        wait_state(sess, "TCPIP", "running", 10)
        expect(sess.run_cmd("SOCTST INFO"), f"ADDRESS {THERE}")
        for _ in range(2):
            out = sess.run_cmd("SOCTST ARGS")
            assert "8 LISTENERS" in out and "BAD" not in out, out

        serve(5007, echo_back)
        serve(5008, lambda s: s.close())
        serve(5011, send_and_reset)
        for _ in range(3):
            expect(sess.run_cmd(f"SOCTST SEND {HERE} 5007", timeout=30), "\nSAME\r\n")
        expect(sess.run_cmd(f"SOCTST DROP {HERE} 5011", timeout=60), "DROPPED")
        expect(sess.run_cmd(f"SOCTST TRY {HERE} 5008"), "RECEIVED 0")
        expect(sess.run_cmd(f"SOCTST TRY {HERE} 5009"), "TRY: Refused")
        # A side that never reads loses the connection a minute after the program has closed it.
        slow: list[socket.socket] = []
        serve(5010, slow.append, rcvbuf=4096)
        expect(sess.run_cmd(f"SOCTST FILL {HERE} 5010"), "FILLED")
        filled = time.monotonic()
        end = select.poll()
        end.register(slow[0], 0)

        expect(sess.run_cmd("SOCTST TRY 10.99.0.77 5009", timeout=45), "TRY: TimedOut")

        # Once a program says that it listens, nobody is refused.
        for _ in range(40):
            sess.run_cmd("SOCTST BYE 4000", expect_prompt=b"LISTENS")
            with connect(4000) as s:
                while s.recv(100):
                    pass
            sess.wait_for(b"0A}")

        # The same port of the other side again, while the old connection waits for late packets.
        for _ in range(3):
            sess.run_cmd("SOCTST BYE 4000", expect_prompt=b"LISTENS")
            start = time.monotonic()
            with socket.create_connection((THERE, 4000), timeout=20, source_address=(HERE, 45678)) as s:
                took = time.monotonic() - start
                while s.recv(100):
                    pass
            sess.wait_for(b"0A}")
            assert took < 3, f"a connection from the same port took {took:.1f} s"

        # However a program ends, its connection does too.
        for mode, how in (("BYE", b"GOOD BYE"), ("FAULT", b""), ("HOLD", b"")):
            sess.run_cmd(f"SOCTST {mode} 4000", expect_prompt=b"LISTENS")
            with connect(4000) as s:
                sess.wait_for(f"FROM {HERE} {s.getsockname()[1]}".encode())
                if mode == "HOLD":
                    sess.proc.stdin.write(b"\x13\x03")
                got = b""
                while part := s.recv(100):
                    got += part
                assert got == how, got
            sess.wait_for(b"0A}")
            fails_with(errno.ECONNREFUSED, lambda: connect(4000))
        # Ctrl-C also ends a program that waits in a call.
        sess.run_cmd("SOCTST HOLD 4000", expect_prompt=b"LISTENS")
        sess.proc.stdin.write(b"\x13\x03")
        sess.wait_for(b"0A}")

        # ECHOD at the prompt, when TCPIP stops and comes back.
        sess.run_cmd("ECHOD 5000", expect_prompt=b"Q ends it\r\n")
        with connect(5000) as s:
            s.sendall(b"hello")
            assert s.recv(5) == b"hello"
            sess.proc.stdin.write(b"q")
            sess.wait_for(b"0A}")
            assert s.recv(5) == b""
        events = end.poll(90_000)
        assert events and 50 < time.monotonic() - filled < 80, f"{events} after {time.monotonic() - filled:.0f} s"
    finally:
        net.running = False
        sess.close()


def test_unprivileged(m: Machine) -> None:
    tmp = os.path.join(m.tmp, "user3")
    os.makedirs(tmp)
    sess, net = Machine(m.arch, tmp, autusr="0x03", netfrm="NETFRM\nSOCMGR\n").start(
        {"SERVICES.SYS": "TCPIP,READY,TCPIP\n", "TCPIP.CFG": CONFIG})
    try:
        sess.wait_for(b"3A}")
        wait_state(sess, "TCPIP", "running", 15, prompt=b"3A}")
        expect(sess.run_cmd("ECHOD 1023", b"3A}"), "privileged users only")
        sess.run_cmd("ECHOD 1024", expect_prompt=b"Q ends it\r\n")
        with connect(1024) as s:
            s.sendall(b"hello")
            assert s.recv(5) == b"hello"
        sess.proc.stdin.write(b"q")
        sess.wait_for(b"3A}")
    finally:
        net.running = False
        sess.close()


TESTS = (test_programs, test_server, test_unprivileged)
NETFRM = "NETFRM\nSOCMGR\n"
NAME = "SOCKET"


def run_arch(arch: str, tmp: str) -> int:
    subprocess.run(["ip", "link", "set", "lo", "up"], check=True)
    machine = Machine(arch, tmp, netfrm=NETFRM)
    failed = 0
    for test in TESTS:
        start = time.monotonic()
        try:
            test(machine)
            print(f"{arch} {test.__name__}: PASS ({time.monotonic() - start:.0f} s)", flush=True)
        except Exception as err:  # noqa: BLE001 - report it and go on with the next test
            line = err.__traceback__.tb_next.tb_lineno
            print(f"{arch} {test.__name__}: FAIL in line {line}: {type(err).__name__} {err}", flush=True)
            failed += 1
    return failed


def main(script: str = os.path.abspath(__file__)) -> int:
    if len(sys.argv) == 4 and sys.argv[1] == "--inside":
        return run_arch(sys.argv[2], sys.argv[3])
    archs = [a.lower() for a in sys.argv[1:]] or list(ARCHS)
    for arch in archs:
        if arch not in ARCHS:
            raise SystemExit(f"Unknown architecture {arch!r} (rv64, rv32 or x64)")
    inside = ["unshare", "--user", "--map-root-user", "--net", "--kill-child"]
    if not shutil.which("ip") or subprocess.run([*inside, "test", "-w", "/dev/net/tun"]).returncode != 0:
        raise SystemExit("This test needs `unshare`, `ip`, /dev/net/tun and the right to make a user namespace")
    with tempfile.TemporaryDirectory(prefix="tdos-sockets-") as tmp:
        procs = []
        for arch in archs:
            os.makedirs(os.path.join(tmp, arch))
            procs.append(subprocess.Popen([*inside, sys.executable, script, "--inside", arch,
                                           os.path.join(tmp, arch)]))
        failed = [a for a, p in zip(archs, procs) if p.wait() != 0]
    print("FAILED: " + ", ".join(failed) if failed else f"ALL {NAME} TESTS PASSED ({', '.join(archs)})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
