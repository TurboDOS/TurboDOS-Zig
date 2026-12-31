#!/usr/bin/env python3
"""Runs the RISC-V acceptance tests of run_qemu.sh on the x86-64 PC kernel.

    tests/run_x64.py [STEP ...]      STEP: boot dspchr link netreq cmdint programs stresrv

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
import socket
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
    "dspchr": ("[6/12]", "-Dtest_dspchr=true", None),
    "link": ("[8/12]", "-Dtest_link=true", os.environ.get("SOAK_SECONDS", "15")),
    "netreq": ("[9/12]", "-Dtest_netreq=true", None),
    "cmdint": ("[10/12]", None, None),
    "programs": ("[11/12]", None, os.environ.get("SPIN_SECONDS", "10")),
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
    for mem, want in (("128", "PVH: RAM=0x100000.."), ("2048", "(2046 MiB)")):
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


def _alloc_free_port(kind):
    with socket.socket(socket.AF_INET, kind) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _wait_for_since(proc, buf, start_idx, needle, timeout_s, label):
    t0 = time.monotonic()
    while time.monotonic() - t0 < timeout_s:
        try:
            chunk = proc.stdout.read(4096)
            if chunk:
                buf.extend(chunk)
        except BlockingIOError:
            pass
        text = buf[start_idx:].decode("utf-8", errors="replace")
        if "*** KERNEL PANIC ***" in text or "[TRAP]" in text:
            raise RuntimeError(f"{label}: kernel panic/trap:\n{text}")
        if needle in text:
            return text
        if proc.poll() is not None:
            raise RuntimeError(f"{label}: QEMU exited prematurely ({proc.returncode}) waiting for {needle!r}:\n{text}")
        time.sleep(0.01)
    text = buf[start_idx:].decode("utf-8", errors="replace")
    raise RuntimeError(f"{label}: timed out waiting for {needle!r}:\n{text}")


def _run_cmd(proc, buf, cmd_str, prompt, timeout_s, label):
    start = len(buf)
    proc.stdin.write(cmd_str.encode("ascii") + b"\r")
    proc.stdin.flush()
    return _wait_for_since(proc, buf, start, prompt, timeout_s, f"{label} ({cmd_str})")


def _start_tdfsd(work_dir, prog_dir, tcp_port, tdfsd_udp):
    sys_dir = os.path.join(work_dir, "sys")
    drv_a = os.path.join(work_dir, "A")
    os.makedirs(sys_dir, exist_ok=True)
    os.makedirs(drv_a, exist_ok=True)
    for fname in os.listdir(prog_dir):
        if fname.endswith(".X64"):
            dst = os.path.join(drv_a, fname)
            shutil.copy2(os.path.join(prog_dir, fname), dst)
            if fname == "USER.X64":
                os.setxattr(dst, "user.turbodos.attr", b"\x10")
    conf_path = os.path.join(work_dir, "tdfsd.conf")
    log_path = os.path.join(work_dir, "tdfsd.log")
    with open(conf_path, "w") as f:
        f.write(
            f"listen = 127.0.0.1:{tcp_port}\n"
            f"node = 0x0101\n"
            f"sysdir = {sys_dir}\n"
            f"drive A = {drv_a}\n"
            f"ether = udp:127.0.0.1:{tdfsd_udp}\n"
            f"mac = 02:00:54:44:46:53\n"
            f"assign = 0x0120-0x01FE\n"
            f"nodefile = {os.path.join(work_dir, 'nodes')}\n"
        )
    log_f = open(log_path, "wb")
    p = subprocess.Popen([TDFSD, "-v", "-c", conf_path], stdout=log_f, stderr=subprocess.STDOUT)
    time.sleep(0.15)
    if p.poll() is not None:
        log_f.close()
        raise RuntimeError(f"private tdfsd exited early ({p.returncode})")
    return p, log_f, drv_a


def stresrv_test(tmp, elf):
    """Step 1.7: STRESRV.X64 (FAULT + ALPHA 42) and par-stamped tdos-x64.elf."""
    work = os.path.join(tmp, "stresrv")
    os.makedirs(work, exist_ok=True)
    bindir = os.path.dirname(elf)
    stresrv_bin = os.path.join(bindir, "STRESRV.X64")
    if not os.path.exists(stresrv_bin):
        raise SystemExit(f"stresrv: missing {stresrv_bin}")

    patched_par = os.path.join(work, "patched.par")
    with open(patched_par, "w") as f:
        f.write(
            "AUTUSR = 0x82\n"
            "COMPAT = 0x80\n"
            "SRHDRV = 0xFF\n"
            "ATNCHR = 0x13\n"
            "DEFDID = (0x0101)\n"
            "NMBCKT = 1\n"
            "CKTAST = (0x0100),(CKTDRA)\n"
            "DSKAST = 0x80,(0x0101)\n"
            "         0x81,(0x0101)\n"
            "PTRAST = 0x80,(0x0101)\n"
            "QUEAST = 0x80,(0x0101)\n"
            "TPAMB = 12\n"
        )
    bad_key_par = os.path.join(work, "bad_key.par")
    with open(bad_key_par, "w") as f:
        f.write("BOGUS_PAR_KEY = 1\nTPAMB = 12\n")
    bad_tpamb_par = os.path.join(work, "bad_tpamb.par")
    with open(bad_tpamb_par, "w") as f:
        f.write("CKTAST = (0x0100),(CKTDRA)\nTPAMB = 65536\n")

    for bad_par, expected_err in ((bad_key_par, "UnknownParKey"), (bad_tpamb_par, "InvalidTpamb")):
        r = subprocess.run([ZIG, "build", "par", "--", elf, bad_par, "-o", os.path.join(work, "bad.elf")],
                           cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if r.returncode == 0 or expected_err.lower() not in r.stdout.lower():
            raise SystemExit(f"par negative check failed for {bad_par} (rc={r.returncode}):\n{r.stdout}")

    patched_elf = os.path.join(work, "tdos-x64-patched.elf")
    subprocess.run([ZIG, "build", "par", "--", elf, patched_par, "-o", patched_elf], cwd=ROOT, check=True)

    # Part A: STRESRV.X64 FAULT + STRESRV.X64 ALPHA 42 on normal tdos-x64.elf
    tcp_port = _alloc_free_port(socket.SOCK_STREAM)
    tdfsd_udp = _alloc_free_port(socket.SOCK_DGRAM)
    qemu_udp = _alloc_free_port(socket.SOCK_DGRAM)
    while qemu_udp == tdfsd_udp:
        qemu_udp = _alloc_free_port(socket.SOCK_DGRAM)

    tdfsd_proc, tdfsd_log, drv_a = _start_tdfsd(os.path.join(work, "normal"), bindir, tcp_port, tdfsd_udp)
    qemu_proc = None
    try:
        cmd = [
            *QEMU, "-m", "128", "-nographic", "-kernel", elf,
            "-netdev", f"dgram,id=n0,local.type=inet,local.host=127.0.0.1,local.port={qemu_udp},remote.type=inet,remote.host=127.0.0.1,remote.port={tdfsd_udp}",
            "-device", "virtio-net-pci,netdev=n0,mac=52:54:00:00:04:0D",
        ]
        qemu_proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        os.set_blocking(qemu_proc.stdout.fileno(), False)
        buf = bytearray()

        _wait_for_since(qemu_proc, buf, 0, "0A}", 15.0, "X64-STRESRV")

        out = _run_cmd(qemu_proc, buf, "STRESRV FAULT", "0A}", 15.0, "X64-STRESRV")
        assert "STRESRV_FAULT_START" in out, f"X64 STRESRV FAULT did not start:\n{out}"
        assert "STRESRV_FAIL" not in out, f"X64 STRESRV FAULT did not trap:\n{out}"
        assert "vector=0x" in out and "rip=0x" in out and "cr2=0x0" in out, f"X64 STRESRV FAULT missing fault details:\n{out}"

        out = _run_cmd(qemu_proc, buf, "STRESRV ALPHA 42", "0A}", 25.0, "X64-STRESRV")
        assert "STRESRV_FAIL" not in out, f"X64 STRESRV ALPHA 42 failed:\n{out}"
        for marker in (
            "STRESRV [1/5] args PASS",
            "STRESRV [2/5] stdio/dir PASS",
            "STRESRV [3/5] malloc/calloc/realloc/free PASS",
            "STRESRV [4/5] setjmp/longjmp",
            "STRESRV [5/5] T-41 FATDIR PASS",
            "STRESRV_PASS",
        ):
            assert marker in out, f"X64 missing {marker!r}:\n{out}"
        assert not os.path.exists(os.path.join(drv_a, "ST1.DAT")), "X64 ST1.DAT not deleted"
        assert not os.path.exists(os.path.join(drv_a, "STDIR")), "X64 STDIR not deleted"

        qemu_proc.stdin.write(b"SHUTDOWN\r")
        qemu_proc.stdin.flush()
        os.set_blocking(qemu_proc.stdout.fileno(), True)
        rest, _ = qemu_proc.communicate(timeout=5.0)
        if rest:
            buf.extend(rest)
        if qemu_proc.returncode != 0:
            raise RuntimeError(f"X64-STRESRV: QEMU exited with {qemu_proc.returncode}")
    finally:
        if qemu_proc is not None and qemu_proc.poll() is None:
            qemu_proc.kill()
            qemu_proc.wait(timeout=2)
        if tdfsd_proc.poll() is None:
            tdfsd_proc.terminate()
            tdfsd_proc.wait(timeout=3.0)
        if not tdfsd_log.closed:
            tdfsd_log.close()

    # Part B: Boot par-stamped tdos-x64-patched.elf and verify TPAMB=12, AUTUSR=0x82, 2A}, STRESRV_PASS
    tcp_port = _alloc_free_port(socket.SOCK_STREAM)
    tdfsd_udp = _alloc_free_port(socket.SOCK_DGRAM)
    qemu_udp = _alloc_free_port(socket.SOCK_DGRAM)
    while qemu_udp == tdfsd_udp:
        qemu_udp = _alloc_free_port(socket.SOCK_DGRAM)

    tdfsd_proc, tdfsd_log, _ = _start_tdfsd(os.path.join(work, "par"), bindir, tcp_port, tdfsd_udp)
    qemu_proc = None
    try:
        cmd = [
            *QEMU, "-m", "128", "-nographic", "-kernel", patched_elf,
            "-netdev", f"dgram,id=n0,local.type=inet,local.host=127.0.0.1,local.port={qemu_udp},remote.type=inet,remote.host=127.0.0.1,remote.port={tdfsd_udp}",
            "-device", "virtio-net-pci,netdev=n0,mac=52:54:00:00:04:0E",
        ]
        qemu_proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        os.set_blocking(qemu_proc.stdout.fileno(), False)
        buf = bytearray()

        boot_text = _wait_for_since(qemu_proc, buf, 0, "2A}", 15.0, "X64-PAR")
        expected_par_line = ".tdos_par: magic=TDPR ver=1 DEFDID=0x0101 TPAMB=12 NMBCKT=1 CKTAST[0]=(0x0100, cktvio) AUTUSR=0x82"
        assert expected_par_line in boot_text, f"X64-PAR missing stamped .tdos_par sign-on:\n{boot_text}"

        user_out = _run_cmd(qemu_proc, buf, "USER", "2A}", 8.0, "X64-PAR")
        assert "Current user: 2" in user_out, f"X64-PAR unexpected USER output:\n{user_out}"
        _run_cmd(qemu_proc, buf, "USER 0", "0A}", 8.0, "X64-PAR")

        out = _run_cmd(qemu_proc, buf, "STRESRV ALPHA 42", "0A}", 25.0, "X64-PAR")
        assert "STRESRV_PASS" in out and "STRESRV_FAIL" not in out, f"X64-PAR STRESRV failed:\n{out}"

        qemu_proc.stdin.write(b"SHUTDOWN\r")
        qemu_proc.stdin.flush()
        os.set_blocking(qemu_proc.stdout.fileno(), True)
        rest, _ = qemu_proc.communicate(timeout=5.0)
        if rest:
            buf.extend(rest)
        if qemu_proc.returncode != 0:
            raise RuntimeError(f"X64-PAR: QEMU exited with {qemu_proc.returncode}")
    finally:
        if qemu_proc is not None and qemu_proc.poll() is None:
            qemu_proc.kill()
            qemu_proc.wait(timeout=2)
        if tdfsd_proc.poll() is None:
            tdfsd_proc.terminate()
            tdfsd_proc.wait(timeout=3.0)
        if not tdfsd_log.closed:
            tdfsd_log.close()

    return (
        "  [X64] STRESRV.X64 FAULT recovery PASS\n"
        "  [X64] STRESRV.X64 ALPHA 42 PASS\n"
        "  [X64-PAR] stamped ELF (TPAMB=12, AUTUSR=0x82 -> 2A}, STRESRV_PASS) PASS"
    )


def run_step(step, tmp, kernels):
    if step == "boot":
        return boot_test(kernels[None])
    if step in ("stresrv", "step17"):
        return stresrv_test(tmp, kernels[None])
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
    steps = sys.argv[1:] or ["boot", *STEPS, "stresrv"]
    for s in steps:
        if s not in ("boot", "stresrv", "step17") and s not in STEPS:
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
