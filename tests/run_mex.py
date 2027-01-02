#!/usr/bin/env python3
"""MEX file transfer, paths, capture and TCP, end to end in QEMU on RV64, RV32 and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_mex.py [rv64] [rv32] [x64]

The host end of a serial port speaks XMODEM, YMODEM, ZMODEM or Kermit. TCP tests
call a host listener, as `run_sockets.py` does, and need `unshare`, `ip` and
/dev/net/tun. ONLY=word runs the tests with that word in their name.
"""

from __future__ import annotations

import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_tcpip  # noqa: E402
from run_serial import PORTS, Line  # noqa: E402
from run_services import ARCHS, shutdown, wait_state  # noqa: E402
from run_sessions import QemuSession, rv32_bios_args, start_tdfsd  # noqa: E402

run_tcpip.PROGRAMS += ["MEX", "TYPE", "SHUTDOWN"]

# Not a multiple of 128, with a 0 and a Ctrl-Z in the middle.
PAYLOAD = bytes(range(256)) + b"MEX-TEST\x00\x1aEND" + bytes(range(50))
PATH_PAYLOAD = b"path-file-" + bytes(range(40)) + b"\x00done"
assert len(PAYLOAD) % 128 != 0


def crc16(data: bytes) -> int:
    crc = 0
    for b in data:
        crc ^= b << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return crc


def crc32(data: bytes) -> int:
    crc = 0xFFFFFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ (0xEDB88320 if crc & 1 else 0)
    return (~crc) & 0xFFFFFFFF


class Host:
    def __init__(self, m: run_tcpip.Machine, files: dict[str, bytes]):
        devices, self.channels = PORTS[m.arch]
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
        m.runs += 1
        drive = os.path.join(m.tmp, f"drive{m.runs}")
        os.makedirs(drive)
        self.drive = drive
        for prog in run_tcpip.PROGRAMS:
            dst = os.path.join(drive, f"{prog}.{m.ext}")
            shutil.copy(os.path.join(m.bin, f"{prog}.{m.ext}"), dst)
            os.setxattr(dst, "user.turbodos.attr", b"\x10")
        with open(os.path.join(drive, "SERVICES.SYS"), "wb") as f:
            f.write(b"")
        for name, data in files.items():
            path = os.path.join(drive, name)
            os.makedirs(os.path.dirname(path) or drive, exist_ok=True)
            with open(path, "wb") as f:
                f.write(data)
        tdfsd, udp, machine_udp = start_tdfsd(m.tmp, drive, f"net{m.runs}")
        net = run_tcpip.Network(udp, machine_udp)
        net.start()
        cmd = [m.qemu, "-m", "128M", "-nographic", "-kernel", m.elf]
        if m.arch == "x64":
            cmd += ["-no-reboot"]
        else:
            cmd += ["-machine", "virt", "-global", "virtio-mmio.force-legacy=false"]
            if m.arch == "rv32":
                cmd += rv32_bios_args()
        cmd += [
            "-netdev",
            f"socket,id=n0,udp=127.0.0.1:{net.port.getsockname()[1]},localaddr=127.0.0.1:{machine_udp}",
            "-device",
            f"{'virtio-net-pci' if m.arch == 'x64' else 'virtio-net-device'},netdev=n0,mac={run_tcpip.MAC.hex(':')}",
        ]
        self.sess, self.net = QemuSession(cmd + args, tdfsd), net
        deadline = time.monotonic() + 10
        while not all(os.path.exists(p) for p in self.paths):
            assert time.monotonic() < deadline
            time.sleep(0.05)
        self.line = Line(self.paths[0])
        self.sess.wait_for(b"0A}")

    def __enter__(self) -> "Host":
        return self

    def __exit__(self, *_: object) -> None:
        self.net.running = False
        self.sess.close()

    def mex(self, cmd: str) -> None:
        self.sess.proc.stdin.write(cmd.encode("ascii") + b"\r")
        self.sess.proc.stdin.flush()

    def prompt(self, timeout: float = 40) -> str:
        return self.sess.wait_for(b"[MEX]", timeout=timeout).decode("latin1", "replace")

    def read_drive(self, name: str) -> bytes:
        path = os.path.join(self.drive, name)
        with open(path, "rb") as f:
            return f.read()


def start_mex(h: Host) -> None:
    h.mex("MEX")
    h.prompt()


def leave_mex(h: Host) -> None:
    h.mex("BYE")
    h.sess.wait_for(b"0A}")


def xmodem_recv(line: Line, timeout: float = 30) -> bytes:
    deadline = time.monotonic() + timeout
    data = b""
    block = 1
    line.send(b"C")
    while time.monotonic() < deadline:
        ch = _getc(line, deadline)
        if ch is None:
            line.send(b"C")
            continue
        if ch == 0x04:
            line.send(b"\x06")
            return data
        if ch == 0x18:
            raise AssertionError("XMODEM cancelled")
        if ch not in (0x01, 0x02):
            continue
        n = 1024 if ch == 0x02 else 128
        rest = _getn(line, 2 + n + 2, deadline)
        if rest is None or rest[0] != block or rest[1] != (0xFF - block):
            line.send(b"\x15")
            continue
        body, got = rest[2 : 2 + n], (rest[-2] << 8) | rest[-1]
        if got != crc16(body):
            line.send(b"\x15")
            continue
        data += body
        block = (block + 1) & 0xFF
        line.send(b"\x06")
    raise AssertionError(f"XMODEM receive timeout, got {len(data)} bytes")


def xmodem_send(line: Line, payload: bytes, timeout: float = 30) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        ch = _getc(line, min(deadline, time.monotonic() + 2))
        if ch in (ord("C"), 0x15):
            break
    else:
        raise AssertionError("XMODEM receiver did not start")
    crc_mode = ch == ord("C")
    block = 1
    off = 0
    while off < len(payload) or off == 0:
        chunk = payload[off : off + 128]
        if not chunk and off:
            break
        chunk = chunk.ljust(128, b"\x1a")
        pkt = bytes([0x01, block, 0xFF - block]) + chunk
        pkt += bytes([(crc16(chunk) >> 8) & 0xFF, crc16(chunk) & 0xFF]) if crc_mode else bytes([sum(chunk) & 0xFF])
        for _ in range(10):
            line.send(pkt)
            reply = _getc(line, time.monotonic() + 3)
            if reply == 0x06:
                break
            if reply == 0x18:
                raise AssertionError("XMODEM cancelled")
        else:
            raise AssertionError("XMODEM no ACK")
        off += 128
        block = (block + 1) & 0xFF
        if off >= len(payload):
            break
    for _ in range(10):
        line.send(b"\x04")
        if _getc(line, time.monotonic() + 3) == 0x06:
            return
    raise AssertionError("XMODEM no ACK on EOT")


def ymodem_recv(line: Line, timeout: float = 40) -> tuple[str, bytes]:
    deadline = time.monotonic() + timeout
    name, size, data = "", None, b""
    line.send(b"C")
    # block 0
    rec = _ymodem_block(line, 0, deadline)
    raw = rec.split(b"\0", 1)[0].decode("ascii", "replace")
    name = raw.replace("\\", "/").split("/")[-1]
    rest = rec[len(raw) + 1 :]
    digits = b""
    for b in rest:
        if 48 <= b <= 57:
            digits += bytes([b])
        elif digits:
            break
    size = int(digits) if digits else None
    line.send(b"\x06C")
    block = 1
    while time.monotonic() < deadline:
        ch = _getc(line, deadline)
        if ch is None:
            continue
        if ch == 0x04:
            line.send(b"\x15")
            if _getc(line, deadline) == 0x04:
                line.send(b"\x06C")
                _ymodem_block(line, 0, deadline)
                line.send(b"\x06")
                if size is not None:
                    data = data[:size]
                return name, data
            continue
        if ch not in (0x01, 0x02):
            continue
        n = 1024 if ch == 0x02 else 128
        restb = _getn(line, 2 + n + 2, deadline)
        if restb is None or restb[0] != block:
            line.send(b"\x15")
            continue
        body = restb[2 : 2 + n]
        if ((restb[-2] << 8) | restb[-1]) != crc16(body):
            line.send(b"\x15")
            continue
        data += body
        block = (block + 1) & 0xFF
        line.send(b"\x06")
    raise AssertionError("YMODEM receive timeout")


def ymodem_send(line: Line, name: str, payload: bytes, timeout: float = 40) -> None:
    deadline = time.monotonic() + timeout
    _wait_c(line, deadline)
    hdr = name.lower().encode("ascii") + b"\0" + str(len(payload)).encode("ascii")
    _ymodem_put(line, 0, hdr.ljust(128, b"\0"), deadline)
    _wait_c(line, deadline)
    block, off = 1, 0
    while off < len(payload):
        chunk = payload[off : off + 128].ljust(128, b"\x1a")
        _ymodem_put(line, block, chunk, deadline)
        off += 128
        block = (block + 1) & 0xFF
    for _ in range(10):
        line.send(b"\x04")
        reply = _getc(line, time.monotonic() + 3)
        if reply == 0x15:
            line.send(b"\x04")
            reply = _getc(line, time.monotonic() + 3)
        if reply == 0x06:
            break
    else:
        raise AssertionError("YMODEM no ACK on EOT")
    _wait_c(line, deadline)
    _ymodem_put(line, 0, b"\0" * 128, deadline)


def _ymodem_block(line: Line, want: int, deadline: float) -> bytes:
    while time.monotonic() < deadline:
        ch = _getc(line, deadline)
        if ch is None:
            line.send(b"C")
            continue
        if ch not in (0x01, 0x02):
            continue
        n = 1024 if ch == 0x02 else 128
        rest = _getn(line, 2 + n + 2, deadline)
        if rest is None or rest[0] != want:
            line.send(b"\x15")
            continue
        body = rest[2 : 2 + n]
        if ((rest[-2] << 8) | rest[-1]) != crc16(body):
            line.send(b"\x15")
            continue
        return body
    raise AssertionError("YMODEM block timeout")


def _ymodem_put(line: Line, block: int, body: bytes, deadline: float) -> None:
    pkt = bytes([0x01, block, 0xFF - block]) + body
    c = crc16(body)
    pkt += bytes([(c >> 8) & 0xFF, c & 0xFF])
    for _ in range(10):
        line.send(pkt)
        if _getc(line, min(deadline, time.monotonic() + 3)) == 0x06:
            return
    raise AssertionError(f"YMODEM no ACK on block {block}")


def _wait_c(line: Line, deadline: float) -> None:
    while time.monotonic() < deadline:
        if _getc(line, min(deadline, time.monotonic() + 2)) == ord("C"):
            return
    raise AssertionError("no YMODEM C")


ZPAD, ZDLE, ZHEX, ZBIN, ZBIN32 = 0x2A, 0x18, 0x42, 0x41, 0x43
ZRQINIT, ZRINIT, ZFILE, ZRPOS, ZDATA, ZEOF, ZFIN = 0, 1, 4, 9, 10, 11, 8
ZCRCE, ZCRCG, ZCRCQ, ZCRCW = 0x68, 0x69, 0x6A, 0x6B
CANFC32 = 0x20


def _zhex(typ: int, b: bytes, xon: bool = False) -> bytes:
    info = bytes([typ]) + b
    c = crc16(info)
    out = bytes([ZPAD, ZPAD, ZDLE, ZHEX]) + info.hex().encode("ascii")
    out += f"{c:04x}".encode("ascii") + b"\r\n"
    if xon:
        out += b"\x11"
    return out


def _zesc(data: bytes) -> bytes:
    out = b""
    for ch in data:
        if ch in (ZDLE, 0x10, 0x90, 0x11, 0x91, 0x13, 0x93):
            out += bytes([ZDLE, ch ^ 0x40])
        else:
            out += bytes([ch])
    return out


def _zbin(typ: int, b: bytes, crc32_on: bool) -> bytes:
    info = bytes([typ]) + b
    kind = ZBIN32 if crc32_on else ZBIN
    out = bytes([ZPAD, ZDLE, kind]) + _zesc(info)
    if crc32_on:
        c = crc32(info)
        out += _zesc(c.to_bytes(4, "little"))
    else:
        c = crc16(info)
        out += _zesc(bytes([(c >> 8) & 0xFF, c & 0xFF]))
    return out


def _zdata(data: bytes, end: int, crc32_on: bool) -> bytes:
    body = data + bytes([end])
    out = _zesc(data) + bytes([ZDLE, end])
    if crc32_on:
        out += _zesc(crc32(body).to_bytes(4, "little"))
    else:
        c = crc16(body)
        out += _zesc(bytes([(c >> 8) & 0xFF, c & 0xFF]))
    return out


class ZBuf:
    def __init__(self, line: Line):
        self.line = line
        self.buf = b""

    def more(self, deadline: float) -> None:
        self.buf += self.line.more(max(0.05, deadline - time.monotonic()))

    def get(self, deadline: float) -> int | None:
        while not self.buf:
            if time.monotonic() >= deadline:
                return None
            self.more(deadline)
        ch, self.buf = self.buf[0], self.buf[1:]
        return ch

    def hdr(self, deadline: float) -> tuple[int, bytes, bool] | None:
        while time.monotonic() < deadline:
            ch = self.get(deadline)
            if ch is None:
                return None
            if ch not in (ZPAD, ZDLE):
                continue
            lead = ch
            if lead == ZPAD:
                lead = self.get(deadline)
                if lead == ZPAD:
                    lead = self.get(deadline)
            if lead != ZDLE:
                continue
            kind = self.get(deadline)
            if kind == ZHEX:
                raw = b""
                for _ in range(7):
                    hi, lo = self.get(deadline), self.get(deadline)
                    if hi is None or lo is None:
                        raw = b""
                        break
                    raw += bytes([int(bytes([hi, lo]), 16)])
                if len(raw) != 7 or crc16(raw[:5]) != (raw[5] << 8) | raw[6]:
                    continue
                self.get(deadline)
                self.get(deadline)
                return raw[0], raw[1:5], False
            if kind in (ZBIN, ZBIN32):
                raw = b""
                for _ in range(5):
                    b = self._esc(deadline)
                    if b is None:
                        raw = b""
                        break
                    raw += bytes([b])
                if len(raw) != 5:
                    continue
                if kind == ZBIN32:
                    cb = bytes(self._esc(deadline) or 0 for _ in range(4))
                    if crc32(raw) != int.from_bytes(cb, "little"):
                        continue
                    return raw[0], raw[1:5], True
                hi, lo = self._esc(deadline), self._esc(deadline)
                if hi is None or lo is None or crc16(raw) != (hi << 8) | lo:
                    continue
                return raw[0], raw[1:5], False
        return None

    def _esc(self, deadline: float) -> int | None:
        ch = self.get(deadline)
        if ch != ZDLE:
            return ch
        n = self.get(deadline)
        if n is None:
            return None
        if n == 0x58:
            return ZDLE
        if n & 0x60 == 0x40:
            return n ^ 0x40
        return n

    def data(self, crc32_on: bool, deadline: float) -> tuple[bytes, int] | None:
        out = b""
        while time.monotonic() < deadline:
            ch = self.get(deadline)
            if ch is None:
                return None
            if ch != ZDLE:
                out += bytes([ch])
                continue
            n = self.get(deadline)
            if n in (ZCRCE, ZCRCG, ZCRCQ, ZCRCW):
                body = out + bytes([n])
                if crc32_on:
                    cb = bytes(self._esc(deadline) or 0 for _ in range(4))
                    if crc32(body) != int.from_bytes(cb, "little"):
                        return None
                else:
                    hi, lo = self._esc(deadline), self._esc(deadline)
                    if hi is None or lo is None or crc16(body) != (hi << 8) | lo:
                        return None
                return out, n
            if n == 0x58:
                out += bytes([ZDLE])
            elif n is not None and n & 0x60 == 0x40:
                out += bytes([n ^ 0x40])
            elif n is not None:
                out += bytes([n])
        return None


def zmodem_recv(line: Line, timeout: float = 40) -> tuple[str, bytes]:
    z = ZBuf(line)
    deadline = time.monotonic() + timeout
    crc32_on = False
    while time.monotonic() < deadline:
        h = z.hdr(deadline)
        if h and h[0] == ZRQINIT:
            crc32_on = True
            break
    else:
        raise AssertionError("no ZRQINIT")
    line.send(_zhex(ZRINIT, bytes([0, 0, 0, 1 | 2 | CANFC32]), True))
    name, data = "", b""
    while time.monotonic() < deadline:
        h = z.hdr(deadline)
        if not h:
            line.send(_zhex(ZRINIT, bytes([0, 0, 0, 1 | 2 | CANFC32]), True))
            continue
        typ, _, c32 = h
        crc32_on = crc32_on or c32
        if typ == ZFILE:
            info = z.data(c32, deadline)
            if not info:
                continue
            raw = info[0].split(b"\0", 1)[0].decode("ascii", "replace")
            name = raw.replace("\\", "/").split("/")[-1]
            line.send(_zhex(ZRPOS, (0).to_bytes(4, "little"), True))
            continue
        if typ == ZDATA:
            while True:
                part = z.data(c32, deadline)
                if not part:
                    break
                data += part[0]
                if part[1] in (ZCRCW, ZCRCQ):
                    line.send(_zhex(3, len(data).to_bytes(4, "little")))
                if part[1] == ZCRCE:
                    break
            continue
        if typ == ZEOF:
            line.send(_zhex(ZRINIT, bytes([0, 0, 0, 1 | 2 | CANFC32]), True))
            continue
        if typ == ZFIN:
            line.send(_zhex(ZFIN, b"\0\0\0\0"))
            return name, data
        if typ == ZRQINIT:
            line.send(_zhex(ZRINIT, bytes([0, 0, 0, 1 | 2 | CANFC32]), True))
    raise AssertionError(f"ZMODEM receive timeout, {len(data)} bytes")


def zmodem_send(line: Line, name: str, payload: bytes, timeout: float = 40) -> None:
    z = ZBuf(line)
    deadline = time.monotonic() + timeout
    crc32_on = False
    while time.monotonic() < deadline:
        h = z.hdr(deadline)
        if h and h[0] == ZRINIT:
            crc32_on = bool(h[1][3] & CANFC32)
            break
    else:
        raise AssertionError("no ZRINIT")
    info = name.encode("ascii") + b"\0" + str(len(payload)).encode("ascii") + b"\0"
    line.send(_zbin(ZFILE, bytes([1, 0, 0, 0]), crc32_on) + _zdata(info, ZCRCW, crc32_on))
    while time.monotonic() < deadline:
        h = z.hdr(deadline)
        if h and h[0] == ZRPOS:
            break
    else:
        raise AssertionError("no ZRPOS")
    line.send(_zbin(ZDATA, (0).to_bytes(4, "little"), crc32_on))
    off = 0
    while off < len(payload):
        chunk = payload[off : off + 1024]
        off += len(chunk)
        line.send(_zdata(chunk, ZCRCE if off >= len(payload) else ZCRCG, crc32_on))
    line.send(_zhex(ZEOF, len(payload).to_bytes(4, "little"), True))
    while time.monotonic() < deadline:
        h = z.hdr(deadline)
        if h and h[0] == ZRINIT:
            break
    line.send(_zhex(ZFIN, b"\0\0\0\0"))
    z.hdr(deadline)
    line.send(b"OO")


def _ksum(raw: bytes) -> int:
    s = sum(raw)
    return (s + ((s >> 6) & 3)) & 0x3F


def _kpack(seq: int, typ: str, data: bytes) -> bytes:
    raw = bytes([len(data) + 3 + 32, seq + 32, ord(typ)]) + data
    return b"\x01" + raw + bytes([_ksum(raw) + 32])


def _kget(line: Line, deadline: float) -> tuple[int, str, bytes] | None:
    while time.monotonic() < deadline:
        ch = _getc(line, deadline)
        if ch != 0x01:
            continue
        ln = _getc(line, deadline)
        if ln is None:
            return None
        n = ln - 32
        rest = _getn(line, n, deadline)
        if rest is None or len(rest) != n:
            continue
        raw = bytes([ln]) + rest[:-1]
        if (rest[-1] - 32) != _ksum(raw):
            continue
        return rest[0] - 32, chr(rest[1]), rest[2:-1]
    return None


def _kencode(data: bytes) -> bytes:
    out = b""
    for ch in data:
        if ch < 32 or ch == 127:
            out += b"#" + bytes([ch ^ 64])
        elif ch in (35, 38):
            out += b"#" + bytes([ch])
        elif ch > 127:
            low = ch & 0x7F
            out += b"&"
            if low < 32 or low == 127:
                out += b"#" + bytes([low ^ 64])
            elif low in (35, 38):
                out += b"#" + bytes([low])
            else:
                out += bytes([low])
        else:
            out += bytes([ch])
    return out


def _kdecode(data: bytes) -> bytes:
    out, i = b"", 0
    while i < len(data):
        ch = data[i]
        i += 1
        hibit = False
        if ch == 38:
            hibit = True
            ch = data[i]
            i += 1
        if ch == 35:
            ch = data[i]
            i += 1
            if ch not in (35, 38):
                ch ^= 64
        if hibit:
            ch |= 0x80
        out += bytes([ch])
    return out


def kermit_recv(line: Line, timeout: float = 40) -> tuple[str, bytes]:
    deadline = time.monotonic() + timeout
    name, data = "", b""
    while time.monotonic() < deadline:
        pkt = _kget(line, deadline)
        if not pkt:
            continue
        seq, typ, body = pkt
        if typ == "S":
            line.send(_kpack(seq, "Y", bytes([80 + 32, 5 + 32, 0 + 32, 64, 13 + 32]) + b"#&1"))
            continue
        if typ == "F":
            name = body.decode("ascii", "replace")
            line.send(_kpack(seq, "Y", b""))
            continue
        if typ == "D":
            data += _kdecode(body)
            line.send(_kpack(seq, "Y", b""))
            continue
        if typ == "Z":
            line.send(_kpack(seq, "Y", b""))
            continue
        if typ == "B":
            line.send(_kpack(seq, "Y", b""))
            return name, data
        line.send(_kpack(seq, "Y", b""))
    raise AssertionError("Kermit receive timeout")


def kermit_send(line: Line, name: str, payload: bytes, timeout: float = 40) -> None:
    deadline = time.monotonic() + timeout
    seq = 0
    line.send(_kpack(seq, "S", bytes([80 + 32, 5 + 32, 0 + 32, 64, 13 + 32]) + b"#&1"))
    pkt = None
    while time.monotonic() < deadline:
        pkt = _kget(line, deadline)
        if pkt and pkt[1] == "Y":
            break
        line.send(_kpack(seq, "S", bytes([80 + 32, 5 + 32, 0 + 32, 64, 13 + 32]) + b"#&1"))
    else:
        raise AssertionError("Kermit no ACK on S")
    seq = 1
    line.send(_kpack(seq, "F", name.encode("ascii")))
    _kwait_y(line, seq, deadline)
    off = 0
    while off < len(payload):
        seq = (seq + 1) & 63
        chunk = payload[off : off + 24]
        off += len(chunk)
        line.send(_kpack(seq, "D", _kencode(chunk)))
        _kwait_y(line, seq, deadline)
    seq = (seq + 1) & 63
    line.send(_kpack(seq, "Z", b""))
    _kwait_y(line, seq, deadline)
    seq = (seq + 1) & 63
    line.send(_kpack(seq, "B", b""))
    _kwait_y(line, seq, deadline)


def _kwait_y(line: Line, seq: int, deadline: float) -> None:
    while time.monotonic() < deadline:
        pkt = _kget(line, deadline)
        if pkt and pkt[0] == seq and pkt[1] == "Y":
            return
    raise AssertionError(f"Kermit no ACK on seq {seq}")


def _getc(line: Line, deadline: float) -> int | None:
    while time.monotonic() < deadline:
        if line.buf:
            ch, line.buf = line.buf[0], line.buf[1:]
            return ch
        line.more(min(0.2, deadline - time.monotonic()))
    return None


def _getn(line: Line, n: int, deadline: float) -> bytes | None:
    out = b""
    while len(out) < n and time.monotonic() < deadline:
        ch = _getc(line, deadline)
        if ch is None:
            return None
        out += bytes([ch])
    return out if len(out) == n else None


def _run_peer(fn, *args):
    err: list[BaseException] = []
    got: list[object] = []

    def run() -> None:
        try:
            got.append(fn(*args))
        except BaseException as e:  # noqa: BLE001
            err.append(e)

    t = threading.Thread(target=run)
    t.start()
    return t, got, err


def _finish(t: threading.Thread, err: list[BaseException], h: Host) -> str:
    out = h.prompt(60)
    t.join(35)
    if err:
        raise AssertionError(f"{err[0]}\nMEX:\n{out}") from err[0]
    if t.is_alive():
        raise AssertionError(f"peer still running\nMEX:\n{out}")
    return out


def test_xmodem(m) -> None:
    with Host(m, {"SEND.BIN": PAYLOAD}) as h:
        start_mex(h)
        t, got, err = _run_peer(xmodem_recv, h.line)
        h.mex("SQ SEND.BIN")
        _finish(t, err, h)
        rec = got[0]
        assert rec[: len(PAYLOAD)] == PAYLOAD, rec[:20]
        t, got, err = _run_peer(xmodem_send, h.line, PAYLOAD)
        h.mex("RQ XIN.BIN")
        _finish(t, err, h)
        leave_mex(h)
        written = h.read_drive("XIN.BIN")
        assert written[: len(PAYLOAD)] == PAYLOAD, written[:20]


def test_ymodem(m) -> None:
    with Host(m, {"SEND.BIN": PAYLOAD}) as h:
        start_mex(h)
        t, got, err = _run_peer(ymodem_recv, h.line)
        h.mex("YSQ SEND.BIN")
        _finish(t, err, h)
        name, rec = got[0]
        assert name.upper() == "SEND.BIN", name
        assert rec == PAYLOAD, (len(rec), len(PAYLOAD))
        t, got, err = _run_peer(ymodem_send, h.line, "YIN.BIN", PAYLOAD)
        h.mex("YRQ")
        _finish(t, err, h)
        leave_mex(h)
        assert h.read_drive("YIN.BIN") == PAYLOAD


def test_zmodem(m) -> None:
    with Host(m, {"SEND.BIN": PAYLOAD}) as h:
        start_mex(h)
        t, got, err = _run_peer(zmodem_recv, h.line)
        h.mex("ZSQ SEND.BIN")
        _finish(t, err, h)
        name, rec = got[0]
        assert name.upper() == "SEND.BIN", name
        assert rec[: len(PAYLOAD)] == PAYLOAD, (len(rec), len(PAYLOAD), rec[-10:])
        t, got, err = _run_peer(zmodem_send, h.line, "ZIN.BIN", PAYLOAD)
        h.mex("ZRQ")
        _finish(t, err, h)
        leave_mex(h)
        assert h.read_drive("ZIN.BIN")[: len(PAYLOAD)] == PAYLOAD


def test_kermit(m) -> None:
    with Host(m, {"SEND.BIN": PAYLOAD}) as h:
        start_mex(h)
        t, got, err = _run_peer(kermit_recv, h.line)
        h.mex("KSQ SEND.BIN")
        _finish(t, err, h)
        name, rec = got[0]
        assert name.upper() == "SEND.BIN", name
        assert rec == PAYLOAD, (len(rec), len(PAYLOAD))
        t, got, err = _run_peer(kermit_send, h.line, "KIN.BIN", PAYLOAD)
        h.mex("KRQ")
        _finish(t, err, h)
        leave_mex(h)
        assert h.read_drive("KIN.BIN") == PAYLOAD


def test_path(m) -> None:
    with Host(m, {"SUB/PAY.BIN": PATH_PAYLOAD}) as h:
        start_mex(h)
        h.mex("TYPE SUB/PAY.BIN P")
        out = h.prompt()
        assert "path-file-" in out, out
        t, got, err = _run_peer(ymodem_recv, h.line)
        h.mex("YSQ SUB/PAY.BIN")
        _finish(t, err, h)
        name, rec = got[0]
        assert name.upper() == "PAY.BIN", name
        assert rec == PATH_PAYLOAD, rec
        leave_mex(h)


def test_capture(m) -> None:
    text = b"hello capture from the line\r\n" + b"x" * 20000
    with Host(m, {}) as h:
        start_mex(h)
        h.mex("SET BAUD 115200")
        h.prompt()
        h.mex("T LOG.TXT")
        h.sess.wait_for(b"Terminal mode")
        for i in range(0, len(text), 32):
            h.line.send(text[i : i + 32])
            time.sleep(0.02)
        time.sleep(1)
        h.sess.proc.stdin.write(b"\nE")
        h.sess.proc.stdin.flush()
        h.prompt()
        h.mex("STAT BUFFER")
        out = h.prompt()
        assert "Capture" in out, out
        h.mex("WRT")
        h.prompt()
        leave_mex(h)
        got = h.read_drive("LOG.TXT")
        assert b"hello capture from the line" in got, got[:80]
        assert len(got) > 16384, len(got)


def test_big(m) -> None:
    """More than 255 blocks: the number after 255 is 0."""
    big = bytes(range(251)) * 133
    assert len(big) > 256 * 128
    with Host(m, {"SEND.BIN": big}) as h:
        start_mex(h)
        h.mex("SET BAUD 115200")
        h.prompt()
        for cmd, recv in (("SQ", lambda line: ("", xmodem_recv(line))), ("YSQ", ymodem_recv)):
            t, got, err = _run_peer(recv, h.line)
            h.mex(f"{cmd} SEND.BIN")
            _finish(t, err, h)
            assert got[0][1][: len(big)] == big, (cmd, len(got[0][1]))
        for cmd, send in (("RQ BIG.BIN", xmodem_send), ("YRQ", lambda line, data: ymodem_send(line, "BIG.BIN", data))):
            t, got, err = _run_peer(send, h.line, big)
            h.mex(cmd)
            _finish(t, err, h)
            assert h.read_drive("BIG.BIN")[: len(big)] == big, cmd
            os.remove(os.path.join(h.drive, "BIG.BIN"))
        leave_mex(h)


def test_again(m) -> None:
    """An answer gets lost, so the other end sends the same block or packet again."""
    with Host(m, {}) as h:
        start_mex(h)
        h.mex("RQ TWICE.BIN")
        deadline = time.monotonic() + 20
        while _getc(h.line, deadline) != ord("C"):
            pass
        for block, text in ((1, b"a"), (2, b"b"), (2, b"b"), (3, b"c")):
            body = text * 128
            h.line.send(bytes([1, block, 255 - block]) + body + crc16(body).to_bytes(2, "big"))
            while (answer := _getc(h.line, deadline)) == ord("C"):
                pass
            assert answer == 6, (block, answer)
        for wanted in (0x15, 6):
            h.line.send(b"\x04")
            assert _getc(h.line, deadline) == wanted
        h.prompt()
        assert h.read_drive("TWICE.BIN") == b"a" * 128 + b"b" * 128 + b"c" * 128
        h.mex("KRQ")
        packets = [(0, "S", b"~* @-#Y1"), (1, "F", b"TWICE.TXT"), (2, "D", b"one "), (2, "D", b"one "), (3, "D", b"two")]
        for seq, typ, body in [*packets, (4, "Z", b""), (5, "B", b"")]:
            h.line.send(_kpack(seq, typ, body))
            _kwait_y(h.line, seq, time.monotonic() + 20)
        h.prompt()
        assert h.read_drive("TWICE.TXT") == b"one two"
        leave_mex(h)


def test_zmodem_damaged(m) -> None:
    """The last data is damaged. The ZEOF after it must not end the file."""
    with Host(m, {"EMPTY.BIN": b""}) as h:
        start_mex(h)
        h.mex("ZRQ")
        z, deadline = ZBuf(h.line), time.monotonic() + 30

        def wait_rpos(pos: int) -> None:
            while (hdr := z.hdr(deadline)) is None or hdr[0] != ZRPOS:
                pass
            assert int.from_bytes(hdr[1], "little") == pos, hdr

        h.line.send(_zbin(4, bytes(4), True) + _zdata(b"bad.bin\0%d\0" % len(PAYLOAD), ZCRCW, True))
        wait_rpos(0)
        end = _zdata(PAYLOAD[128:], ZCRCE, True)
        zeof = _zhex(ZEOF, len(PAYLOAD).to_bytes(4, "little"), True)
        h.line.send(_zbin(10, bytes(4), True) + _zdata(PAYLOAD[:128], ZCRCG, True))
        h.line.send(bytes([end[0] ^ 1]) + end[1:] + zeof)
        wait_rpos(128)
        h.line.send(_zbin(10, (128).to_bytes(4, "little"), True) + end + zeof)
        while (hdr := z.hdr(deadline)) is None or hdr[0] != 1:
            pass
        h.line.send(_zhex(8, bytes(4)))
        while (hdr := z.hdr(deadline)) is None or hdr[0] != 8:
            pass
        h.line.send(b"OO")
        h.prompt()
        assert h.read_drive("BAD.BIN") == PAYLOAD
        t, got, err = _run_peer(zmodem_recv, h.line)
        h.mex("ZSQ EMPTY.BIN")
        _finish(t, err, h)
        assert got[0][1] == b"", got[0]
        leave_mex(h)


def test_kept(m) -> None:
    """A file stays until the new one is complete, and one Ctrl-C ends a transfer."""
    with Host(m, {"OLD.TXT": b"my only copy\r\n", "SEND.BIN": PAYLOAD}) as h:
        start_mex(h)
        for cmd in ("R OLD.TXT", "S SEND.BIN", "YR", "ZR", "ZS SEND.BIN", "KR", "KS SEND.BIN"):
            h.mex(cmd)
            time.sleep(1.5)
            h.sess.proc.stdin.write(b"\x03")
            h.sess.proc.stdin.flush()
            h.prompt(8)
            time.sleep(0.2)
            while h.line.more(0.1):
                pass
            h.line.buf = b""
        assert h.read_drive("OLD.TXT") == b"my only copy\r\n"
        t, _, err = _run_peer(xmodem_send, h.line, PAYLOAD)
        h.mex("RQ OLD.TXT")
        _finish(t, err, h)
        assert h.read_drive("OLD.TXT")[: len(PAYLOAD)] == PAYLOAD
        assert not [name for name in os.listdir(h.drive) if "$" in name], os.listdir(h.drive)
        leave_mex(h)


def test_append(m) -> None:
    logs = {f"LOG{n}.TXT": bytes(65 + i % 26 for i in range(n)) for n in (100, 128, 300)}
    with Host(m, dict(logs)) as h:
        start_mex(h)
        for name in logs:
            h.mex(f"TERMA {name}")
            h.prompt()
            h.mex("T")
            h.sess.wait_for(b"Terminal mode")
            time.sleep(0.3)
            h.line.send(b"new text")
            h.sess.wait_for(b"new text")
            h.sess.proc.stdin.write(b"\nE")
            h.sess.proc.stdin.flush()
            h.prompt()
            h.mex("WRT")
            h.prompt()
        leave_mex(h)
        for name, old in logs.items():
            assert h.read_drive(name) == old + b"new text", (name, h.read_drive(name)[-40:])


def _program(h: Host, args: list[str], cwd: str, cmd: str) -> None:
    """Runs a program of the host with the line as its terminal."""
    while h.line.more(0.2):
        pass
    h.line.buf = b""
    h.line.s.settimeout(None)
    p = subprocess.Popen(args, stdin=h.line.s, stdout=h.line.s, stderr=subprocess.DEVNULL, cwd=cwd)
    try:
        h.mex(cmd)
        h.prompt(60)
        assert p.wait(20) == 0, (args, p.returncode)
    finally:
        p.kill()


def test_programs(m) -> None:
    """With the real programs, which don't share a mistake with this file."""
    if missing := [name for name in ("sz", "rz", "gkermit") if not shutil.which(name)]:
        print(f"{m.arch}: SKIPPED test_programs, needs {', '.join(missing)} (packages lrzsz, gkermit)", flush=True)
        return
    data = (b"Salt & pepper #1, 100% ~tilde & more\r\n" + bytes(range(256))) * 8
    cwd = os.path.join(m.tmp, f"host{m.runs}")
    kermit = ["gkermit", "-X", "-i", "-w"]
    os.makedirs(cwd)
    with Host(m, {"OUT.BIN": data}) as h:
        start_mex(h)
        with open(os.path.join(cwd, "in.bin"), "wb") as f:
            f.write(data)
        for cmd, args in (("ZSQ", ["rz", "-b"]), ("YSQ", ["rb", "-b"]), ("KSQ", [*kermit, "-r"])):
            _program(h, args, cwd, f"{cmd} OUT.BIN")
            (name,) = [name for name in os.listdir(cwd) if name.lower() == "out.bin"]
            with open(os.path.join(cwd, name), "rb") as f:
                assert f.read() == data, cmd
            os.remove(os.path.join(cwd, name))
        for cmd, args in (("ZRQ", ["sz", "-b"]), ("YRQ", ["sb", "-b"]), ("KRQ", [*kermit, "-s"])):
            _program(h, [*args, "in.bin"], cwd, cmd)
            assert h.read_drive("IN.BIN") == data, cmd
            os.remove(os.path.join(h.drive, "IN.BIN"))
        leave_mex(h)


HERE = "10.99.0.1"
IAC, DO, WILL = 255, 253, 251
TCP_CFG = {
    "SERVICES.SYS": b"TCPIP,RESTART READY,TCPIP\r\n",
    "TCPIP.CFG": b"; the test network\r\nADDRESS 10.99.0.2\r\nMASK 255.255.255.0\r\nGATEWAY 10.99.0.254\r\n",
}


class SockLine:
    """The host end of a TCP call, with the same calls as `Line`."""

    def __init__(self, s: socket.socket, telnet: bool = False):
        self.s = s
        self.buf = b""
        self.raw = b""
        self.telnet = telnet
        self.parse = "data"
        if telnet:
            self.s.sendall(bytes([IAC, WILL, 0, IAC, DO, 0, IAC, WILL, 1, IAC, WILL, 3]))

    def send(self, data: bytes) -> None:
        if self.telnet:
            data = data.replace(b"\xff", b"\xff\xff")
        self.s.sendall(data)

    def more(self, seconds: float) -> bytes:
        self.s.settimeout(max(0.01, seconds))
        try:
            part = self.s.recv(65536)
        except TimeoutError:
            return b""
        if not part:
            return b""
        if not self.telnet:
            self.buf += part
            return part
        self.raw += part
        out = b""
        i = 0
        while i < len(self.raw):
            c = self.raw[i]
            if self.parse == "data":
                if c == IAC:
                    self.parse = "command"
                    i += 1
                    continue
                out += bytes([c])
                i += 1
            elif self.parse == "command":
                if c == IAC:
                    out += b"\xff"
                    self.parse = "data"
                    i += 1
                elif c in (251, 252, 253, 254):
                    self.parse = "option"
                    self.verb = c
                    i += 1
                elif c == 250:
                    self.parse = "sub"
                    i += 1
                else:
                    self.parse = "data"
                    i += 1
            elif self.parse == "option":
                if self.verb == DO and c == 0:
                    self.s.sendall(bytes([IAC, WILL, 0]))
                elif self.verb == WILL and c == 0:
                    self.s.sendall(bytes([IAC, DO, 0]))
                elif self.verb == DO:
                    self.s.sendall(bytes([IAC, WONT, c]))
                elif self.verb == WILL:
                    self.s.sendall(bytes([IAC, DONT, c]))
                self.parse = "data"
                i += 1
            elif self.parse == "sub":
                if c == IAC:
                    self.parse = "sub_command"
                i += 1
            else:
                self.parse = "sub" if c == IAC else "data"
                i += 1
        self.raw = b""
        self.buf += out
        return out


WONT, DONT = 252, 254


def listen_once(port: int, handler) -> threading.Thread:
    ready = threading.Event()
    err: list[BaseException] = []

    def loop() -> None:
        try:
            listener = socket.create_server((HERE, port))
            listener.settimeout(120)
            ready.set()
            s, _ = listener.accept()
            listener.close()
            with s:
                handler(s)
        except BaseException as e:  # noqa: BLE001 - the test thread reports it
            err.append(e)
            ready.set()

    t = threading.Thread(target=loop, daemon=True)
    t.start()
    assert ready.wait(5), "listener did not start"
    if err:
        raise err[0]
    t.err = err  # type: ignore[attr-defined]
    return t


def finish_peer(t: threading.Thread) -> None:
    t.join(40)
    assert not t.is_alive(), "TCP peer still running"
    err = getattr(t, "err", [])
    if err:
        raise err[0]


def start_tcp(h: Host) -> None:
    wait_state(h.sess, "TCPIP", "running", 15)
    start_mex(h)


def test_no_tcpip(m) -> None:
    with Host(m, {}) as h:
        start_mex(h)
        h.mex("DIAL 10.99.0.1:2000")
        out = h.prompt()
        assert "TCPIP does not run" in out, out
        leave_mex(h)


def test_tcp_echo(m) -> None:
    def echo(s: socket.socket) -> None:
        while part := s.recv(65536):
            s.sendall(part)

    with Host(m, dict(TCP_CFG)) as h:
        start_tcp(h)
        t = listen_once(2000, echo)
        h.mex("DIAL 10.99.0.1:2000")
        out = h.prompt()
        assert "CONNECT" in out, out
        h.mex("STAT")
        out = h.prompt()
        assert "10.99.0.1:2000" in out and "TCP" in out, out
        h.mex("T")
        h.sess.wait_for(b"Terminal mode")
        h.sess.proc.stdin.write(b"hello-tcp")
        h.sess.proc.stdin.flush()
        h.sess.wait_for(b"hello-tcp")
        h.sess.proc.stdin.write(b"\nE")
        h.sess.proc.stdin.flush()
        h.prompt()
        h.mex("DSC")
        h.prompt()
        leave_mex(h)
    finish_peer(t)


def test_tcp_xmodem(m) -> None:
    got: list[bytes] = []

    def recv_file(s: socket.socket) -> None:
        got.append(xmodem_recv(SockLine(s)))

    def send_file(s: socket.socket) -> None:
        xmodem_send(SockLine(s), PAYLOAD)

    with Host(m, {**TCP_CFG, "SEND.BIN": PAYLOAD}) as h:
        start_tcp(h)
        t = listen_once(2000, recv_file)
        h.mex("DIAL 10.99.0.1:2000")
        assert "CONNECT" in h.prompt()
        h.mex("SQ SEND.BIN")
        h.prompt()
        finish_peer(t)
        assert got[0][: len(PAYLOAD)] == PAYLOAD, got[0][:20]
        h.mex("DSC")
        h.prompt()
        t = listen_once(2000, send_file)
        h.mex("DIAL 10.99.0.1:2000")
        assert "CONNECT" in h.prompt()
        h.mex("RQ XIN.BIN")
        h.prompt()
        finish_peer(t)
        leave_mex(h)
        written = h.read_drive("XIN.BIN")
        assert written[: len(PAYLOAD)] == PAYLOAD, written[:20]


def test_telnet_xmodem(m) -> None:
    got: list[bytes] = []

    def recv_file(s: socket.socket) -> None:
        got.append(xmodem_recv(SockLine(s, telnet=True)))

    with Host(m, {**TCP_CFG, "SEND.BIN": PAYLOAD, "FONE.PHN": b"OFFICE = 10.99.0.1:23\r\n"}) as h:
        start_tcp(h)
        t = listen_once(23, recv_file)
        h.mex("LOAD FONE.PHN")
        h.prompt()
        h.mex("DIAL OFFICE")
        out = h.prompt()
        assert "CONNECT" in out, out
        h.mex("STAT")
        out = h.prompt()
        assert "TELNET" in out, out
        h.mex("SQ SEND.BIN")
        h.prompt()
        finish_peer(t)
        rec = got[0]
        assert rec[: len(PAYLOAD)] == PAYLOAD, rec[:20]
        h.mex("DSC")
        h.prompt()
        leave_mex(h)


SERIAL_TESTS = [
    t
    for t in (
        test_xmodem, test_ymodem, test_zmodem, test_kermit, test_path, test_capture, test_no_tcpip,
        test_big, test_again, test_zmodem_damaged, test_kept, test_append, test_programs,
    )
    if os.environ.get("ONLY", "") in t.__name__
]
TCP_TESTS = [
    t
    for t in (test_tcp_echo, test_tcp_xmodem, test_telnet_xmodem)
    if os.environ.get("ONLY", "") in t.__name__
]


def run_arch(arch: str, tmp: str) -> int:
    m = run_tcpip.Machine(arch, tmp, netfrm="COMUART\n")
    for test in SERIAL_TESTS:
        start = time.monotonic()
        test(m)
        print(f"{arch}: {test.__name__} passed ({time.monotonic() - start:.0f} s)", flush=True)
    return 0


def run_tcp_arch(arch: str, tmp: str) -> int:
    import run_sockets  # noqa: E402  - TAP network, after unshare

    subprocess.run(["ip", "link", "set", "lo", "up"], check=True)
    m = run_tcpip.Machine(arch, tmp, netfrm="NETFRM\nSOCMGR\nCOMUART\n")
    for test in TCP_TESTS:
        start = time.monotonic()
        test(m)
        print(f"{arch}: {test.__name__} passed ({time.monotonic() - start:.0f} s)", flush=True)
    return 0


def main() -> int:
    if len(sys.argv) == 4 and sys.argv[1] == "--one":
        return run_arch(sys.argv[2], sys.argv[3])
    if len(sys.argv) == 4 and sys.argv[1] == "--tcp":
        return run_tcp_arch(sys.argv[2], sys.argv[3])
    archs = [a.lower() for a in sys.argv[1:]] or list(ARCHS)
    for arch in archs:
        if arch not in ARCHS:
            raise SystemExit(f"Unknown architecture {arch!r} (rv64, rv32 or x64)")
    failed: list[str] = []
    with tempfile.TemporaryDirectory(prefix="tdos-mex-") as tmp:
        if SERIAL_TESTS:
            procs = []
            for arch in archs:
                os.makedirs(os.path.join(tmp, arch), exist_ok=True)
                procs.append(
                    subprocess.Popen(
                        [sys.executable, os.path.abspath(__file__), "--one", arch, os.path.join(tmp, arch)]
                    )
                )
            failed += [a for a, p in zip(archs, procs) if p.wait() != 0]
        if TCP_TESTS:
            inside = ["unshare", "--user", "--map-root-user", "--net", "--kill-child"]
            if not shutil.which("ip") or subprocess.run([*inside, "test", "-w", "/dev/net/tun"]).returncode != 0:
                raise SystemExit("TCP tests need `unshare`, `ip`, /dev/net/tun and the right to make a user namespace")
            procs = []
            for arch in archs:
                os.makedirs(os.path.join(tmp, f"{arch}-tcp"), exist_ok=True)
                procs.append(
                    subprocess.Popen(
                        [*inside, sys.executable, os.path.abspath(__file__), "--tcp", arch, os.path.join(tmp, f"{arch}-tcp")]
                    )
                )
            failed += [f"{a}-tcp" for a, p in zip(archs, procs) if p.wait() != 0]
    print("FAILED: " + ", ".join(failed) if failed else f"ALL MEX TESTS PASSED ({', '.join(archs)})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
