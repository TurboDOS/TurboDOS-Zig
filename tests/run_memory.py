#!/usr/bin/env python3
"""End-to-end tests of program memory in QEMU on RV64, RV32 and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_memory.py [rv64] [rv32] [x64]

A program gets memory when it first touches it, up to `TPAMB`. For each CPU:

1. A machine with 128 MB, and a `TPAMB` far above that (as far as the CPU
   goes): scattered pages, large .bss, system calls into fresh memory, programs
   that use up all memory, one of them beside a second session.
2. A machine with more memory, and one program that uses most of it: 1 GB on
   RV32, 2.5 GB on RV64, 6 GB on x86-64. The computer that runs this needs
   about 10 GB for the three.
"""

import concurrent.futures
import os
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from run_sessions import ROOT, ZIG, QemuSession, make_par, rv32_bios_args, start_tdfsd  # noqa: E402

# modules, kernel, file type, QEMU, largest TPAMB, big machine: QEMU -m, MB to fill
ARCHS = {
    "rv64": ("ARCH_RV64\nPLAT_QEMU_VIRT", "tdos-rv64.elf", "R64", "qemu-system-riscv64", 2044, "2560M", 1900),
    "rv32": ("ARCH_RV32\nPLAT_QEMU_VIRT", "tdos-rv32.elf", "R32", "qemu-system-riscv32", 188, "1G", 150),
    "x64": ("ARCH_X86_64\nPLAT_PC", "tdos-x64.elf", "X64", "qemu-system-x86_64", 65535, "6G", 5000),
}
PROGRAMS = ["MEMTST", "SESSION", "VER", "SHUTDOWN"]
PROMPT = b"0A}"


def build(arch: str, tmp: str) -> str:
    modules, elf, _, _, tpamb, _, _ = ARCHS[arch]
    gen = os.path.join(tmp, "MEM.GEN")
    with open(gen, "w") as f:
        f.write(f"{modules}\nSTDSLAVE\nCONUART\nCKTVIO\n")
    with open(os.path.join(tmp, "MEM.PAR"), "w") as f:
        f.write(make_par("0x80,(0x0101)", tpamb=tpamb))
    out = os.path.join(tmp, "out")
    subprocess.run([ZIG, "build", f"-Dgen={gen}", "-p", out], cwd=ROOT, check=True)
    return os.path.join(out, "bin", elf)


def start(arch: str, tmp: str, elf: str, ram: str) -> QemuSession:
    ext, qemu = ARCHS[arch][2], ARCHS[arch][3]
    drive = os.path.join(tmp, f"drive{ram}")
    os.makedirs(drive)
    for prog in PROGRAMS:
        dst = os.path.join(drive, f"{prog}.{ext}")
        shutil.copy(os.path.join(os.path.dirname(elf), f"{prog}.{ext}"), dst)
        os.setxattr(dst, "user.turbodos.attr", b"\x10")
    with open(os.path.join(drive, "MEMTST.TXT"), "wb") as f:
        f.write(bytes(ord("A") + i % 26 for i in range(128)))
    tdfsd, udp, qemu_udp = start_tdfsd(tmp, drive, f"{arch}{ram}")
    cmd = [qemu, "-m", ram, "-nographic", "-kernel", elf]
    if arch == "x64":
        cmd += ["-no-reboot"]
    else:
        cmd += ["-machine", "virt", "-global", "virtio-mmio.force-legacy=false"]
        if arch == "rv32":
            cmd += rv32_bios_args()
    cmd += [
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", f"{'virtio-net-pci' if arch == 'x64' else 'virtio-net-device'},netdev=n0,mac=52:54:00:00:09:01",
    ]
    return QemuSession(cmd, tdfsd)


def expect(text: str, *parts: str) -> str:
    for part in parts:
        assert part in text, f"{part!r} not in:\n{text}"
    return text


def test_small(arch: str, tmp: str, elf: str) -> None:
    tpamb = ARCHS[arch][4]
    sess = start(arch, tmp, elf, "128M")

    def run(cmd: str, *parts: str, prompt: bytes = PROMPT) -> str:
        return expect(sess.run_cmd(cmd, prompt, timeout=60), *parts)

    try:
        expect(sess.wait_for(PROMPT).decode("latin1"), f"TPAMB={tpamb}", "(12" if arch == "x64" else "(128 MiB)")
        # 1000 pages over the whole area, and no memory for the rest of it.
        run("MEMTST SPARSE", "SPARSE OK UP TO", f"{tpamb - 33} MB FREE")
        run("MEMTST BSS", "BSS OK")
        run("MEMTST CALL", "CALL OK")

        # All of it comes back, whichever way a program ends.
        for _ in range(3):
            run("MEMTST FILL 80", "FILLED 80 MB")
            run("MEMTST FILL 80\\VER", "FILLED 80 MB", "TurboDOS-Zig")
        for _ in range(2):
            run("MEMTST FILL 150", "\r\nNot enough memory\r\n")
            run("MEMTST CALLS", "\r\nNot enough memory\r\n")
            run("MEMTST STACK", "\r\nNot enough memory\r\n")
        run("MEMTST FILL 80", "FILLED 80 MB")

        # A program in session 1 keeps its memory while one in session 2 takes all.
        run("MEMTST HOLD 40", "HOLDING\r\n", prompt=b"HOLDING\r\n")
        sess.proc.stdin.write(b" ")
        expect(sess.wait_for(PROMPT).decode("latin1"), "HELD")
        run("SESSION NEW")
        run("SESSION")
        sess.proc.stdin.write(b"MEMTST HOLD 40\r")
        sess.wait_for(b"HOLDING\r\n")
        sess.proc.stdin.write(b"\x132")  # to session 2
        sess.proc.stdin.write(b"VER 7\r")
        sess.wait_for(b"VER 7")  # after the prompts that the switch shows again
        sess.wait_for(PROMPT)
        run("MEMTST FILL 150", "\r\nNot enough memory\r\n")
        run("MEMTST FILL 40", "FILLED 40 MB")
        sess.proc.stdin.write(b"\x131 ")  # back, and a key for HOLD
        sess.wait_for(b"HELD")
        sess.wait_for(PROMPT)
        run("MEMTST FILL 80", "FILLED 80 MB")
    finally:
        sess.close()


def test_big(arch: str, tmp: str, elf: str) -> None:
    _, _, _, _, _, ram, mb = ARCHS[arch]
    sess = start(arch, tmp, elf, ram)
    try:
        sess.wait_for(PROMPT, timeout=60)
        for _ in range(2):
            begin = time.monotonic()
            expect(sess.run_cmd(f"MEMTST FILL {mb}", PROMPT, timeout=240), f"FILLED {mb} MB")
            print(f"{arch}: {mb} MB used and checked in {time.monotonic() - begin:.1f} s", flush=True)
    finally:
        sess.close()


def run_arch(arch: str) -> list[str]:
    failed = []
    with tempfile.TemporaryDirectory(prefix=f"tdos-memory-{arch}-") as tmp:
        elf = build(arch, tmp)
        for test in (test_small, test_big):
            begin = time.monotonic()
            try:
                test(arch, tmp, elf)
                print(f"{arch} {test.__name__}: PASS ({time.monotonic() - begin:.0f} s)", flush=True)
            except Exception as err:  # noqa: BLE001 - report it and go on with the next test
                print(f"{arch} {test.__name__}: FAIL: {err}", flush=True)
                failed.append(f"{arch} {test.__name__}")
    return failed


def main() -> int:
    archs = [a.lower() for a in sys.argv[1:]] or list(ARCHS)
    for arch in archs:
        if arch not in ARCHS:
            raise SystemExit(f"Unknown architecture {arch!r} (rv64, rv32 or x64)")
    with concurrent.futures.ThreadPoolExecutor() as pool:
        failed = sum(pool.map(run_arch, archs), [])
    print("FAILED: " + ", ".join(failed) if failed else f"ALL MEMORY TESTS PASSED ({', '.join(archs)})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
