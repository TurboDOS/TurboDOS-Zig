#!/usr/bin/env python3
"""IP frames for programs (NETFRM) and TCPIP, end to end in QEMU on RV64, RV32
and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_tcpip.py [rv64] [rv32] [x64]

The script is the network: it passes link frames between the machine and tdfsd,
and plays the other computers itself, frame by frame. So it needs no rights and
no network of the host. FUZZ_SECONDS (default 15) says how long it sends random
and damaged packets.
"""

import concurrent.futures
import os
import queue
import random
import re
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
from run_services import ARCHS, expect, services, wait_state  # noqa: E402
from run_sessions import ROOT, ZIG, QemuSession, make_par, rv32_bios_args, start_tdfsd  # noqa: E402

FUZZ_SECONDS = float(os.environ.get("FUZZ_SECONDS", "15"))
PROGRAMS = ["SERVICE", "NETTST", "TCPIP", "SHUTDOWN", "VER", "TYPE", "RAW8TST"]
MAC = bytes.fromhex("525400000a01")
IP = bytes([10, 99, 0, 2])
PEER_MAC = bytes.fromhex("020000000001")
PEER = bytes([10, 99, 0, 1])
GATEWAY_MAC = bytes.fromhex("0200000000fe")
GATEWAY = bytes([10, 99, 0, 254])
FAR = bytes([172, 16, 5, 5])
EVERYONE = b"\xff" * 6
CONFIG = "; the test network\nADDRESS 10.99.0.2\nMASK 255.255.255.0\nGATEWAY 10.99.0.254\n"


def checksum(data: bytes) -> int:
    if len(data) % 2:
        data += b"\0"
    total = sum(struct.unpack(f">{len(data) // 2}H", data))
    while total > 0xFFFF:
        total = (total & 0xFFFF) + (total >> 16)
    return ~total & 0xFFFF


def ipv4(src: bytes, dst: bytes, proto: int, payload: bytes, ident: int = 1, frag: int = 0) -> bytes:
    head = struct.pack(">BBHHHBBH4s4s", 0x45, 0, 20 + len(payload), ident, frag, 64, proto, 0, src, dst)
    return head[:10] + struct.pack(">H", checksum(head)) + head[12:] + payload


def echo(kind: int, ident: int, seq: int, data: bytes) -> bytes:
    msg = struct.pack(">BBHHH", kind, 0, 0, ident, seq) + data
    return msg[:2] + struct.pack(">H", checksum(msg)) + msg[4:]


def arp(op: int, smac: bytes, sip: bytes, tmac: bytes, tip: bytes) -> bytes:
    return struct.pack(">HHBBH", 1, 0x0800, 6, 4, op) + smac + sip + tmac + tip


class Network(threading.Thread):
    """All cables of one machine, and the computers at the other ends."""

    def __init__(self, tdfsd_udp: int, machine_udp: int):
        super().__init__(daemon=True)
        self.machine = ("127.0.0.1", machine_udp)
        self.tdfsd = ("127.0.0.1", tdfsd_udp)
        self.port = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.uplink = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        for s in (self.port, self.uplink):
            s.bind(("127.0.0.1", 0))
            s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 20)
        self.frames: queue.Queue[bytes] = queue.Queue()
        self.running = True
        self.tdfsd_gone = False
        self.arps = 0  # requests of the machine

    def run(self) -> None:
        while self.running:
            for s in select.select([self.port, self.uplink], [], [], 0.2)[0]:
                try:
                    frame = s.recv(65536)
                    if self.tdfsd_gone and (s is self.uplink or frame[12:14] == b"\x88\xb5"):
                        pass
                    elif s is self.uplink:
                        self.port.sendto(frame, self.machine)
                    elif frame[12:14] == b"\x88\xb5":
                        self.uplink.sendto(frame, self.tdfsd)
                    else:
                        self.neighbours(frame)
                except OSError:
                    pass  # the other side is not there yet

    def neighbours(self, frame: bytes) -> None:
        """Answers ARP for the computers that exist, and keeps the rest."""
        if frame[12:14] == b"\x08\x06" and frame[20:22] == b"\0\1":
            self.arps += 1
            mac = {PEER: PEER_MAC, GATEWAY: GATEWAY_MAC}.get(frame[38:42])
            if mac:
                self.send(b"\x08\x06", arp(2, mac, frame[38:42], frame[22:28], frame[28:32]), src=mac)
        self.frames.put(frame)

    def send(self, kind: bytes, payload: bytes, dst: bytes = MAC, src: bytes = PEER_MAC) -> None:
        self.raw((dst + src + kind + payload).ljust(60, b"\0"))

    def raw(self, frame: bytes) -> None:
        try:
            self.port.sendto(frame, self.machine)
        except OSError:
            pass

    def wait(self, match, seconds: float = 5.0) -> bytes | None:
        deadline = time.monotonic() + seconds
        while (rem := deadline - time.monotonic()) > 0:
            try:
                frame = self.frames.get(timeout=rem)
            except queue.Empty:
                return None
            if match(frame):
                return frame
        return None

    def first_ping(self, data: bytes, **how) -> bytes | None:
        """TCPIP asks for the MAC address of a computer that it does not know, and
        loses the answer to the first ping meanwhile. The second one must work."""
        lost = self.ping(1000, data, 1, **how)
        assert lost is None, "the first ping was answered: this can be simpler now"
        assert self.arps == 1, f"{self.arps} ARP requests"
        return self.ping(1001, data, **how)

    def ping(self, seq: int, data: bytes, seconds: float = 5.0, src: bytes = PEER, dst: bytes = IP, mac: bytes = MAC,
             src_mac: bytes = PEER_MAC, damage: bool = False) -> bytes | None:
        """One echo request. Returns the frame of the right answer."""
        msg = echo(8, 0x77, seq, data)
        if damage:
            msg = msg[:2] + bytes([msg[2] ^ 1]) + msg[3:]
        self.send(b"\x08\0", ipv4(src, dst, 1, msg), dst=mac, src=src_mac)
        want = ipv4(IP, src, 1, echo(0, 0x77, seq, data))
        return self.wait(lambda f: f[12:14] == b"\x08\0" and f[23] == 1 and f[26:34] == want[12:20]
                         and f[34:14 + len(want)] == want[20:] and checksum(f[14:34]) == 0, seconds)


class Machine:
    def __init__(self, arch: str, tmp: str, autusr: str = "0x80", netfrm: str = "NETFRM\n"):
        modules, elf, self.ext, self.qemu = ARCHS[arch]
        self.arch, self.tmp, self.runs = arch, tmp, 0
        gen = os.path.join(tmp, "NET.GEN")
        with open(gen, "w") as f:
            f.write(f"{modules}\nSTDSLAVE\nCONUART\nCKTVIO\nSVCMGR\n{netfrm}")
        with open(os.path.join(tmp, "NET.PAR"), "w") as f:
            f.write(make_par("0x80,(0x0101)", tpamb=8).replace("AUTUSR = 0x80", f"AUTUSR = {autusr}")
                    + 'SVCFN = 0,"SERVICES","SYS"\n')
        self.bin = os.path.join(tmp, "out", "bin")
        subprocess.run([ZIG, "build", f"-Dgen={gen}", "-p", os.path.join(tmp, "out")], cwd=ROOT, check=True)
        self.elf = os.path.join(self.bin, elf)

    def start(self, files: dict[str, str]) -> tuple[QemuSession, Network]:
        self.runs += 1
        drive = os.path.join(self.tmp, f"drive{self.runs}")
        os.makedirs(drive)
        for prog in PROGRAMS:
            dst = os.path.join(drive, f"{prog}.{self.ext}")
            shutil.copy(os.path.join(self.bin, f"{prog}.{self.ext}"), dst)
            os.setxattr(dst, "user.turbodos.attr", b"\x10")
        for name, text in files.items():
            with open(os.path.join(drive, name), "wb") as f:
                f.write(text.replace("\n", "\r\n").encode("ascii"))
        tdfsd, udp, machine_udp = start_tdfsd(self.tmp, drive, f"net{self.runs}")
        net = Network(udp, machine_udp)
        net.start()
        cmd = [self.qemu, "-m", "128M", "-nographic", "-kernel", self.elf]
        if self.arch == "x64":
            cmd += ["-no-reboot"]
        else:
            cmd += ["-machine", "virt", "-global", "virtio-mmio.force-legacy=false"]
            if self.arch == "rv32":
                cmd += rv32_bios_args()
        cmd += [
            "-netdev", f"socket,id=n0,udp=127.0.0.1:{net.port.getsockname()[1]},localaddr=127.0.0.1:{machine_udp}",
            "-device", f"{'virtio-net-pci' if self.arch == 'x64' else 'virtio-net-device'},netdev=n0,mac={MAC.hex(':')}",
        ]
        return QemuSession(cmd, tdfsd), net


def test_ping(m: Machine) -> None:
    lines = "".join(f"LINE {i:05d} OF A FILE THAT TAKES A WHILE\n" for i in range(3000))
    sess, net = m.start({"SERVICES.SYS": "TCPIP,RESTART READY,TCPIP", "TCPIP.CFG": CONFIG, "LONG.TXT": lines})
    try:
        sess.wait_for(b"0A}")
        wait_state(sess, "TCPIP", "running", 15)
        expect(sess.run_cmd("SERVICE LOG TCPIP"), "TCPIP: address 10.99.0.2/24")

        # ARP for our address, and not for others.
        for ip, answers in ((IP, True), (bytes([10, 99, 0, 3]), False)):
            net.send(b"\x08\x06", arp(1, PEER_MAC, PEER, bytes(6), ip), dst=EVERYONE)
            want = PEER_MAC + MAC + b"\x08\x06" + arp(2, MAC, ip, PEER_MAC, PEER)
            got = net.wait(lambda f, w=want: f[:42] == w, 5 if answers else 0.5)
            assert (got is not None) == answers, f"ARP for {ip.hex('.')}: {got}"

        for size in (0, 1, 17, 18, 19, 56, 1000, 1471, 1472):
            assert net.ping(size, random.randbytes(size)), f"no answer to a ping of {size} bytes"
        # A request in two pieces, in the wrong order.
        msg = echo(8, 0x77, 7, bytes(range(200)))
        net.send(b"\x08\0", ipv4(PEER, IP, 1, msg[80:], 9, 10))
        net.send(b"\x08\0", ipv4(PEER, IP, 1, msg[:80], 9, 0x2000))
        assert net.wait(lambda f: f[12:14] == b"\x08\0" and f[34] == 0 and f[42:242] == msg[8:]), "no answer to pieces"

        assert net.ping(1, b"damaged", 0.5, damage=True) is None
        assert net.ping(2, b"other address", 0.5, dst=bytes([10, 99, 0, 3])) is None
        assert net.ping(3, b"other card", 0.5, mac=bytes.fromhex("525400000a02")) is None
        # From another network: the answer goes to the gateway.
        net.arps = 0
        got = net.first_ping(b"from far away", src=FAR, src_mac=GATEWAY_MAC)
        assert got and got[:6] == GATEWAY_MAC, got

        # Nothing listens: TCP and UDP say so.
        syn = struct.pack(">HHIIBBHHH", 40000, 23, 1000, 0, 0x50, 2, 8192, 0, 0)
        pseudo = PEER + IP + struct.pack(">HH", 6, len(syn))
        syn = syn[:16] + struct.pack(">H", checksum(pseudo + syn)) + syn[18:]
        net.send(b"\x08\0", ipv4(PEER, IP, 6, syn))
        assert net.wait(lambda f: f[23] == 6 and f[47] & 4 and f[42:46] == struct.pack(">I", 1001)), "no RST"
        net.send(b"\x08\0", ipv4(PEER, IP, 17, struct.pack(">HHHH", 4000, 9, 12, 0) + b"abcd"))
        assert net.wait(lambda f: f[23] == 1 and f[34:36] == b"\3\3"), "no answer for a closed UDP port"

        # Many pings while a file comes over the same card: the file is right, and few pings are lost.
        stop = threading.Event()
        count = [0, 0]

        def many() -> None:
            seq = 100
            while not stop.is_set():
                seq = seq % 60000 + 1
                count[0] += 1
                count[1] += net.ping(seq, random.randbytes(1400), 1.0) is not None

        t = threading.Thread(target=many)
        t.start()
        try:
            out = sess.run_cmd("TYPE LONG.TXT", timeout=60)
        finally:
            stop.set()
            t.join()
        assert lines.replace("\n", "\r\n") in out, "the file came wrong"
        assert count[0] >= 20 and count[1] >= count[0] * 0.95, f"{count[1]} of {count[0]} pings answered"
        print(f"{m.arch}: {count[1]} of {count[0]} pings answered beside a file transfer", flush=True)

        # A program that polls the keyboard in a loop doesn't keep TCPIP from running.
        sess.run_cmd("RAW8TST LOOP", b"RAW8_READY")
        start = time.monotonic()
        for seq in range(5000):
            assert net.ping(1000 + seq, b"x" * 1000, 2), f"no answer beside a program that polls, ping {seq}"
        print(f"{m.arch}: 5000 pings beside a program that polls took {time.monotonic() - start:.1f} s", flush=True)
        sess.proc.stdin.write(b"X")  # not what it expects, so it ends
        sess.wait_for(b"0A}")

        # Without its file server, the machine still answers, and then goes on.
        net.tdfsd_gone = True
        for seq in range(30):
            assert net.ping(200 + seq, b"no tdfsd"), "no answer without tdfsd"
            time.sleep(0.2)
        net.tdfsd_gone = False
        expect(sess.run_cmd("TYPE TCPIP.CFG", timeout=30), "GATEWAY 10.99.0.254")

        # A burst that is longer than the ring loses frames, but not the service.
        for seq in range(300):
            net.send(b"\x08\0", ipv4(PEER, IP, 1, echo(8, 0x78, seq, bytes(1000))))
        time.sleep(1)
        assert net.ping(9, b"after the burst")

        # Stop and start again: no answer in between.
        begin = time.monotonic()
        expect(sess.run_cmd("SERVICE STOP TCPIP"), "TCPIP stopped")
        assert time.monotonic() - begin < 3, "TCPIP did not end by itself"
        assert net.ping(10, b"stopped", 0.7) is None
        expect(sess.run_cmd("SERVICE START TCPIP"), "TCPIP started")
        net.arps = 0
        assert net.first_ping(b"again")

        fuzz(m, sess, net)
        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.wait(timeout=15)
    finally:
        net.running = False
        sess.close()


def counters(sess: QemuSession) -> list[int]:
    out = sess.run_cmd("NETTST COUNT", timeout=20)
    return [int(n) for n in re.search(r"RECEIVED (\d+) DROPPED (\d+) SENT (\d+) END", out).groups()]


def fuzz(m: Machine, sess: QemuSession, net: Network) -> None:
    seed = random.randrange(1 << 32)
    rnd = random.Random(seed)
    taken = lost = 0
    last = counters(sess)
    deadline = time.monotonic() + FUZZ_SECONDS
    while time.monotonic() < deadline:
        for _ in range(500):  # the counters have 16 bits
            for _ in range(20):
                net.raw(random_frame(rnd))
            time.sleep(0.004)
            while not net.frames.empty():
                net.frames.get()
        now = counters(sess)
        taken += (now[0] - last[0]) % 65536
        lost += (now[1] - last[1]) % 65536
        last = now
    assert taken > 1000 * min(FUZZ_SECONDS, 5), f"only {taken} random packets reached TCPIP"
    time.sleep(1)
    for seq in range(5):  # its ARP entry for us may be damaged: any new request repairs it
        net.send(b"\x08\x06", arp(1, PEER_MAC, PEER, bytes(6), IP), dst=EVERYONE)
        if net.ping(500 + seq, b"after random packets", 2):
            break
    else:
        raise AssertionError(f"no answer after random packets, seed {seed}\n" + sess.run_cmd("SERVICE LOG TCPIP"))
    row = services(sess)["TCPIP"]
    log = sess.run_cmd("SERVICE LOG TCPIP")
    assert row[0] == "running" and "internal error" not in log and "fault" not in log, f"seed {seed}: {row}\n{log}"
    print(f"{m.arch}: TCPIP took {taken} random and damaged packets (and {lost} were lost), no crash", flush=True)


def random_frame(rnd: random.Random) -> bytes:
    """Mostly packets that are right at first sight: checksums fit after the damage."""
    src = rnd.choice([PEER, PEER, GATEWAY, FAR, rnd.randbytes(4)])
    kind = rnd.randrange(8)
    if kind == 0:
        body = arp(rnd.choice([1, 2, rnd.randrange(65536)]), rnd.randbytes(6), src, bytes(6), rnd.choice([IP, src]))
        return MAC + PEER_MAC + b"\x08\x06" + damaged(rnd, body)
    if kind == 1:
        return MAC + PEER_MAC + rnd.choice([b"\x08\0", b"\x08\x06"]) + rnd.randbytes(rnd.randrange(1501))
    proto = rnd.choice([1, 1, 2, 6, 17, rnd.randrange(256)])
    data = rnd.randbytes(rnd.choice([0, 1, 8, 20, 60, 200, 1400]))
    if proto == 1:
        data = echo(rnd.choice([0, 3, 5, 8, 8, 11, rnd.randrange(256)]), 0x99, 1, data)
    elif proto == 2:
        data = bytes([rnd.choice([0x11, 0x16, 0x17]), rnd.randrange(256), 0, 0]) + rnd.choice([bytes(4), rnd.randbytes(4)])
    if rnd.random() < 0.5:
        data = damaged(rnd, data)
    where = {1: 2, 2: 2, 6: 16, 17: 6}.get(proto)
    if where is not None and len(data) >= where + 2:
        data = data[:where] + b"\0\0" + data[where + 2:]
        pseudo = src + IP + struct.pack(">HH", proto, len(data)) if proto in (6, 17) else b""
        data = data[:where] + struct.pack(">H", checksum(pseudo + data)) + data[where + 2:]
    frag = rnd.choice([0, 0, 0, 0x2000, rnd.randrange(65536), rnd.randrange(200) | rnd.choice([0, 0x2000])])
    packet = bytearray(ipv4(src, rnd.choice([IP, IP, IP, EVERYONE[:4]]), proto, data, rnd.randrange(4), frag))
    if rnd.random() < 0.3:
        packet[rnd.choice([0, 2, 3, 6, 8, 9])] = rnd.randrange(256)
        head = min((packet[0] & 15) * 4, len(packet))
        if head >= 20:
            packet[10:12] = b"\0\0"
            packet[10:12] = struct.pack(">H", checksum(bytes(packet[:head])))
    if rnd.random() < 0.1:
        packet = packet[:rnd.randrange(len(packet) + 1)]
    return MAC + PEER_MAC + b"\x08\0" + bytes(packet[:1500])


def damaged(rnd: random.Random, data: bytes) -> bytes:
    out = bytearray(data)
    for _ in range(rnd.randrange(4)):
        if out:
            out[rnd.randrange(len(out))] = rnd.choice([0, 1, 0x7F, 0x80, 0xFF, rnd.randrange(256)])
    return bytes(out[:rnd.randrange(len(out) + 1)] if rnd.random() < 0.2 else out)


def test_claim(m: Machine) -> None:
    """The claim ends with its program, however it ends."""
    text = "CRASH,RESTART READY OFF,NETTST FAULT\nHANG,OFF READY,NETTST HANG\nTCPIP,OFF RESTART READY,TCPIP A:OTHER.CFG\n"
    bad = CONFIG.replace("GATEWAY 10", "GATEWAY 11")
    sess, net = m.start({"SERVICES.SYS": text, "TCPIP.CFG": bad, "OTHER.CFG": CONFIG})
    try:
        sess.wait_for(b"0A}")
        expect(sess.run_cmd("NETTST BEFORE"), "OWNER 0\r\n")
        expect(sess.run_cmd("NETTST ARGS"), f"CLAIMED {MAC.hex()}", "ARGS OK")
        for mode in ("EXIT", "FAULT", "EXIT"):
            expect(sess.run_cmd(f"NETTST {mode}"), "CLAIMED")
        sess.run_cmd("SERVICE START CRASH")
        time.sleep(1.5)  # it crashes, and is started again after a second
        expect(sess.run_cmd("SERVICE LOG CRASH"), "CLAIMED", "Program fault")
        sess.run_cmd("SERVICE STOP CRASH")
        expect(sess.run_cmd("NETTST EXIT"), "CLAIMED")

        expect(sess.run_cmd("SERVICE START HANG"), "HANG started")
        expect(sess.run_cmd("NETTST EXIT"), "CLAIM: Busy")
        assert "OWNER 0" not in sess.run_cmd("NETTST BEFORE")
        expect(sess.run_cmd("TCPIP A:OTHER.CFG"), "Another program has the network card")
        expect(sess.run_cmd("SERVICE STOP HANG"), "HANG stopped")
        for mode in ("SPIN", "HANG"):
            sess.run_cmd(f"NETTST {mode}", expect_prompt=b"CLAIMED")
            sess.proc.stdin.write(b"\x13\x03")
            sess.wait_for(b"0A}")
            expect(sess.run_cmd("NETTST BEFORE"), "OWNER 0\r\n")

        # At the prompt, with mistakes in the file and without a file.
        expect(sess.run_cmd("TCPIP"), "A:TCPIP.CFG, line 4: the gateway must be")
        expect(sess.run_cmd("TCPIP NO.CFG"), "NO.CFG: file not found")
        expect(sess.run_cmd("TCPIP A:*.CFG"), "invalid filename")
        expect(sess.run_cmd("TCPIP OTHER.CFG", expect_prompt=b"Q ends it\r\n"), "address 10.99.0.2/24")
        net.arps = 0
        assert net.first_ping(b"at the prompt")
        sess.proc.stdin.write(b"xq")
        sess.wait_for(b"0A}")
        assert net.ping(2, b"ended", 0.5) is None
        expect(sess.run_cmd("SERVICE START TCPIP"), "TCPIP started")
        net.arps = 0
        assert net.first_ping(b"as a service")
    finally:
        net.running = False
        sess.close()


def test_unprivileged(m: Machine) -> None:
    tmp = os.path.join(m.tmp, "user3")
    os.makedirs(tmp)
    sess, net = Machine(m.arch, tmp, autusr="0x03").start({"TCPIP.CFG": CONFIG})
    try:
        sess.wait_for(b"3A}")
        expect(sess.run_cmd("NETTST EXIT", b"3A}"), "CLAIM: NotPrivileged")
        expect(sess.run_cmd("TCPIP", b"3A}"), "Privileged users only")
    finally:
        net.running = False
        sess.close()


def test_without_module(m: Machine) -> None:
    tmp = os.path.join(m.tmp, "none")
    os.makedirs(tmp)
    sess, net = Machine(m.arch, tmp, netfrm="").start({"TCPIP.CFG": CONFIG})
    try:
        sess.wait_for(b"0A}")
        expect(sess.run_cmd("NETTST EXIT"), "CLAIM: NoInterface")
        expect(sess.run_cmd("TCPIP"), "This system has no network card for TCPIP")
    finally:
        net.running = False
        sess.close()


def run_arch(arch: str, tmp: str) -> list[str]:
    os.makedirs(os.path.join(tmp, arch))
    machine = Machine(arch, os.path.join(tmp, arch))
    failed = []
    for test in (test_claim, test_ping, test_unprivileged, test_without_module):
        start = time.monotonic()
        try:
            test(machine)
            print(f"{arch} {test.__name__}: PASS ({time.monotonic() - start:.0f} s)", flush=True)
        except Exception as err:  # noqa: BLE001 - report it and go on with the next test
            print(f"{arch} {test.__name__}: FAIL in line {err.__traceback__.tb_next.tb_lineno}: "
                  f"{type(err).__name__} {err}", flush=True)
            failed.append(f"{arch} {test.__name__}")
    return failed


def main() -> int:
    archs = [a.lower() for a in sys.argv[1:]] or list(ARCHS)
    for arch in archs:
        if arch not in ARCHS:
            raise SystemExit(f"Unknown architecture {arch!r} (rv64, rv32 or x64)")
    with tempfile.TemporaryDirectory(prefix="tdos-tcpip-") as tmp:
        with concurrent.futures.ThreadPoolExecutor() as pool:
            failed = sum(pool.map(lambda a: run_arch(a, tmp), archs), [])
    print("FAILED: " + ", ".join(failed) if failed else f"ALL TCPIP TESTS PASSED ({', '.join(archs)})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
