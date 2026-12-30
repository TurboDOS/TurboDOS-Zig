#!/usr/bin/env python3
"""Runs the same program on the 8086 TurboDOS slave and on the Zig kernel and
compares the messages that tdfsd receives, and the time they take.

    tests/compare86/compare86.py SYSDIR86 [ELF [PROGDIR]]

SYSDIR86 holds OSSLAVEV.SYS (tdfsd: scripts/sysgen.sh DIST SYSDIR86 V).
The boot floppy is tdfsd's build/tdosbootW.img (scripts/build-boot.sh build W).
ELF is tdos-x64.elf, tdos-rv64.elf or tdos-rv32.elf (default zig-out/bin/tdos-x64.elf).
TDFSD is the tdfsd checkout (default ../tdfsd beside this repository).
"""
import os
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
TDFSD = os.environ.get("TDFSD", os.path.join(ROOT, "..", "tdfsd"))
FN = {15: "open", 16: "close", 17: "search first", 18: "search next", 19: "delete", 20: "read", 21: "write",
      22: "make", 23: "rename", 30: "set attributes", 33: "read random", 34: "write random", 35: "file size",
      42: "lock", 43: "unlock"}


def port(kind):
    with socket.socket(socket.AF_INET, kind) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def run(label, qemu, prompt, extra_files, sysdir, timeout=120):
    tmp = tempfile.mkdtemp(prefix=f"cmp-{label}-")
    try:
        a = os.path.join(tmp, "A")
        os.makedirs(a)
        for f in extra_files:
            shutil.copy(f, os.path.join(a, "CMPTEST" + os.path.splitext(f)[1]))
        with open(os.path.join(a, "BIG.DAT"), "wb") as f:
            f.write(b"".join(struct.pack("<I", i) * 32 for i in range(4096)))
        udp, qudp = port(socket.SOCK_DGRAM), port(socket.SOCK_DGRAM)
        conf, trace = os.path.join(tmp, "conf"), os.path.join(tmp, "trace")
        with open(conf, "w") as f:
            f.write(f"listen = 127.0.0.1:{port(socket.SOCK_STREAM)}\nnode = 0x0101\nsysdir = {sysdir or tmp}\nsuffix = V\n"
                    f"drive A = {a}\nether = udp:127.0.0.1:{udp}\nmac = 02:00:54:44:46:53\n"
                    f"assign = 0x0120-0x01FE\nnodefile = {tmp}/nodes\n")
        log = open(os.path.join(tmp, "log"), "w")
        td = subprocess.Popen([os.path.join(TDFSD, "tdfsd"), "-t", trace, "-c", conf], stdout=log, stderr=log)
        time.sleep(0.2)
        net = (f"dgram,id=n0,local.type=inet,local.host=127.0.0.1,local.port={qudp},"
               f"remote.type=inet,remote.host=127.0.0.1,remote.port={udp}")
        q = subprocess.Popen([*qemu, "-netdev", net], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        os.set_blocking(q.stdout.fileno(), False)
        out = b""

        def until(text, limit):
            nonlocal out
            end = time.monotonic() + limit
            start = len(out)
            while text not in out[start:]:
                out += q.stdout.read() or b""
                if time.monotonic() > end or q.poll() is not None:
                    raise SystemExit(f"{label}: no {text!r} in:\n{out.decode(errors='replace')}\n{open(log.name).read()[-2000:]}")
                time.sleep(0.01)
        try:
            until(prompt, 60)
            time.sleep(0.5)
            for ch in b"CMPTEST\r":
                q.stdin.write(bytes([ch]))
                q.stdin.flush()
                time.sleep(0.02)
            until(b"CMPTEST done", timeout)
            until(prompt, 10) if prompt not in out[out.rindex(b"CMPTEST done"):] else None
            time.sleep(0.3)
        finally:
            q.kill()
            q.wait()
            td.terminate()
            td.wait()
        with open(trace) as f:
            return parse(f.read())
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def parse(text):
    """[(time, direction, message)] of the DATA frames."""
    msgs = []
    for m in re.finditer(r"^(\d+\.\d+) link\d+ ([RT]) DATA .*\n((?:    .*\n)*)", text, re.M):
        msgs.append((float(m[1]), m[2], bytes.fromhex(m[3].replace("\n", " "))))
    return msgs


def is_open(msg, name):
    return len(msg) == 56 and msg[12] == 15 and msg[20:31] == name


def between(msgs, first, last):
    t = [i for i, (_, d, m) in enumerate(msgs) if d == "R" and (is_open(m, first) or is_open(m, last))]
    return msgs[t[0]:t[-1] + 1]


def normal(msg):
    """The message without what may differ from run to run."""
    b = bytearray(msg)
    b[1:3] = b[4:6] = b[6:8] = b"\0\0"      # MSGDID, MSGSID, MSGOID: node addresses
    b[3] = b[8] = 0                         # MSGPID, MSGOPR: process ids
    if len(b) >= 19 and not b[18] & 0x20:   # a C-function, here always one with an FCB
        b[14:18] = b"\0" * 4                # DX is the FCB address on the 8086, BX is not used
    if len(b) >= 56:
        b[39:44] = b"\0" * 5                # tdfsd's own handle for the open file
        b[55] = 0                           # COMPAT in the .PAR file, reported once
    return bytes(b)


def summary(msgs):
    """The functions from the end of the first prompt to MARK 1, and after MARK 4."""
    marks = [i for i, (_, d, m) in enumerate(msgs) if d == "R" and len(m) == 56 and m[12] == 15 and m[20:24] == b"MARK"]
    def names(part):
        out = []
        for _, d, m in part:
            if d == "R" and len(m) >= 19 and not m[10] & 0x80:
                n = f"{'T' if m[18] & 0x20 else 'C'}{m[12]}" + ("!first" if m[10] & 1 else "") + ("!last" if m[10] & 2 else "")
                if not out or out[-1][0] != n:
                    out.append([n, 0])
                out[-1][1] += 1
        return " ".join(n if c == 1 else f"{n}*{c}" for n, c in out)
    return names(msgs[:marks[0] + 1]) + "  ...  " + names(msgs[marks[-1] + 1:])


def show(msg):
    fields = {0: "len", 9: "MSGLVL", 10: "MSGFCD", 11: "AL", 12: "CL", 13: "CH", 14: "DL", 15: "DH", 16: "BL",
              17: "BH", 18: "user", 19: "FCB drive", 55: "compat"}
    return lambda i: fields.get(i, f"FCB+{i - 19}" if i < 55 else f"record+{i - 56}")


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    sys86 = os.path.abspath(sys.argv[1])
    elf = os.path.abspath(sys.argv[2] if len(sys.argv) > 2 else os.path.join(ROOT, "zig-out", "bin", "tdos-x64.elf"))
    progs = sys.argv[3] if len(sys.argv) > 3 else os.path.dirname(elf)
    cpu = re.search(r"tdos-(\w+)", elf)[1]

    cmd = os.path.join(tempfile.gettempdir(), f"CMPTEST-{os.getpid()}.CMD")
    img = subprocess.run(["nasm", "-f", "bin", "-o", "/dev/stdout", os.path.join(HERE, "cmptest.asm")],
                         check=True, stdout=subprocess.PIPE).stdout
    img += b"\0" * (-len(img) % 16)
    head = struct.pack("<BHHHH", 1, len(img) // 16, 0, len(img) // 16 + 0x10, 0)
    with open(cmd, "wb") as f:
        f.write(head.ljust(128, b"\0") + img)

    floppy = os.path.join(TDFSD, "build", "tdosbootW.img")
    q86 = ["qemu-system-i386", "-machine", "pc", "-cpu", "486", "-m", "4", "-display", "none", "-monitor", "none",
           "-serial", "stdio", "-drive", f"file={floppy},format=raw,if=floppy,snapshot=on", "-boot", "a",
           "-device", "virtio-net-pci,netdev=n0,disable-modern=on,mac=52:54:00:00:02:01"]
    if cpu == "x64":
        qz = ["qemu-system-x86_64", "-machine", "pc", "-device", "virtio-net-pci,netdev=n0,mac=52:54:00:00:04:01"]
        ext = "X64"
    else:
        ext = "R" + cpu[2:]
        qz = [f"qemu-system-riscv{cpu[2:]}", "-machine", "virt", "-global", "virtio-mmio.force-legacy=false",
              "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:04:01"]
    qz += ["-m", "128", "-display", "none", "-monitor", "none", "-serial", "stdio", "-kernel", elf]
    try:
        files = [cmd, os.path.join(progs, f"CMPTEST.{ext}")]  # both in both runs: the same directory
        old = run("8086", q86, b"0A}", files, sys86)
        new = run(cpu, qz, b"0A}", files, None)
    finally:
        os.unlink(cmd)

    m1, m2, m3, m4 = (b"MARK  %d $$$" % i for i in (1, 2, 3, 4))
    differ = 0
    for direction, what in (("R", "requests"), ("T", "replies")):
        o = [m for _, d, m in between(old, m1, m2) if d == direction]
        n = [m for _, d, m in between(new, m1, m2) if d == direction]
        print(f"{what}: 8086 {len(o)}, {cpu} {len(n)}")
        if len(o) != len(n):
            differ += 1
            print("   functions 8086:", [m[12] for m in o], f"\n   functions {cpu}:", [m[12] for m in n])
        for i, (x, y) in enumerate(zip(o, n)):
            x, y = normal(x), normal(y)
            if x != y:
                differ += 1
                name = show(x)
                d = [f"{name(k)} {x[k]:02X}/{y[k]:02X}" for k in range(min(len(x), len(y))) if x[k] != y[k]]
                print(f"   {i:3} {FN.get(x[12], x[12])}: " + ", ".join(([f"length {len(x)}/{len(y)}"] if len(x) != len(y) else []) + d))
    compat = [next(m[55] for _, d, m in x if d == "R" and len(m) >= 56) for x in (old, new)]
    if compat[0] != compat[1]:
        print(f"COMPAT differs in the .PAR files: 8086 {compat[0]:02X}, {cpu} {compat[1]:02X}")
    print("messages:", "all equal" if differ == 0 else f"{differ} differ")

    for label, msgs in (("8086", old), (cpu, new)):
        print(f"{label:>5}: start and end: {summary(msgs)}")
    for label, msgs in (("8086", old), (cpu, new)):
        read, calls = between(msgs, m2, m3), between(msgs, m3, m4)
        t = read[-1][0] - read[0][0]
        c = calls[-1][0] - calls[0][0]
        recs = sum(1 for _, d, m in read if d == "R" and m[12] == 20)
        print(f"{label:>5}: {recs} records in {t:.3f} s = {t / recs * 1e6:.0f} us each, {recs * 128 / t / 1024:.0f} KB/s; "
              f"system call {c / 200000 * 1e6:.2f} us")


if __name__ == "__main__":
    main()
