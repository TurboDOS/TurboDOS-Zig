#!/usr/bin/env python3
"""Runs the RISC-V acceptance tests of run_qemu.sh on the x86-64 PC kernel.

    tests/run_x64.py [STEP ...]      STEP: boot dspchr link netreq cmdint programs

The test programs are taken from run_qemu.sh as they are, so both CPUs have to
pass the same checks. Only the QEMU command, the kernel file, the program
extension and the register names in a fault message are replaced.
Environment: TDFSD_BIN, SOAK_SECONDS, SPIN_SECONDS as for run_qemu.sh, and
QEMU_X64_ARGS for more QEMU options (such as "-machine q35 -cpu max").
"""
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ZIG = os.path.join(ROOT, ".tools", "zig")
GEN = "sys/X64SLV.GEN"
TDFSD = os.environ.get("TDFSD_BIN", os.path.join(ROOT, "..", "tdfsd", "tdfsd"))
EXTRA = shlex.split(os.environ.get("QEMU_X64_ARGS", ""))
QEMU = ["qemu-system-x86_64", "-no-reboot", *EXTRA]

# step: (heredoc number in run_qemu.sh, build option, arguments after TMP TDFSD)
STEPS = {
    "dspchr": ("[6/11]", "-Dtest_dspchr=true", None),
    "link": ("[8/11]", "-Dtest_link=true", os.environ.get("SOAK_SECONDS", "15")),
    "netreq": ("[9/11]", "-Dtest_netreq=true", None),
    "cmdint": ("[10/11]", None, None),
    "programs": ("[11/11]", None, os.environ.get("SPIN_SECONDS", "10")),
}


def build(prefix, option):
    cmd = [ZIG, "build", f"-Dgen={GEN}", "-p", prefix] + ([option] if option else [])
    subprocess.run(cmd, cwd=ROOT, check=True)
    return os.path.join(prefix, "bin", "tdos-x64.elf")


def port_test(marker):
    """The Python program of one stage of run_qemu.sh, changed for the PC."""
    with open(os.path.join(ROOT, "tests", "run_qemu.sh")) as f:
        sh = f.read()
    part = sh[sh.index(f'echo "=== {marker}'):]
    src = re.search(r"<<'PYEOF'\n(.*?)\nPYEOF\n", part, re.S).group(1)

    def replace(pattern, new, flags=0):
        nonlocal src
        src, n = re.subn(pattern, lambda _: new, src, flags=flags)
        if n == 0:
            raise SystemExit(f"run_x64.py: {pattern!r} not found in stage {marker}; run_qemu.sh has changed")

    replace(r'^    \("RV32[^\n]*\n', "", re.M)
    if '["qemu-system-riscv64", "-machine", "virt",' in src:
        replace(r'"qemu-system-riscv64", "-machine", "virt",', ", ".join(map(repr, QEMU)) + ",")
    else:
        replace(r'"qemu-system-riscv64"', repr(QEMU[0]))
        replace(r'"-machine", "virt",', ", ".join(map(repr, QEMU[1:])) + ",")
        replace(r'\s*"-global", "virtio-mmio.force-legacy=false",', "")
        replace(r"virtio-net-device,", "virtio-net-pci,")
    src = src.replace('"RV64"', '"X64"').replace('"R64"', '"X64"')
    src = src.replace("scause=0x", "vector=0x").replace("sepc=0x", "rip=0x").replace("stval=0x", "cr2=0x")
    return src


def boot_test(elf):
    """Step 1.1: sign-on, 50 Hz clock, interrupt-driven console, shutdown."""
    paste = "EchoTest-X64!" + "".join(f"P{i:03d}-ABCD\n" for i in range(100))
    for mem, want in (("128", "PVH: RAM=0x100000.."), ("2048", "(1023 MiB)")):
        p = subprocess.Popen([*QEMU, "-m", mem, "-nographic", "-nic", "none", "-kernel", elf],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        out = b""
        os.set_blocking(p.stdout.fileno(), False)

        def read_until(text, limit):
            nonlocal out
            end = time.monotonic() + limit
            while text.encode() not in out:
                ended = p.poll() is not None  # before the read: it may have written more
                out += p.stdout.read() or b""
                if text.encode() in out:
                    break
                if time.monotonic() > end or ended:
                    raise SystemExit(f"boot, {mem} MB: no {text!r} in:\n{out.decode(errors='replace')}")
                time.sleep(0.01)

        try:
            read_until("Console IRQ echo ready", 15)
            for text in ("TurboDOS-Zig 0.1 (X64, ext=.X64, platform=pc)", want, "Timer 50Hz OK: 0 -> 10 ticks"):
                read_until(text, 0.1)
            p.stdin.write(paste.encode())
            p.stdin.flush()
            read_until(paste, 5)
            p.stdin.write(b"\x04")
            p.stdin.flush()
            read_until("shutting down", 5)
            if p.wait(timeout=5) != 0:
                raise SystemExit(f"boot: QEMU exit code {p.returncode}")
        finally:
            if p.poll() is None:
                p.kill()
    return "X64 Step 1.1 PASS (128 MB and 2 GB)"


def run_step(step, tmp, kernels):
    if step == "boot":
        return boot_test(kernels[None])
    marker, option, last = STEPS[step]
    elf = kernels[option]
    work = os.path.join(tmp, step)
    os.makedirs(os.path.join(work, "progs_rv64"))
    bindir = os.path.dirname(elf)
    for name in os.listdir(bindir):
        if name.endswith(".X64"):
            shutil.copy2(os.path.join(bindir, name), os.path.join(work, "progs_rv64"))
    prog = os.path.join(work, "test.py")
    with open(prog, "w") as f:
        f.write(port_test(marker))
    args = [elf, "-"] if step == "dspchr" else [work, TDFSD, elf, "-"]
    r = subprocess.run([sys.executable, prog, *args] + ([last] if last else []),
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if r.returncode != 0:
        raise SystemExit(f"{step} FAILED:\n{r.stdout[-6000:]}")
    return r.stdout.rstrip()


def main():
    steps = sys.argv[1:] or ["boot", *STEPS]
    for s in steps:
        if s != "boot" and s not in STEPS:
            raise SystemExit(__doc__)
    if not os.access(TDFSD, os.X_OK):
        raise SystemExit(f"no tdfsd at {TDFSD}: set TDFSD_BIN")
    failed = False
    with tempfile.TemporaryDirectory(prefix="tdos-x64-") as tmp:
        options = {STEPS[s][1] if s in STEPS else None for s in steps}
        kernels = {o: build(os.path.join(tmp, f"k{i}"), o) for i, o in enumerate(options)}
        with ThreadPoolExecutor(max_workers=3) as pool:
            for step, fut in [(s, pool.submit(run_step, s, tmp, kernels)) for s in steps]:
                try:
                    print(f"=== {step}\n{fut.result()}", flush=True)
                except (SystemExit, Exception) as e:  # report every step
                    failed = True
                    print(f"=== {step}\n{e}", flush=True)
    if failed:
        raise SystemExit("x86-64: some checks FAILED")
    print("=== x86-64: all checks passed")


if __name__ == "__main__":
    main()
