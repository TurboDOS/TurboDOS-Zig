#!/usr/bin/env python3
"""Starts the kernel for a real PC (sys/PCSLV.GEN) in QEMU as a laptop would.

    tests/run_pc.py [--no-build] [MACHINE ...]      MACHINE: xhci ehci disk com1
                                                        uefi usbnet biosnet

The image of `zig build stick` is a USB stick, which the PC's BIOS starts, or in
`uefi` and `usbnet` its UEFI firmware (Debian's package ovmf). There is no COM1 (but in `com1`), so commands are typed on the PS/2 keyboard and the
answers are read from the text screen. The network card is an e1000e (82574L);
QEMU has no 82579. In `usbnet` and `biosnet` it is an adapter on USB, and
`usbnet` has two xHCI controllers, as a laptop with an AMD chip. Environment: TDFSD_BIN, and SHOTS=DIR keeps the pictures of
the screen.
"""
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ZIG = os.path.join(ROOT, ".tools", "zig")
TDFSD = os.environ.get("TDFSD_BIN", os.path.join(ROOT, "..", "tdfsd", "tdfsd"))

STICK = ["-drive", "if=none,id=s,format=raw,file={img}"]
NO_COM1 = ["-serial", "none"]
UEFI = ["-drive", "if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd",
        "-drive", "if=pflash,format=raw,file={work}/vars.fd"]
USB_NET = ["-device", "usb-net,netdev=n0,mac=52:54:00:00:15:02"]
MACHINES = {
    "xhci": ["-machine", "q35", "-m", "6144", "-device", "qemu-xhci", *STICK, "-device", "usb-storage,drive=s", *NO_COM1],
    "ehci": ["-machine", "pc", "-m", "512", "-device", "usb-ehci", *STICK, "-device", "usb-storage,drive=s", *NO_COM1],
    "disk": ["-machine", "pc", "-m", "128", "-drive", "format=raw,file={img}", *NO_COM1],
    "com1": ["-machine", "q35", "-m", "256", "-drive", "format=raw,file={img}", "-serial", "file:{work}/com1"],
    "uefi": ["-machine", "q35", "-m", "6144", *UEFI, "-device", "qemu-xhci", *STICK,
             "-device", "usb-storage,drive=s,bootindex=1", *NO_COM1],
    "usbnet": ["-machine", "q35", "-m", "2048", *UEFI, "-device", "qemu-xhci,id=x", "-device", "qemu-xhci,id=y", *STICK,
               "-device", "usb-storage,drive=s,bus=y.0,bootindex=1", *USB_NET[:1], USB_NET[1] + ",bus=x.0", *NO_COM1],
    "biosnet": ["-machine", "pc", "-m", "512", "-device", "qemu-xhci", *STICK, "-device", "usb-storage,drive=s", *USB_NET, *NO_COM1],
}

PORTS = threading.Lock()
USED = set()

KEYS = {" ": "spc", "\n": "ret", ".": "dot", ":": "shift-semicolon", ";": "semicolon", "/": "slash",
        "*": "shift-8", "-": "minus", "=": "equal", "_": "shift-minus", "\x13": "ctrl-s", "\x03": "ctrl-c", "\0": "ctrl-2",
        "①": "alt-f1", "②": "alt-f2", "③": "alt-f3"}


def free_ports(n):
    """Numbers that are free for TCP and UDP, all different."""
    with PORTS:
        found = []
        while len(found) < n:
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as t, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as u:
                t.bind(("127.0.0.1", 0))
                port = t.getsockname()[1]
                try:
                    u.bind(("127.0.0.1", port))
                except OSError:
                    continue
            if port not in USED:
                USED.add(port)
                found.append(port)
        return found


def shadow_addresses(elf):
    """Where the kernel keeps the text of the screens, and which one is in front."""
    names = subprocess.run(["nm", elf], check=True, capture_output=True, text=True).stdout
    return [int(re.search(rf"^f*(\w+) b drivers\.{name}$", names, re.M)[1], 16) & 0x7FFFFFFF
            for name in (r"vga_text\.shadow", r"vt100\.Screens\(.*\)\.front")]


class Machine:
    def __init__(self, name, work, image, elf=os.path.join(ROOT, "zig-out", "bin", "tdos-x64.elf")):
        self.name, self.work = name, work
        img = os.path.join(work, "stick.img")
        shutil.copy(image, img)
        with open(img, "rb") as f:
            self.before = f.read()
        self.img = img
        ports = free_ports(3)
        self.drive = os.path.join(work, "A")
        os.makedirs(self.drive)
        os.makedirs(os.path.join(work, "sys"))
        bindir = os.path.dirname(elf)  # the commands of the same build
        for f in os.listdir(bindir):
            if f.endswith(".X64"):
                shutil.copy2(os.path.join(bindir, f), self.drive)
        with open(os.path.join(work, "conf"), "w") as f:
            f.write(f"listen = 127.0.0.1:{ports[2]}\nnode = 0x0101\nsysdir = {work}/sys\ndrive A = {self.drive}\n"
                    f"ether = udp:127.0.0.1:{ports[0]}\nmac = 02:00:54:44:46:53\n"
                    f"assign = 0x0120-0x01FE\nnodefile = {work}/nodes\n")
        self.log = open(os.path.join(work, "tdfsd.log"), "wb")
        self.tdfsd = subprocess.Popen([TDFSD, "-v", "-c", os.path.join(work, "conf")], stdout=self.log, stderr=self.log)
        self.text, self.front = 0xB8000, None
        if "{work}/vars.fd" in " ".join(MACHINES[name]):
            shutil.copy("/usr/share/OVMF/OVMF_VARS_4M.fd", os.path.join(work, "vars.fd"))
            self.text, self.front = shadow_addresses(elf)
        if not any("netdev=n0" in a or "usb-redir" in a for a in MACHINES[name]):
            MACHINES[name] = [*MACHINES[name], "-device", "e1000e,netdev=n0,mac=52:54:00:00:15:02"]
        qmp = os.path.join(work, "qmp")
        args = [a.format(img=img, work=work) for a in MACHINES[name]]
        self.qemu = subprocess.Popen(
            ["qemu-system-x86_64", "-no-reboot", "-display", "none", "-vga", "std",
             "-qmp", f"unix:{qmp},server=on,wait=off",
             "-netdev", f"dgram,id=n0,local.type=inet,local.host=127.0.0.1,local.port={ports[1]},"
                        f"remote.type=inet,remote.host=127.0.0.1,remote.port={ports[0]}",
             *args])
        for _ in range(100):
            if os.path.exists(qmp):
                break
            time.sleep(0.05)
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.connect(qmp)
        self.file = self.sock.makefile("rw")
        self.file.readline()
        self.command("qmp_capabilities")

    def command(self, execute, **arguments):
        self.file.write(json.dumps({"execute": execute, "arguments": arguments}) + "\n")
        self.file.flush()
        while True:
            answer = json.loads(self.file.readline())
            if "error" in answer:
                raise RuntimeError(f"{self.name}: {execute}: {answer['error']}")
            if "return" in answer:
                return answer["return"]

    def monitor(self, line):
        return self.command("human-monitor-command", **{"command-line": line})

    def memory(self, at, size):
        path = os.path.join(self.work, "text")
        self.command("pmemsave", val=at, size=size, filename=path)
        with open(path, "rb") as f:
            return f.read()

    def cells(self):
        """Characters and colours."""
        front = self.memory(self.front, 1)[0] if self.front else 0
        return self.memory(self.text + front * 3840, 3840)

    def screen(self):
        cells = self.cells()
        return [cells[r * 160:r * 160 + 160:2].decode("cp437").rstrip(" \0") for r in range(24)]

    def type(self, text):
        for ch in text:
            key = KEYS.get(ch) or (f"shift-{ch.lower()}" if ch.isupper() else ch)
            self.monitor(f"sendkey {key} 10")
            time.sleep(0.03)

    def wait(self, what, limit=30):
        end = time.monotonic() + limit
        while time.monotonic() < end:
            if self.qemu.poll() is not None:
                raise RuntimeError(f"{self.name}: QEMU has ended, waiting for {what}")
            lines = self.screen()
            if what(lines) if callable(what) else any(what in l for l in lines):
                return lines
            time.sleep(0.1)
        raise RuntimeError(f"{self.name}: no {what!r} on the screen:\n" + "\n".join(self.screen()))

    def run(self, command, limit=30):
        """Types a command on a cleared part of the screen, and waits for the next prompt."""
        self.type(command + "\n")

        def done(lines):
            text = [l for l in lines if l]
            at = [i for i, l in enumerate(text) if l.endswith("}" + command) or l.endswith("}" + command.upper())]
            return bool(at) and text[-1].endswith("A}") and len(text) - 1 > at[-1]
        return self.wait(done, limit)

    def shot(self, name):
        folder = os.environ.get("SHOTS")
        if folder:
            self.monitor(f"screendump {os.path.abspath(folder)}/{self.name}-{name}.ppm")

    def close(self):
        for p in (self.qemu, self.tdfsd):
            if p.poll() is None:
                p.kill()
            p.wait()
        self.log.close()


def front(number, last="0A}"):
    """The screen of session 1 or 2 is shown, and `last` is its last line."""
    def seen(lines):
        text = [l for l in lines if l]
        return bool(text) and text[-1].endswith(last) and ("Session 2 ready" in text) == (number == 2)
    return seen


# A screen that a program has drawn: a frame, colours, and the cursor in the middle.
FULL = ("\x1b[2J\x1b[H\x1b[7mTITLE\x1b[m\x1b[24;1H\x1b[1;33;44mFOOT\x1b[m"
        "\x1b(0\x1b[3;5Hlqqk\x1b[4;5Hmqqj\x1b(B\x1b[10;20Hmiddle")


def own_screens(m):
    """Each session has its own screen, also for what it writes behind the other one."""
    with open(os.path.join(m.drive, "FULL.TXT"), "w") as f:
        f.write(FULL)
    with open(os.path.join(m.drive, "LONG.TXT"), "w") as f:  # it ends with a question to the terminal
        f.write("".join(f"LINE {i:05}\r\n" for i in range(3000)) + "\x1b[6n")
    m.type("type full.txt\n")
    m.wait(lambda l: l[0] == "TITLE" and l[23] == "FOOT" and l[9].strip().startswith("middle") and any("0A}" in x for x in l), 10)
    time.sleep(0.5)
    before = m.cells()
    m.type("②")
    m.wait(front(2), 10)
    m.shot("session2")
    m.run("ver")
    m.type("①")
    m.wait(lambda l: l[0] == "TITLE", 10)
    time.sleep(0.5)
    assert m.cells() == before, "the screen of session 1 has changed:\n" + "\n".join(m.screen())
    m.shot("session1")
    with open(os.path.join(m.drive, "CLEAR.TXT"), "w") as f:
        f.write("\x1b[2J\x1b[H")
    m.type("type clear.txt\n")
    m.wait(front(1), 10)
    m.wait(lambda l: "TITLE" not in l and len([x for x in l if x]) == 1, 10)
    m.type("type long.txt\n②")
    m.wait(front(2), 10)
    time.sleep(3)
    m.run("ver")
    assert not any("LINE" in l or "[" in l for l in m.screen()), m.screen()
    m.type("①")
    lines = m.wait(lambda l: "LINE 02999" in l, 20)
    at = lines.index("LINE 02999")
    assert lines[:at + 1] == [f"LINE {i:05}" for i in range(2999 - at, 3000)], lines
    m.type("\x13\x03")  # what the terminal has answered is on the command line
    m.wait(front(1), 10)


def session_keys(m):
    """Alt-F1 and Alt-F2 with sessions 1 and 2, from session 1."""
    # What is typed right before the key and right after it goes to the right session.
    m.type("us②ver\n")
    m.wait(front(2), 10)
    assert any("}ver" in l for l in m.screen()), m.screen()
    m.type("①er\n")
    m.wait(front(1), 10)
    assert any("Current user: 0" in l for l in m.screen()[-6:]), m.screen()
    # It also leaves a program that computes, one that has stopped, and a console
    # without an attention character, and the session's own key does nothing.
    m.type("spin\n")
    m.wait(lambda l: [x for x in l if x][-1] == "SPINNING", 10)
    m.type("②")
    m.wait(front(2), 10)
    m.type("①\x13②")
    m.wait(front(2), 10)
    m.type("①")
    time.sleep(0.5)
    m.type("\x13\x03")
    m.wait(front(1), 10)
    m.run("setattn off")
    m.type("②")
    m.wait(front(2), 10)
    m.type("②①")
    m.wait(front(1), 10)
    m.run("setattn on")
    m.type("v③")
    m.wait(lambda l: [x for x in l if x][-2:] == ["[No session 3]", "0A}v"], 10)
    m.type("er\n")
    m.wait(lambda l: "TurboDOS-Zig" in [x for x in l if x][-2], 10)


def check(name, image, tmp):
    work = os.path.join(tmp, name)
    os.makedirs(work)
    m = Machine(name, work, image)
    try:
        if name == "disk":  # the cable is put in late
            m.command("set_link", name="n0", up=False)
            m.wait("No network link: check the cable")
            m.command("set_link", name="n0", up=True)
        m.wait("0A}", 60)
        m.shot("start")
        lines = m.screen()
        card = "USB Ethernet: 0525:a4a2, address" if "usb-net" in " ".join(MACHINES[name]) else "Intel 82574L, address 52:54:00:00:15:02"
        assert any(card in l for l in lines), lines
        # Small and capital letters, digits, and a program that is loaded over the network.
        m.run("ver")
        assert any("TurboDOS" in l for l in m.screen()), m.screen()
        m.run("HELLO")
        # A file written and read back through the card.
        data = bytes(i * 7 & 0xFF for i in range(300_000))
        with open(os.path.join(m.drive, "BIG.DAT"), "wb") as f:
            f.write(data)
        t = time.monotonic()
        m.run("copy big.dat new.dat", 60)
        took = time.monotonic() - t
        with open(os.path.join(m.drive, "NEW.DAT"), "rb") as f:
            assert f.read(len(data)) == data, "the copy differs"
        m.run("dir s*.*")  # less than a screen
        m.shot("dir")
        # Ctrl-S, Ctrl-C end a program.
        m.type("spin\n")
        time.sleep(1)
        m.type("\x13")
        time.sleep(0.3)
        m.type("\x03")
        m.wait(lambda l: [x for x in l if x][-1].endswith("0A}"), 10)
        # A session's number after Ctrl-S L, also with Ctrl still down, and one that isn't there.
        m.run("session new")
        for keys, at in (("\x13l2", 2), ("\x13l\x131", 1), ("\x13l\0", 2), ("\x131", 1)):
            m.type(keys)
            m.wait(front(at), 10)
        m.type("\x13l7")
        m.wait("[No session 7]", 10)
        m.run("ver")
        session_keys(m)
        own_screens(m)
        if name == "com1":
            with open(os.path.join(work, "com1"), "rb") as f:
                out = f.read()
            assert b"0A}" in out and b"Intel 82574L" in out, out[-500:]
        m.type("shutdown\n")
        m.qemu.wait(timeout=20)
        with open(m.img, "rb") as f:
            assert f.read() == m.before, "the stick has changed"
        return f"  [{name}] start, keyboard, screen, network, COPY 300 KB ({took:.1f} s), Ctrl-S Ctrl-C, Alt-F1, own screens, shutdown PASS"
    finally:
        m.close()


def main():
    args = sys.argv[1:]
    build = "--no-build" not in args
    names = [a for a in args if a != "--no-build"] or list(MACHINES)
    if any(n not in MACHINES for n in names):
        raise SystemExit(__doc__)
    if build:
        subprocess.run([ZIG, "build", "install", "stick", "-Dgen=sys/PCSLV.GEN"], cwd=ROOT, check=True)
    image = os.path.join(ROOT, "zig-out", "bin", "tdos-pc.img")
    failed = False
    with tempfile.TemporaryDirectory(prefix="tdos-pc-") as tmp, ThreadPoolExecutor(min(4, os.cpu_count())) as pool:
        for name, job in [(n, pool.submit(check, n, image, tmp)) for n in names]:
            try:
                print(job.result(), flush=True)
            except Exception as e:  # report every machine
                failed = True
                print(f"  [{name}] FAILED: {type(e).__name__}: {e}", flush=True)
    if failed:
        raise SystemExit("PC: some checks FAILED")
    print("=== PC: all checks passed")


if __name__ == "__main__":
    main()
