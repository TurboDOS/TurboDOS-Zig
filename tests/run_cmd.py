#!/usr/bin/env python3
"""End-to-end QEMU test of 16-bit `.CMD` programs through `EMU86`.

    EMU86_DIR=DIR tests/run_cmd.py [x64|rv64|rv32 ...]

EMU86_DIR has EMU86.X64, EMU86.R64 and EMU86.R32, built in the repository
emu2-cpm86-TurboDOS (emu86/README.md). The test assembles
tests/prog86/t86.asm (needs nasm) and runs it against a private tdfsd (A:) and
a local FAT32 disk (B:): loader, base page, files, memory, the ways to end,
^S ^C on a spinning program, damaged files, finding programs, two sessions.

CMD_DIR=DIR also runs programs of TurboDOS 86: TASM.CMD, TLINK.CMD and
SHOW.CMD, on DIR.A (pcsmp/DIR.A of TurboDOS86). DIR.O and DIR.CMD in the same
directory are what they have to make, for instance built with emu2:
TASM DIR.A, and TLINK DIR.CMD -D with the line "DIR" in DIR.GEN.
"""

import os
import re
import struct
import subprocess
import sys
import tempfile

from run_sessions import (
    EXTRA_X64, FAT32_PART_OFF, ROOT, TDFSD_BIN, ZIG, QemuSession, create_fat32_image, fsck_fat,
    make_par, populate_remote_a, pty_wait, rv32_bios_args, spawn_session, start_tdfsd,
)

PROMPT = b"0A}"
RISCV = ["-machine", "virt", "-global", "virtio-mmio.force-legacy=false"]
# modules, kernel, file type, QEMU, its options, device suffix, TPA in MB
ARCHS = {
    "x64": ("ARCH_X86_64 PLAT_PC LOD386", "tdos-x64.elf", "X64", "x86_64", ["-no-reboot", *EXTRA_X64], "pci", 16),
    "rv64": ("ARCH_RV64 PLAT_QEMU_VIRT", "tdos-rv64.elf", "R64", "riscv64", RISCV, "device", 16),
    "rv32": ("ARCH_RV32 PLAT_QEMU_VIRT", "tdos-rv32.elf", "R32", "riscv32", [*RISCV, *rv32_bios_args()], "device", 8),
}


def make_cmd(*groups: tuple[int, bytes, int, int]) -> bytes:
    """A .CMD file of groups: type, contents, minimum and maximum in paragraphs."""
    head, body = b"", b""
    for gtype, data, gmin, gmax in groups:
        data += bytes(-len(data) % 16)
        head += struct.pack("<BHHHH", gtype, len(data) // 16, 0, gmin, gmax)
        body += data
    return head.ljust(128, b"\0") + body


def short_cmd() -> bytes:
    """A .CMD file that is shorter than its header says, as WordStar's WS.CMD."""
    # MOV DX,110h; MOV CL,9; INT E0h; MOV CL,0; INT E0h
    code = bytes(0x100) + bytes.fromhex("BA1001B109CDE0B100CDE0").ljust(16, b"\0") + b"SHORT FILE RUNS$"
    return struct.pack("<BHHHH", 1, 0x9FB, 0, 0xC6F, 0xFFF).ljust(128, b"\0") + code.ljust(384, b"\0")


def build_t86(tmp: str) -> bytes:
    path = os.path.join(tmp, "t86.bin")
    subprocess.run(["nasm", "-f", "bin", "-o", path, os.path.join(ROOT, "tests", "prog86", "t86.asm")], check=True)
    with open(path, "rb") as f:
        image = f.read()
    size = struct.unpack_from("<H", image, 2)[0]
    return make_cmd((1, image[: size * 16], size, 0), (2, image[size * 16 :], 0x400, 0x400))


def build_kernel(tmp: str, modules: str, elf: str, tpamb: int) -> tuple[str, str]:
    gen, par, prefix = (os.path.join(tmp, n) for n in ("CMD.GEN", "CMD.PAR", "out"))
    with open(gen, "w") as f:
        f.write(f"{modules} STDSLAVE CONUART CKTVIO DISK_VIRTIO VFS_FAT32 EMU86 CONRDR\n")
    with open(par, "w") as f:
        f.write(make_par("0x80,(0x0101), 0x00,(0x0000)", tpamb=tpamb))
    subprocess.run([ZIG, "build", f"-Dgen={gen}", "-p", prefix], cwd=ROOT, check=True)
    return os.path.join(prefix, "bin", elf), os.path.join(prefix, "bin")


def put(drive_a: str, name: str, data: bytes) -> None:
    path = os.path.join(drive_a, name)
    with open(path, "wb") as f:
        f.write(data)
    os.setxattr(path, "user.turbodos.attr", b"\x10")  # Global


def check(out: str, name: str) -> str:
    assert "FAIL" not in out and "T86 DONE" in out, f"T86 {name} failed:\n{out}"
    return out


def test_programs(sess: QemuSession) -> None:
    out = check(sess.run_cmd("T86 basic b:mixed.txt", timeout=40), "BASIC")
    assert "TAIL[ BASIC B:MIXED.TXT]" in out, f"command tail wrong:\n{out}"
    check(sess.run_cmd("T86 MEMORY"), "MEMORY")
    for drive in "AB":
        check(sess.run_cmd(f"T86 FILES {drive}:T86.TMP"), f"FILES {drive}")
    # Such a program has room for 125 characters after its name, and nothing is cut off.
    check(sess.run_cmd("T86 USER ".ljust(3 + 1 + 125, "x")), "USER")
    out = sess.run_cmd("T86 USER ".ljust(3 + 1 + 126, "x") + "\\VER")
    assert "Command line too long for this program" in out and "DONE" not in out and "TurboDOS-Zig" not in out, out
    print("base page, functions, memory, files on A: and B: PASS")


def test_redirection(sess: QemuSession, drive_a: str) -> None:
    shown = check(sess.run_cmd("T86 USER"), "USER")
    out = sess.run_cmd("T86 USER > T86.LST")
    assert "USER AND" not in out, out
    with open(os.path.join(drive_a, "T86.LST"), "rb") as f:
        text = f.read().decode()
    assert "USER AND DRIVE 0000" in text and text in shown, (shown, text)
    os.unlink(os.path.join(drive_a, "T86.LST"))
    out = sess.run_cmd("T86 USER | more")
    assert text in out, out
    print("redirection PASS")


def test_ends(sess: QemuSession) -> None:
    out = sess.run_cmd("T86 DIVIDE\\VER")
    assert "divide error" in out and "TurboDOS-Zig" not in out, f"DIVIDE:\n{out}"
    out = sess.run_cmd("T86 VIDEO")
    assert "needs interrupt 10" in out, f"VIDEO:\n{out}"
    out = check(sess.run_cmd("T86 DRIVE\\T86 USER"), "DRIVE")
    assert "USER AND DRIVE 0000" in out, f"drive or user not restored:\n{out}"
    out = check(sess.run_cmd("T86 CHAIN", expect_prompt=b"B}"), "CHAIN")
    assert "USER AND DRIVE 0501" in out, f"chain:\n{out}"
    sess.run_cmd("0:", expect_prompt=b"\nB}")
    sess.run_cmd("A:")
    sess.proc.stdin.write(b"T86 SPIN\r")
    sess.wait_for(b"SPINNING")
    sess.proc.stdin.write(b"\x13")
    sess.proc.stdin.write(b"\x03")
    sess.wait_for(PROMPT)
    out = check(sess.run_cmd("T86 USER"), "USER")
    assert "USER AND DRIVE 0000" in out, out
    print("errors, chaining, drive and user, abort PASS")


def test_lookup(sess: QemuSession, ext: str) -> None:
    out = sess.run_cmd("BOTH USER")
    assert "TurboDOS-Zig" in out and "DONE" not in out, f"BOTH should run BOTH.{ext}:\n{out}"
    check(sess.run_cmd("BOTH.CMD USER"), "USER")
    check(sess.run_cmd("EMU86 T86 USER"), "USER")
    out = sess.run_cmd("EMU86")
    assert "Usage" in out, out
    out = sess.run_cmd("EMU86 NOSUCH")
    assert "not found" in out, out
    # Everything from the search drive, while the current one is B:/SUB1
    sess.run_cmd("B:", expect_prompt=b"\nB}")
    sess.run_cmd("COPY A:T86.CMD B:LOCAL.CMD ;N", expect_prompt=b"\nB}")
    check(sess.run_cmd("LOCAL USER", expect_prompt=b"\nB}"), "USER")
    sess.run_cmd("CD /SUB1", expect_prompt=b"\nB/SUB1}")
    check(sess.run_cmd("T86 USER", expect_prompt=b"\nB/SUB1}"), "USER")
    sess.run_cmd("CD /", expect_prompt=b"\nB}")
    sess.run_cmd("DELETE LOCAL.CMD ;N", expect_prompt=b"\nB}")
    # A program in the root directory, while the search drive is in another one
    sess.run_cmd("CD A:/SUB", expect_prompt=b"\nB}")
    out = check(sess.run_cmd("T86 USER", expect_prompt=b"\nB}"), "USER")
    sess.run_cmd("A:", expect_prompt=b"\n0A/SUB}")
    sess.run_cmd("CD /", expect_prompt=PROMPT)
    sess.run_cmd("RENAME EMU86.* EMU87.* ;N")
    out = sess.run_cmd("T86 USER")
    assert f"EMU86.{ext} not found" in out, out
    sess.run_cmd("RENAME EMU87.* EMU86.* ;N")
    check(sess.run_cmd("T86 USER"), "USER")
    print("finding programs PASS")


def test_damaged(sess: QemuSession) -> None:
    out = sess.run_cmd("SHORT")
    assert "SHORT FILE RUNS" in out, f"SHORT.CMD didn't run:\n{out}"
    # It doesn't end its line, VER does: the prompt is at the start of the next one.
    assert out.endswith("SHORT FILE RUNS\r\n0A}"), f"prompt after an open line: {out!r}"
    out = sess.run_cmd("VER")
    assert out.endswith("\r\n0A}") and not out.endswith("\r\n\r\n0A}"), f"prompt after VER: {out!r}"
    for name in ("EMPTY", "HEADER", "TOOBIG", "NOCODE", "ONES"):
        out = sess.run_cmd(name)
        assert "Program load unsuccessful" in out, f"{name}.CMD was not refused:\n{out}"
    out = sess.run_cmd("RANDOM", timeout=15)  # no code in it: any message will do
    assert "fault" not in out, f"RANDOM.CMD got out of EMU86:\n{out}"
    check(sess.run_cmd("T86 USER"), "USER")
    print("damaged files PASS")


def test_sessions(sess: QemuSession) -> None:
    sid = spawn_session(sess, "cmd")
    sess.run_cmd(f"SESTST PTY {sid} T86 HOLD 1")
    check(sess.run_cmd("T86 HOLD 2", timeout=60), "HOLD")
    out = pty_wait(sess, sid, "T86 DONE", "two .CMD programs", max_rounds=60)
    assert "FAIL" not in out, out
    sess.run_cmd(f"SESTST PTY {sid} T86 SPIN")
    pty_wait(sess, sid, "SPINNING", "spin")
    out = sess.run_cmd(f"SESSION END {sid}")
    assert f"Session {sid} ended" in out, out
    check(sess.run_cmd("T86 USER"), "USER")
    print("two sessions PASS")


def test_turbodos86(sess: QemuSession, drive_a: str, cmd_dir: str) -> None:
    out = sess.run_cmd("TASM DIR.A", timeout=60)
    assert "No errors" in out, out
    out = sess.run_cmd("TLINK DIR.CMD -D", timeout=30)
    for name in ("DIR.O", "DIR.CMD"):
        with open(os.path.join(cmd_dir, name), "rb") as f, open(os.path.join(drive_a, name), "rb") as g:
            assert f.read() == g.read(), f"{name} differs:\n{out}"
    out = sess.run_cmd("SHOW A:DIR.O")
    assert re.search(r"0A:DIR +\.O", out), out
    print("TASM and TLINK of TurboDOS 86: output identical")


def run(arch: str, emu86_dir: str, cmd_dir: str) -> None:
    modules, elf_name, ext, qemu, options, dev, tpamb = ARCHS[arch]
    with tempfile.TemporaryDirectory(prefix="tdos-cmd-") as tmp:
        prog = build_t86(tmp)
        elf, bin_dir = build_kernel(tmp, modules, elf_name, tpamb)
        drive_a = os.path.join(tmp, "driveA")
        populate_remote_a(drive_a, bin_dir, ext)
        os.mkdir(os.path.join(drive_a, "SUB"))
        with open(os.path.join(emu86_dir, f"EMU86.{ext}"), "rb") as f:
            put(drive_a, f"EMU86.{ext}", f.read())
        put(drive_a, "T86.CMD", prog)
        with open(os.path.join(bin_dir, f"MORE.{ext}"), "rb") as f:
            put(drive_a, f"MORE.{ext}", f.read())
        put(drive_a, "BOTH.CMD", prog)
        with open(os.path.join(drive_a, f"VER.{ext}"), "rb") as f:
            put(drive_a, f"BOTH.{ext}", f.read())
        put(drive_a, "EMPTY.CMD", b"")
        put(drive_a, "SHORT.CMD", short_cmd())
        put(drive_a, "HEADER.CMD", prog[:128])
        put(drive_a, "TOOBIG.CMD", make_cmd((1, b"\xcb", 0xF000, 0)))
        put(drive_a, "NOCODE.CMD", make_cmd((2, b"\xcb", 1, 0)))
        put(drive_a, "ONES.CMD", b"\xff" * 4096)
        put(drive_a, "RANDOM.CMD", make_cmd((1, bytes(i * 7 & 0xFF for i in range(4096)), 256, 0)))
        if cmd_dir:
            for name in ("TASM.CMD", "TLINK.CMD", "SHOW.CMD", "DIR.A"):
                with open(os.path.join(cmd_dir, name), "rb") as f:
                    put(drive_a, name, f.read())
            put(drive_a, "DIR.GEN", b"DIR\r\n")

        fat32 = create_fat32_image(tmp, arch)
        tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, arch)
        sess = QemuSession(
            [
                f"qemu-system-{qemu}", *options, "-m", "128M", "-nographic", "-kernel", elf,
                "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
                "-device", f"virtio-net-{dev},netdev=n0,mac=52:54:00:00:08:05",
                "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file={fat32}",
                "-device", f"virtio-blk-{dev},drive=d0",
            ],
            tdfsd_proc,
        )
        try:
            sess.wait_for(PROMPT)
            test_programs(sess)
            test_redirection(sess, drive_a)
            test_ends(sess)
            test_lookup(sess, ext)
            test_damaged(sess)
            test_sessions(sess)
            if cmd_dir:
                test_turbodos86(sess, drive_a, cmd_dir)
            sess.proc.stdin.write(b"SHUTDOWN\r")
            sess.proc.wait(timeout=10)
        finally:
            sess.close()
        fsck_fat(fat32, arch, "B: after SHUTDOWN", FAT32_PART_OFF)
    print(f"{arch}: ALL .CMD TESTS PASSED")


def main() -> int:
    emu86_dir = os.environ.get("EMU86_DIR", "")
    if not emu86_dir:
        raise RuntimeError("set EMU86_DIR to the directory with EMU86.X64, .R64 and .R32")
    if not os.path.exists(TDFSD_BIN):
        raise RuntimeError(f"tdfsd binary not found at {TDFSD_BIN} (set TDFSD_BIN)")
    for arch in sys.argv[1:] or list(ARCHS):
        run(arch, emu86_dir, os.environ.get("CMD_DIR", ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
