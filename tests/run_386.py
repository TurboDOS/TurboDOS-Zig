#!/usr/bin/env python3
"""End-to-end QEMU test of `.386` programs on x86-64 (`LOD386`).

Builds tests/prog386/t386.zig as an M386 program and runs it on the x64 kernel
against a private tdfsd (A:) and a local FAT32 disk (B:): loader, base page,
INT 0x30 calls, bad pointers, faults, ^S ^C on a spinning program, damaged
files, and `.386` next to `.X64` programs in two sessions.

T386_DIR=DIR also runs programs of TurboDOS86. DIR needs, from that repository:
STRES386.386 and FPU386.386 (pcsmp/tests/build.sh DIR), TLINK86.386
(tools/tlink86), and crt0_386.o, libc386.a, test_libc.o as TSTLIBC.O and
TSTLIBC.386 (tools/libc386, see its README), with these names in capitals.
"""

import os
import struct
import subprocess
import sys
import tempfile

from run_sessions import (
    EXTRA_X64, FAT32_PART_OFF, ROOT, TDFSD_BIN, ZIG, QemuSession, create_fat32_image, fsck_fat,
    make_par, populate_remote_a, pty_wait, spawn_session, start_tdfsd,
)

SRC = os.path.join(ROOT, "tests", "prog386")
PROMPT = b"0A}"
EXTRA = ("STRES386.386", "FPU386.386", "TLINK86.386", "CRT0_386.O", "TSTLIBC.O", "LIBC386.A", "TSTLIBC.386")


def make_m386(load: int, image: bytes, entry: int, **over) -> bytes:
    h = dict(magic=b"M386", version=1, hdr_size=32, flags=0, load=load, size=len(image), entry=entry, min_kb=256)
    h.update(over)
    return struct.pack(
        "<4sBBHIIII8x", h["magic"], h["version"], h["hdr_size"], h["flags"],
        h["load"], h["size"], h["entry"], h["min_kb"],
    ) + image


def elf_to_m386(elf_path: str) -> bytes:
    """What tlink86 does with an ELF: the loaded parts as one image, without BSS."""
    with open(elf_path, "rb") as f:
        elf = f.read()
    assert elf[:5] == b"\x7fELF\x01", "expected a 32-bit ELF"
    entry, phoff = struct.unpack_from("<II", elf, 24)
    phentsize, phnum = struct.unpack_from("<HH", elf, 42)
    segs = []
    for i in range(phnum):
        ptype, off, vaddr, _, filesz = struct.unpack_from("<5I", elf, phoff + i * phentsize)
        if ptype == 1 and filesz:
            segs.append((vaddr, elf[off : off + filesz]))
    base = min(v for v, _ in segs)
    image = bytearray(max(v + len(d) for v, d in segs) - base)
    for v, d in segs:
        image[v - base : v - base + len(d)] = d
    return make_m386(base, bytes(image), entry)


def build_t386(tmp: str) -> bytes:
    elf = os.path.join(tmp, "t386.elf")
    subprocess.run(
        [
            ZIG, "build-exe", os.path.join(SRC, "t386.zig"), "-target", "x86-freestanding", "-mcpu", "i686+sse2",
            "-O", "ReleaseSmall", "-fno-entry", "--script", os.path.join(SRC, "t386.ld"),
            "--cache-dir", os.path.join(tmp, "zc"), f"-femit-bin={elf}",
        ],
        cwd=tmp, check=True,
    )
    return elf_to_m386(elf)


def build_kernel(tmp: str) -> tuple[str, str]:
    gen, par, prefix = (os.path.join(tmp, n) for n in ("X64386.GEN", "X64386.PAR", "out"))
    with open(gen, "w") as f:
        f.write("ARCH_X86_64\nPLAT_PC\nSTDSLAVE\nCONUART\nCKTVIO\nDISK_VIRTIO\nVFS_FAT32\nLOD386\n")
    with open(par, "w") as f:
        f.write(make_par("0x80,(0x0101), 0x00,(0x0000)"))
    subprocess.run([ZIG, "build", f"-Dgen={gen}", "-p", prefix], cwd=ROOT, check=True)
    return os.path.join(prefix, "bin", "tdos-x64.elf"), os.path.join(prefix, "bin")


def put(drive_a: str, name: str, data: bytes) -> None:
    path = os.path.join(drive_a, name)
    with open(path, "wb") as f:
        f.write(data)
    if name.endswith((".386", ".X64")):
        os.setxattr(path, "user.turbodos.attr", b"\x10")  # Global


def check(out: str, name: str) -> str:
    assert "FAIL" not in out and f"{name} DONE 00000000" in out, f"T386 {name} failed:\n{out}"
    return out


def test_programs(sess: QemuSession) -> None:
    out = check(sess.run_cmd("T386 basic b:mixed.txt", timeout=40), "BASIC")
    assert "TAIL[ BASIC B:MIXED.TXT]" in out, f"command tail wrong:\n{out}"
    # Such a program has room for 125 characters after its name, and nothing is cut off.
    check(sess.run_cmd("T386 USER ".ljust(4 + 1 + 125, "x")), "USER")
    out = sess.run_cmd("T386 USER ".ljust(4 + 1 + 126, "x") + "\\VER")
    assert "Command line too long for this program" in out and "DONE" not in out and "TurboDOS-Zig" not in out, out
    print("basic: loader, base page, registers, calls PASS")


def test_faults(sess: QemuSession) -> None:
    for name, vector in (("OUTSIDE", None), ("KERNEL", None), ("DIVIDE", 0), ("CLI", 13), ("PORT", 13), ("INT80", 13)):
        out = sess.run_cmd(f"T386 {name}")
        assert "Program fault:" in out and "DONE" not in out, f"T386 {name} was not stopped:\n{out}"
        if vector is not None:
            assert f"vector={vector}" in out or f"vector=0x{vector:x}" in out.lower(), f"T386 {name}:\n{out}"
    check(sess.run_cmd("T386 USER"), "USER")  # and the next program still runs
    print("faults stay in the program PASS")


def test_attention(sess: QemuSession) -> None:
    sess.proc.stdin.write(b"T386 SPIN\r")
    sess.wait_for(b"SPINNING")
    sess.proc.stdin.write(b"\x13")
    sess.proc.stdin.write(b"\x03")
    sess.wait_for(PROMPT)
    check(sess.run_cmd("T386 USER"), "USER")
    print("abort of a spinning program PASS")


def test_lookup(sess: QemuSession) -> None:
    # BOTH.X64 is VER, BOTH.386 is T386: the native one goes first
    out = sess.run_cmd("BOTH USER")
    assert "TurboDOS-Zig" in out and "DONE" not in out, f"BOTH should run BOTH.X64:\n{out}"
    check(sess.run_cmd("BOTH.386 USER"), "USER")
    # From the search drive, while B: is current
    sess.run_cmd("B:", expect_prompt=b"\nB}")
    check(sess.run_cmd("T386 USER", expect_prompt=b"\nB}"), "USER")
    sess.run_cmd("COPY A:T386.386 B:LOCAL.386 ;N", expect_prompt=b"\nB}")
    check(sess.run_cmd("LOCAL USER", expect_prompt=b"\nB}"), "USER")  # from the FAT disk
    sess.run_cmd("DELETE LOCAL.386 ;N", expect_prompt=b"\nB}")
    sess.run_cmd("A:")
    out = sess.run_cmd("NOSUCH")
    assert "NOSUCH" in out and "fault" not in out, out
    print("finding programs: .X64 first, search drive, FAT disk PASS")


def test_damaged(sess: QemuSession) -> None:
    for name in ("BADMAGIC", "BADVER", "BADHDR", "TOOBIG", "WRAP", "MINKB", "SHORT", "EMPTY"):
        out = sess.run_cmd(name)
        assert "Program load unsuccessful" in out, f"{name}.386 was not refused:\n{out}"
    out = sess.run_cmd("LARGEST", timeout=90)
    assert "Program fault" not in out and "unsuccessful" not in out, f"LARGEST.386 did not run:\n{out}"
    check(sess.run_cmd("T386 USER"), "USER")
    print("damaged files refused, largest image runs PASS")


def test_sessions(sess: QemuSession) -> None:
    sid = spawn_session(sess, "386")
    # .386 beside .386, then .386 beside .X64, with x87, SSE and segments in use
    sess.run_cmd(f"SESTST PTY {sid} T386 HOLD 1")
    check(sess.run_cmd("T386 HOLD 2", timeout=90), "HOLD")
    pty_wait(sess, sid, "HOLD DONE 00000000", "386 beside 386", max_rounds=60)
    sess.run_cmd(f"SESTST PTY {sid} T386 HOLD 1")
    out = sess.run_cmd("SESTST MEMFP 1 40", timeout=60)
    assert "MEMFP 1 OK" in out and "MEMFP 1 FAIL" not in out, f"SESTST beside a .386 failed:\n{out}"
    pty_wait(sess, sid, "HOLD DONE 00000000", "386 beside X64", max_rounds=60)

    # Bytes 100-149 locked by one session are busy for the other until it ends
    sess.run_cmd(f"SESSION END {sid}")
    for drive in "AB":
        sid = spawn_session(sess, "386")
        sess.run_cmd(f"SESTST PTY {sid} T386 LOCK {drive} WAIT")
        pty_wait(sess, sid, "RANGE LOCKED", "range lock")
        out = sess.run_cmd(f"T386 LOCK {drive}")
        assert "RANGE BUSY" in out, f"range lock of the other session not seen on {drive}:\n{out}"
        out = sess.run_cmd(f"SESSION END {sid}")  # in the middle of its program
        assert f"Session {sid} ended" in out, out
        out = sess.run_cmd(f"T386 LOCK {drive}")
        assert "RANGE LOCKED" in out, f"range still locked on {drive} after SESSION END:\n{out}"

    sid = spawn_session(sess, "386")
    sess.run_cmd(f"SESTST PTY {sid} T386 SPIN")
    pty_wait(sess, sid, "SPINNING", "spin")
    out = sess.run_cmd(f"SESSION END {sid}")
    assert f"Session {sid} ended" in out, out
    # After a .386 program ended, .X64 programs get native calls again
    out = sess.run_cmd("SESTST MEMFP 1 4", timeout=40)
    assert "MEMFP 1 OK" in out, out
    print("two sessions, range locks, SESSION END PASS")


def test_turbodos86(sess: QemuSession, drive_a: str) -> None:
    """The programs of TurboDOS86, as they come from its build."""
    for _ in range(2):  # the second run must not see the FPU state of the first
        out = sess.run_cmd("FPU386", timeout=60)
        assert "FPU386 PASS" in out, f"FPU386:\n{out}"
        out = sess.run_cmd("FPU386 MF", timeout=60)  # leaves an unmasked x87 error
        assert "Program fault: vector=" in out, f"FPU386 MF:\n{out}"
    print("FPU386 PASS")

    # The linker runs here, and makes the same file as on Linux
    out = sess.run_cmd("TLINK86 -m 512 -o LINKED.386 CRT0_386.O TSTLIBC.O LIBC386.A", timeout=60)
    with open(os.path.join(drive_a, "TSTLIBC.386"), "rb") as f, open(os.path.join(drive_a, "LINKED.386"), "rb") as g:
        want, got = f.read(), g.read()
    assert got[: len(want)] == want and not got[len(want) :].strip(b"\0\x1a"), f"LINKED.386 differs:\n{out}"
    out = sess.run_cmd("LINKED", timeout=60)
    assert "FAIL" not in out and "fault" not in out, f"libc386 self-test:\n{out}"
    print("TLINK86 output identical; libc386 self-test:", " / ".join(out.split("\r\n")[1:-1]))

    stres386(sess, "STRES386 0", PROMPT)
    sess.run_cmd("B:", expect_prompt=b"\nB}")
    sess.proc.stdin.write(b"STRES386 0 FAT CLI\r")
    stres386(sess, "", b"\nB}")
    sess.run_cmd("A:")


def stres386(sess: QemuSession, cmd: str, prompt: bytes) -> None:
    if cmd:
        sess.proc.stdin.write(cmd.encode("ascii") + b"\r")
    out = sess.wait_for(b"RESULT id=", timeout=100).decode("latin1")
    out += sess.wait_for(prompt, timeout=30).decode("latin1")
    # T04 sets the clock and reads it back. tdfsd accepts that, but leaves the
    # Linux clock alone, so this one can't pass here.
    bad = [ln for ln in out.splitlines() if "[FAIL]" in ln and "T04 time (cmp=" not in ln]
    assert not bad and "fault" not in out, f"STRES386:\n{out}"
    print("STRES386:", out[out.rindex("RESULT id=") :].splitlines()[0], "(T04 can't pass with tdfsd)")


def main() -> int:
    if not os.path.exists(TDFSD_BIN):
        raise RuntimeError(f"tdfsd binary not found at {TDFSD_BIN} (set TDFSD_BIN)")
    extra_dir = os.environ.get("T386_DIR", "")
    with tempfile.TemporaryDirectory(prefix="tdos-386-") as tmp:
        prog = build_t386(tmp)
        elf, bin_dir = build_kernel(tmp)
        drive_a = os.path.join(tmp, "driveA")
        populate_remote_a(drive_a, bin_dir, "X64")
        put(drive_a, "T386.386", prog)
        put(drive_a, "BOTH.386", prog)
        with open(os.path.join(drive_a, "VER.X64"), "rb") as f:
            put(drive_a, "BOTH.X64", f.read())
        ret = b"\x31\xc0\xcd\x30"  # xor eax,eax; int 30h
        put(drive_a, "BADMAGIC.386", make_m386(0x100, ret, 0x100, magic=b"M387"))
        put(drive_a, "BADVER.386", make_m386(0x100, ret, 0x100, version=2))
        put(drive_a, "BADHDR.386", make_m386(0x100, ret, 0x100, hdr_size=16))
        put(drive_a, "TOOBIG.386", make_m386(0x100, ret, 0x100, size=0x1F0000))
        put(drive_a, "WRAP.386", make_m386(0xFFFFFF00, ret, 0x100, size=0x200))
        put(drive_a, "MINKB.386", make_m386(0x100, ret, 0x100, min_kb=4096))
        put(drive_a, "SHORT.386", make_m386(0x100, ret * 100, 0x100, size=4000))
        put(drive_a, "EMPTY.386", b"")
        # Fills the program area up to the stack; the code is at its very end
        top = 0x1F0000 - 1
        put(drive_a, "LARGEST.386", make_m386(0x100, (b"\x90" * (top - 0x100 - 4)) + ret, top - 4))

        if extra_dir:
            for name in EXTRA:
                with open(os.path.join(extra_dir, name), "rb") as f:
                    put(drive_a, name, f.read())

        fat32 = create_fat32_image(tmp, "x386")
        tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "x386")
        sess = QemuSession(
            [
                "qemu-system-x86_64", "-no-reboot", *EXTRA_X64, "-m", "128M", "-nographic", "-kernel", elf,
                "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
                "-device", "virtio-net-pci,netdev=n0,mac=52:54:00:00:08:04",
                "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file={fat32}",
                "-device", "virtio-blk-pci,drive=d0",
            ],
            tdfsd_proc,
        )
        try:
            sess.wait_for(PROMPT)
            test_programs(sess)
            check(sess.run_cmd("T386 USER"), "USER")
            check(sess.run_cmd("T386 POINTERS"), "POINTERS")
            print("bad pointers refused PASS")
            for drive in "AB":
                out = check(sess.run_cmd(f"T386 FILES{drive}", timeout=60), f"FILES{drive}")
                print(f"files on {drive}: PASS,", next(ln for ln in out.split("\r\n") if ln.startswith("DPB")))
            test_faults(sess)
            test_attention(sess)
            test_lookup(sess)
            test_damaged(sess)
            test_sessions(sess)
            if extra_dir:
                test_turbodos86(sess, drive_a)
            sess.proc.stdin.write(b"SHUTDOWN\r")
            sess.proc.wait(timeout=10)
        finally:
            sess.close()
        fsck_fat(fat32, "x386", "B: after SHUTDOWN", FAT32_PART_OFF)
    print("ALL .386 TESTS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
