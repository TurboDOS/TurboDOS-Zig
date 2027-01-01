"""An ASIX AX88179 for QEMU: a USB Ethernet adapter in Python.

QEMU has no such chip. Its device `usb-redir` gets a USB device over a socket, in the
protocol of usbredir (usb-redir-protocol.txt), and that is what this speaks. The
registers and the form of the transfers are as FreeBSD's driver axge uses them, so a
driver that works here can still fail on a real chip. What the driver does wrong is kept
in `faults`. The Ethernet side is UDP, one frame in each packet, as `-netdev dgram`.

    chip = Chip(path_of_the_socket, where_to_send_frames)
    qemu ... -chardev socket,id=ax,path=PATH -device usb-redir,chardev=ax
"""
import os
import socket
import struct
import threading
import time
from collections import deque

HELLO, CONNECT, DISCONNECT, RESET, INTERFACES, ENDPOINTS, SET_CONFIG, GET_CONFIG, CONFIG_STATUS, SET_ALT, GET_ALT, ALT_STATUS = range(12)
INT_START, INT_STOP, INT_STATUS = 15, 16, 17
CANCEL = 21
CONTROL, BULK = 100, 101
OK, CANCELLED, _, _, STALL = range(5)
# Version of the device, answer to a disconnect, packet sizes, long ids, long transfers.
CAPS = 1 << 1 | 1 << 3 | 1 << 4 | 1 << 5 | 1 << 6
BULK_IN, BULK_OUT = 0x82, 0x03
HIGH, SUPER = 2, 3


class Chip:
    def __init__(self, path, target, speed=SUPER, newer=False, mac=bytes.fromhex("000ec6a81790"), vendor=0x0B95, product=0x1790, plugged=True):
        """`target` is called for the address once there is a frame to send."""
        self.speed, self.newer, self.target, self.mac = speed, newer, target, mac
        self.vendor, self.product = vendor, product
        self.packet = 1024 if speed == SUPER else 512
        self.faults = []
        self.frames_in = self.frames_out = self.longest = 0
        self.stall_in = self.stall_out = 0
        self.cable = True
        self.power_up()
        self.lock = threading.RLock()
        self.waiting = deque()
        self.received = deque()
        self.conn, self.caps, self.plugged = None, 0, plugged
        self.udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.udp.bind(("127.0.0.1", 0))
        self.server = socket.socket(socket.AF_UNIX)
        self.server.bind(path)
        self.server.listen(1)
        for f in (self.usb, self.ethernet):
            threading.Thread(target=f, daemon=True).start()

    def power_up(self):
        self.regs = bytearray(256)
        self.regs[0x02] = 4 if self.speed == SUPER else 2
        self.regs[0x10:0x16] = self.mac
        self.phy = [0] * 32
        self.phy_ready = 0.0
        self.negotiated = None
        self.old_form = not self.newer
        self.halted = set()

    def fault(self, text):
        if text not in self.faults:
            self.faults.append(text)

    # usbredir

    def send(self, kind, body=b"", id=0, long=True):
        head = struct.pack("<IIQ" if long and self.caps & 1 << 5 else "<III", kind, len(body), id)
        with self.lock:
            try:
                self.conn.sendall(head + body)
            except OSError:
                pass  # QEMU has ended

    def read(self, n):
        data = b""
        while len(data) < n:
            part = self.conn.recv(n - len(data))
            if not part:
                raise EOFError
            data += part
        return data

    def plug(self):
        self.power_up()
        self.plugged = True
        unused = [255] * 32
        kinds, packets = unused[:], [0] * 32
        for ep, kind, size in ((0, 0, 64), (0x80, 0, 64), (0x81, 3, 8), (BULK_IN, 2, self.packet), (BULK_OUT, 2, self.packet)):
            i = (ep & 0x80) >> 3 | ep & 15
            kinds[i], packets[i] = kind, size
        self.send(INTERFACES, struct.pack("<I", 1) + bytes(32) + b"\xff" + bytes(31) + b"\xff" + bytes(31) + bytes(32))
        self.send(ENDPOINTS, bytes(kinds) + bytes([11] * 32) + bytes(32) + struct.pack("<32H", *packets))
        self.send(CONNECT, struct.pack("<BBBBHHH", self.speed, 255, 255, 0, self.vendor, self.product, self.version()))

    def unplug(self):
        with self.lock:
            self.plugged = False
            self.waiting.clear()
            self.received.clear()
        self.send(DISCONNECT)

    def version(self):
        return 0x0200 if self.newer else 0x0100

    def usb(self):
        self.conn, _ = self.server.accept()
        try:
            self.send(HELLO, b"ax88179.py".ljust(64, b"\0") + struct.pack("<I", CAPS), long=False)
            while True:
                kind, length = struct.unpack("<II", self.read(8))
                long = kind != HELLO and self.caps & 1 << 5
                id, = struct.unpack("<Q" if long else "<I", self.read(8 if long else 4))
                body = self.read(length)
                with self.lock:
                    self.packet_from_qemu(kind, id, body)
        except (EOFError, OSError):
            pass

    def packet_from_qemu(self, kind, id, body):
        if kind == HELLO:
            self.caps = CAPS & struct.unpack_from("<I", body, 64)[0]
            assert self.caps == CAPS, f"QEMU has only the capabilities {self.caps:x}"
            if self.plugged:
                self.plug()
        elif not self.plugged:
            pass
        elif kind == RESET:
            self.power_up()
            self.waiting.clear()
        elif kind in (SET_CONFIG, GET_CONFIG):
            self.send(CONFIG_STATUS, bytes([OK, 1]), id)
        elif kind in (SET_ALT, GET_ALT):
            self.send(ALT_STATUS, bytes([OK, body[0], 0]), id)
        elif kind in (INT_START, INT_STOP):
            self.send(INT_STATUS, bytes([OK, body[0]]), id)
        elif kind == CANCEL:
            for w in list(self.waiting):
                if w[0] == id:
                    self.waiting.remove(w)
                    self.send(BULK, struct.pack("<BBHIH", BULK_IN, CANCELLED, 0, 0, 0), id)
        elif kind == CONTROL:
            ep, req, rtype, _, value, index, length = struct.unpack_from("<BBBBHHH", body)
            answer = self.control(rtype, req, value, index, length, body[10:])
            status = STALL if answer is None else OK
            answer = (answer or b"")[:length]
            n = len(answer) if rtype & 0x80 else length
            self.send(CONTROL, struct.pack("<BBBBHHH", ep, req, rtype, status, value, index, n) + answer, id)
        elif kind == BULK:
            ep, _, low, _, high = struct.unpack_from("<BBHIH", body)
            length = low | high << 16
            if ep == BULK_IN:
                self.waiting.append((id, length))
                self.longest = max(self.longest, length)
                self.give()
            elif ep == BULK_OUT:
                status = self.take(body[10:])
                self.send(BULK, struct.pack("<BBHIH", ep, status, low, 0, high), id)

    # The chip

    def control(self, rtype, req, value, index, length, data):
        if rtype == 0x80 and req == 6:
            return self.descriptor(value >> 8)
        if rtype in (0, 1, 2) and req in (1, 3):  # CLEAR_FEATURE
            if rtype == 2:
                self.halted.discard(index)
            return b""
        if rtype not in (0x40, 0xC0):
            return None
        write = rtype == 0x40
        if req == 1:
            if index != length or value + length > 256:
                self.fault(f"register {value:x}: index {index}, length {length}")
                return None
            if not write:
                return bytes(self.regs[value:value + length])
            was_off = self.regs[0x26] & 0x20 == 0
            self.regs[value:value + length] = data
            if value == 0x26 and was_off and data[0] & 0x20:
                self.phy_ready = time.monotonic() + 0.15
                self.phy = [0] * 32
            return b""
        if req == 2:
            if value != 3 or length != 2 or index > 31:
                self.fault(f"PHY {value}, register {index}, length {length}")
                return None
            if time.monotonic() < self.phy_ready or self.regs[0x33] & 3 != 3 or not self.regs[0x26] & 0x20:
                self.fault("the PHY was used before it had power and clocks")
            if write:
                self.write_phy(index, struct.unpack("<H", data)[0])
                return b""
            return struct.pack("<H", self.read_phy(index))
        if req == 8 and self.newer and write:
            self.old_form = value == 0
            return b""
        return None

    def descriptor(self, kind):
        if kind == 1:
            return struct.pack("<BBHBBBBHHHBBBB", 18, 1, 0x0300 if self.speed == SUPER else 0x0210, 255, 255, 0,
                               9 if self.speed == SUPER else 64, self.vendor, self.product, self.version(), 0, 0, 0, 1)
        if kind != 2:
            return None
        ends = b""
        for ep, attr, size, interval in ((0x81, 3, 8, 11), (BULK_IN, 2, self.packet, 0), (BULK_OUT, 2, self.packet, 0)):
            ends += struct.pack("<BBBBHB", 7, 5, ep, attr, size, interval)
            if self.speed == SUPER:
                ends += struct.pack("<BBBBH", 6, 0x30, 0, 0, 8 if attr == 3 else 0)
        body = bytes([9, 4, 0, 0, 3, 255, 255, 0, 0]) + ends
        return struct.pack("<BBHBBBBB", 9, 2, 9 + len(body), 1, 1, 0, 0xA0, 31) + body

    def write_phy(self, reg, val):
        if reg == 0 and val & 0x8000:
            self.phy = [0] * 32
            self.negotiated = None
            return
        self.phy[reg] = val
        if reg == 0 and val & 0x1200 == 0x1200:
            self.negotiated = time.monotonic() + 0.5

    def read_phy(self, reg):
        done = self.link()
        if reg == 1:
            return 0x7949 | (0x0024 if done else 0)
        if reg == 5:
            return 0x45E1 if done else 0
        if reg == 10:
            return 0x0800 if done and self.phy[9] & 0x0200 else 0
        return self.phy[reg]

    def link(self):
        return self.cable and self.negotiated is not None and time.monotonic() > self.negotiated

    def works(self):
        """The link is there, and the MAC is set for it."""
        mode, = struct.unpack_from("<H", self.regs, 0x22)
        if self.link() and mode & 0x0100 and mode & 0x000B != 0x000B:
            self.fault(f"medium {mode:04x} at 1000 Mbit/s")
        return self.link() and mode & 0x0100 != 0

    def take(self, data):
        """A transfer from the PC."""
        if self.stall_out:
            self.stall_out -= 1
            self.halted.add(BULK_OUT)
        if BULK_OUT in self.halted:
            return STALL
        length = struct.unpack_from("<I", data)[0] & 0x1FFFF if len(data) >= 8 else -1
        if length != len(data) - 8 or not 60 <= length <= 1514:
            self.fault(f"a transfer of {len(data)} bytes with a frame of {length}")
        elif len(data) % self.packet == 0:
            self.fault("a transfer to the chip without an end")
        elif self.works():
            self.frames_out += 1
            self.udp.sendto(data[8:], self.target())
        return OK

    def ethernet(self):
        while True:
            frame = self.udp.recv(2048)
            with self.lock:
                mode, = struct.unpack_from("<H", self.regs, 0x0B)
                mine = frame[:6] == bytes(self.regs[0x10:0x16]) or (frame[:6] == b"\xff" * 6 and mode & 8)
                if self.plugged and mode & 0x80 and mine and self.works() and len(self.received) < 64:
                    self.received.append(frame.ljust(60, b"\0"))
                    self.give()

    def give(self):
        """Frames to the PC, as many as the chip is told to collect."""
        while self.waiting and self.received:
            id, room = self.waiting.popleft()
            if self.stall_in:
                self.stall_in -= 1
                self.halted.add(BULK_IN)
            if BULK_IN in self.halted:
                self.send(BULK, struct.pack("<BBHIH", BULK_IN, STALL, 0, 0, 0), id)
                continue
            frames, heads = b"", b""
            while self.received and len(frames) < self.regs[0x2E + 3] * 1024:
                f = self.received.popleft()
                self.frames_in += 1
                frames += f.ljust(len(f) + 7 & ~7, b"\0")
                heads += struct.pack("<I", len(f) << 16 | 0x0800)
                if self.newer:
                    heads += bytes(4)
            data = frames + heads + struct.pack("<HH", len(heads) // 4, len(frames))
            if not self.old_form:
                data = bytes(len(data))  # another form, which the driver has to turn off
            if len(data) > room:
                self.fault(f"{len(data)} bytes for a transfer of {room}")
                data = data[:room]
            self.send(BULK, struct.pack("<BBHIH", BULK_IN, OK, len(data) & 0xFFFF, 0, len(data) >> 16) + data, id)


def target_from(conf):
    """The Ethernet port of a tdfsd, from its settings: they come after this chip."""
    def read():
        with open(conf) as f:
            port = next(l for l in f if l.startswith("ether")).rsplit(":", 1)[1]
        return "127.0.0.1", int(port)
    return read


def add(work, **options):
    """A chip for `run_pc.Machine`, and the arguments for QEMU."""
    path = os.path.join(work, "ax")
    chip = Chip(path, target_from(os.path.join(work, "conf")), **options)
    return chip, ["-chardev", f"socket,id=ax,path={path}", "-device", "usb-redir,chardev=ax,id=redir"]
