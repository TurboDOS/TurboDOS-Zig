#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ZIG="${ROOT}/.tools/zig"

if [[ ! -x "${ZIG}" ]]; then
    echo "ERROR: Zig 0.17.1 not found at ${ZIG}; run ./fetch-zig.sh first." >&2
    exit 1
fi

TMP_DIR="$(mktemp -d /tmp/tdos-zig-test.XXXXXX)"
cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

echo "=== [1/8] Running host unit tests (sysgen_par, memmgr & link_v3) ==="
(cd "${ROOT}" && "${ZIG}" build test)

echo "=== [2/8] Running negative .GEN / .PAR build checks ==="
cat > "${TMP_DIR}/BAD_KEY.GEN" <<'EOF'
ARCH_RV64
PLAT_QEMU_VIRT
STDSLAVE
CONUART
CKTVIO
EOF
cat > "${TMP_DIR}/BAD_KEY.PAR" <<'EOF'
UNKNOWN_KEY = 0x42
TPAMB = 16
EOF

if (cd "${ROOT}" && "${ZIG}" build -Dgen="${TMP_DIR}/BAD_KEY.GEN" >"${TMP_DIR}/bad_key.log" 2>&1); then
    echo "ERROR: Expected build to fail on unknown .PAR key, but it succeeded!" >&2
    exit 1
fi
grep -qi "UnknownParKey" "${TMP_DIR}/bad_key.log" || {
    echo "ERROR: Unexpected error output for unknown .PAR key:" >&2
    cat "${TMP_DIR}/bad_key.log" >&2
    exit 1
}
echo "Negative test PASS: unknown .PAR key rejected."

cat > "${TMP_DIR}/BAD_TPA.GEN" <<'EOF'
ARCH_RV64
PLAT_QEMU_VIRT
STDSLAVE
CONUART
CKTVIO
EOF
cat > "${TMP_DIR}/BAD_TPA.PAR" <<'EOF'
TPAMB = 189
EOF
if (cd "${ROOT}" && "${ZIG}" build -Dgen="${TMP_DIR}/BAD_TPA.GEN" >"${TMP_DIR}/bad_tpa.log" 2>&1); then
    echo "ERROR: Expected build to fail on TPAMB = 189, but it succeeded!" >&2
    exit 1
fi
grep -qi "InvalidTpamb" "${TMP_DIR}/bad_tpa.log" || {
    echo "ERROR: Unexpected error output for TPAMB > 188:" >&2
    cat "${TMP_DIR}/bad_tpa.log" >&2
    exit 1
}
echo "Negative test PASS: TPAMB > 188 rejected."

cat > "${TMP_DIR}/UNBUILT_MOD.GEN" <<'EOF'
ARCH_RV64
PLAT_QEMU_VIRT
STDSLAVE
CONUART
CKTVIO
NETSVC
EOF
cat > "${TMP_DIR}/UNBUILT_MOD.PAR" <<'EOF'
TPAMB = 16
EOF
if (cd "${ROOT}" && "${ZIG}" build -Dgen="${TMP_DIR}/UNBUILT_MOD.GEN" >"${TMP_DIR}/unbuilt.log" 2>&1); then
    echo "ERROR: Expected build to fail on unbuilt module NETSVC, but it succeeded!" >&2
    exit 1
fi
grep -qi "planned but not built" "${TMP_DIR}/unbuilt.log" || {
    echo "ERROR: Unexpected error output for unbuilt module NETSVC:" >&2
    cat "${TMP_DIR}/unbuilt.log" >&2
    exit 1
}
echo "Negative test PASS: planned-but-unbuilt .GEN module rejected."

echo "=== [3/8] Building normal RV64 and RV32 kernels & verifying .tdos_par / sizes ==="
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV64SLV.GEN)
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV32SLV.GEN)

RV64_ELF="${ROOT}/zig-out/bin/tdos-rv64.elf"
RV32_ELF="${ROOT}/zig-out/bin/tdos-rv32.elf"

readelf -S "${RV64_ELF}" | grep -q "\.tdos_par" || { echo "ERROR: .tdos_par missing in RV64 ELF" >&2; exit 1; }
readelf -S "${RV32_ELF}" | grep -q "\.tdos_par" || { echo "ERROR: .tdos_par missing in RV32 ELF" >&2; exit 1; }
ls -l "${RV64_ELF}" "${RV32_ELF}"
size "${RV64_ELF}" "${RV32_ELF}"

echo "=== [4/8] Running Step 1.1 QEMU boot + UART IRQ echo test (RV64 & RV32) ==="
python3 - "${RV64_ELF}" "${RV32_ELF}" <<'PYEOF'
import os
import subprocess
import sys
import time

rv64_elf, rv32_elf = sys.argv[1], sys.argv[2]

rv32_bios_args = []
if not os.path.exists("/usr/share/qemu/opensbi-riscv32-generic-fw_dynamic.bin"):
    deb_fw = "/usr/lib/riscv32-linux-gnu/opensbi/generic/fw_dynamic.bin"
    if os.path.exists(deb_fw):
        rv32_bios_args = ["-bios", deb_fw]

paste_payload = "".join(f"P{i:03d}-ABCD\n" for i in range(100)).encode("ascii")  # 1,000 bytes

cases = [
    (
        "RV64",
        ["qemu-system-riscv64", "-machine", "virt", "-m", "128", "-nographic", "-kernel", rv64_elf],
        [
            "TurboDOS-Zig 0.1 (RV64, ext=.R64, platform=qemu-riscv-virt)",
            "DTB: RAM=0x80000000..0x88000000 (128 MiB)",
            "UART=0x10000000, TB=10000000 Hz",
            ".tdos_par: magic=TDPR ver=1 DEFDID=0x0101 TPAMB=16 NMBCKT=1 CKTAST[0]=(0x0100, cktvio) AUTUSR=0x80",
            "Timer 50Hz OK: 0 -> 10 ticks",
            "Console IRQ echo ready",
            "EchoTest-RV64!",
            "Ctrl-D received, shutting down.",
        ],
        b"EchoTest-RV64!" + paste_payload,
    ),
    (
        "RV32",
        ["qemu-system-riscv32", "-machine", "virt", "-m", "128", "-nographic", *rv32_bios_args, "-kernel", rv32_elf],
        [
            "TurboDOS-Zig 0.1 (RV32, ext=.R32, platform=qemu-riscv-virt)",
            "DTB: RAM=0x80000000..0x88000000 (128 MiB)",
            "UART=0x10000000, TB=10000000 Hz",
            ".tdos_par: magic=TDPR ver=1 DEFDID=0x0101 TPAMB=8 NMBCKT=1 CKTAST[0]=(0x0100, cktvio) AUTUSR=0x80",
            "Timer 50Hz OK: 0 -> 10 ticks",
            "Console IRQ echo ready",
            "EchoTest-RV32!",
            "Ctrl-D received, shutting down.",
        ],
        b"EchoTest-RV32!" + paste_payload,
    ),
    (
        "RV32-2G",
        ["qemu-system-riscv32", "-machine", "virt", "-m", "2048", "-nographic", *rv32_bios_args, "-kernel", rv32_elf],
        [
            "TurboDOS-Zig 0.1 (RV32, ext=.R32, platform=qemu-riscv-virt)",
            "DTB: RAM=0x80000000..0x100000000 (2048 MiB)",
            "Timer 50Hz OK: 0 -> 10 ticks",
            "Ctrl-D received, shutting down.",
        ],
        b"OK2G",
    ),
]

for name, cmd, expected_strings, echo_payload in cases:
    print(f"--- Booting {name} (Step 1.1 interactive) ---")
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    try:
        t0 = time.monotonic()
        buf = bytearray()
        os.set_blocking(proc.stdout.fileno(), False)
        prompt_seen = False
        timer_line_time = None
        while time.monotonic() - t0 < 8.0:
            try:
                chunk = proc.stdout.read(4096)
                if chunk:
                    buf.extend(chunk)
                    text = buf.decode("utf-8", errors="replace")
                    if timer_line_time is None and "Timer 50Hz OK:" in text:
                        timer_line_time = time.monotonic() - t0
                    if "Console IRQ echo ready" in text:
                        prompt_seen = True
                        break
            except BlockingIOError:
                pass
            if proc.poll() is not None:
                break
            time.sleep(0.02)

        if not prompt_seen:
            text = buf.decode("utf-8", errors="replace")
            raise RuntimeError(f"{name}: timed out waiting for console prompt.\nOutput:\n{text}")

        if timer_line_time is not None and timer_line_time < 0.15:
            raise RuntimeError(f"{name}: 10 ticks elapsed too fast ({timer_line_time:.3f}s)")

        # Send typed/pasted echo payload all at once, wait until echoed, then Ctrl-D (0x04)
        proc.stdin.write(echo_payload)
        proc.stdin.flush()
        expected_str = echo_payload.decode("ascii")
        echo_deadline = time.monotonic() + 5.0
        while time.monotonic() < echo_deadline:
            try:
                chunk = proc.stdout.read(4096)
                if chunk:
                    buf.extend(chunk)
                    if expected_str in buf.decode("utf-8", errors="replace"):
                        break
            except BlockingIOError:
                pass
            if proc.poll() is not None:
                break
            time.sleep(0.01)

        proc.stdin.write(b"\x04")
        proc.stdin.flush()

        os.set_blocking(proc.stdout.fileno(), True)
        rest, _ = proc.communicate(timeout=5.0)
        if rest:
            buf.extend(rest)
        full_text = buf.decode("utf-8", errors="replace")

        if proc.returncode != 0:
            raise RuntimeError(f"{name}: QEMU exited with code {proc.returncode}\n{full_text}")

        for needle in expected_strings:
            if needle not in full_text:
                raise RuntimeError(f"{name}: missing expected output {needle!r}\nFull output:\n{full_text}")
        if expected_str not in full_text:
            raise RuntimeError(f"{name}: echoed payload ({len(echo_payload)} bytes) incomplete or corrupted!\nFull output:\n{full_text}")

        print(f"{name} Step 1.1 PASS (boot+10ticks={timer_line_time:.3f}s, echoed={len(echo_payload)}B, exit=0)")
    except Exception:
        proc.kill()
        proc.wait(timeout=2)
        raise
PYEOF

echo "=== [5/8] Building -Dtest_dspchr=true and -Dtest_link=true RV64 & RV32 kernels ==="
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV64SLV.GEN -Dtest_dspchr=true)
cp "${RV64_ELF}" "${TMP_DIR}/tdos-rv64-dspchr.elf"
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV32SLV.GEN -Dtest_dspchr=true)
cp "${RV32_ELF}" "${TMP_DIR}/tdos-rv32-dspchr.elf"

(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV64SLV.GEN -Dtest_link=true)
cp "${RV64_ELF}" "${TMP_DIR}/tdos-rv64-link.elf"
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV32SLV.GEN -Dtest_link=true)
cp "${RV32_ELF}" "${TMP_DIR}/tdos-rv32-link.elf"

# Restore normal kernels in zig-out/bin/
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV64SLV.GEN)
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV32SLV.GEN)

echo "=== [6/8] Running Step 1.2 dispatcher self-test in QEMU (RV64 & RV32) ==="
python3 - "${TMP_DIR}/tdos-rv64-dspchr.elf" "${TMP_DIR}/tdos-rv32-dspchr.elf" <<'PYEOF'
import os
import subprocess
import sys
import time

rv64_elf, rv32_elf = sys.argv[1], sys.argv[2]

rv32_bios_args = []
if not os.path.exists("/usr/share/qemu/opensbi-riscv32-generic-fw_dynamic.bin"):
    deb_fw = "/usr/lib/riscv32-linux-gnu/opensbi/generic/fw_dynamic.bin"
    if os.path.exists(deb_fw):
        rv32_bios_args = ["-bios", deb_fw]

expected = [
    "[1/8] Semaphore FIFO (A->B->C) & counting: PASS",
    "[2/8] Delay accuracy",
    "[3/8] MessageNode FIFO send/receive (5x256B): PASS",
    "[4/8] linkPoll/unlinkPoll single-shot dispatch: PASS",
    "[5/8] Idle WFI sleep",
    "[6/8] 100k switches",
    "stack canaries intact: PASS",
    "[7/8] Poll while idle",
    "[8/8] Unique PID allocation",
    "DSPCHR_TEST_PASS",
]

cases = [
    ("RV64", ["qemu-system-riscv64", "-machine", "virt", "-m", "128", "-nographic", "-kernel", rv64_elf]),
    ("RV32", ["qemu-system-riscv32", "-machine", "virt", "-m", "128", "-nographic", *rv32_bios_args, "-kernel", rv32_elf]),
    ("RV32-2G", ["qemu-system-riscv32", "-machine", "virt", "-m", "2048", "-nographic", *rv32_bios_args, "-kernel", rv32_elf]),
]

for name, cmd in cases:
    print(f"--- Running Step 1.2 dispatcher test on {name} ---")
    t0 = time.monotonic()
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=15.0)
    elapsed = time.monotonic() - t0
    if res.returncode != 0:
        raise RuntimeError(f"{name}: QEMU exited with code {res.returncode}\n{res.stdout}\n{res.stderr}")
    for needle in expected:
        if needle not in res.stdout:
            raise RuntimeError(f"{name}: missing {needle!r} in output:\n{res.stdout}")
    print(f"{name} Step 1.2 PASS ({elapsed:.3f}s, exit=0)")
    for line in res.stdout.splitlines():
        if line.startswith(("MEMMGR:", "[", "DSPCHR_TEST_PASS")):
            print(f"  {line}")
PYEOF

echo "=== [7/8] Running Step 1.3 legacy VirtIO-MMIO v1 rejection test ==="
python3 - "${RV64_ELF}" <<'PYEOF'
import subprocess
import sys

rv64_elf = sys.argv[1]
cmd = [
    "qemu-system-riscv64",
    "-machine", "virt",
    "-m", "128",
    "-nographic",
    "-kernel", rv64_elf,
    "-netdev", "user,id=n0",
    "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:04:99",
]
res = subprocess.run(cmd, capture_output=True, text=True, timeout=10.0)
if "-global virtio-mmio.force-legacy=false" not in res.stdout:
    raise RuntimeError(f"Expected legacy virtio-mmio error message, got:\n{res.stdout}\n{res.stderr}")
print("Legacy VirtIO-MMIO v1 rejection PASS")
PYEOF

echo "=== [8/8] Running Step 1.3 live private-tdfsd link test (RV64 & RV32, SOAK_SECONDS=${SOAK_SECONDS:-15}) ==="
TDFSD_BIN="${TDFSD_BIN:-${ROOT}/../tdfsd/tdfsd}"
if [[ ! -x "${TDFSD_BIN}" ]]; then
    echo "ERROR: executable tdfsd binary not found at ${TDFSD_BIN}." >&2
    echo "Set TDFSD_BIN=/path/to/tdfsd or place a built tdfsd checkout beside TurboDOS-Zig (../tdfsd/tdfsd)." >&2
    exit 1
fi

python3 - "${TMP_DIR}" "${TDFSD_BIN}" "${TMP_DIR}/tdos-rv64-link.elf" "${TMP_DIR}/tdos-rv32-link.elf" "${SOAK_SECONDS:-15}" <<'PYEOF'
import os
import signal
import socket
import subprocess
import sys
import time

tmp_dir, tdfsd_bin, rv64_elf, rv32_elf, soak_s = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5])

def alloc_free_port(kind):
    with socket.socket(socket.AF_INET, kind) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]

rv32_bios_args = []
if not os.path.exists("/usr/share/qemu/opensbi-riscv32-generic-fw_dynamic.bin"):
    deb_fw = "/usr/lib/riscv32-linux-gnu/opensbi/generic/fw_dynamic.bin"
    if os.path.exists(deb_fw):
        rv32_bios_args = ["-bios", deb_fw]

def wait_for(proc, buf, needle, timeout_s, label):
    t0 = time.monotonic()
    while time.monotonic() - t0 < timeout_s:
        try:
            chunk = proc.stdout.read(4096)
            if chunk:
                buf.extend(chunk)
        except BlockingIOError:
            pass
        text = buf.decode("utf-8", errors="replace")
        if "LINK_TEST_FAIL" in text or "*** KERNEL PANIC ***" in text or "[TRAP]" in text:
            raise RuntimeError(f"{label}: kernel reported failure:\n{text}")
        if needle in text:
            return text
        if proc.poll() is not None:
            raise RuntimeError(f"{label}: QEMU exited prematurely ({proc.returncode}) waiting for {needle!r}:\n{text}")
        time.sleep(0.02)
    text = buf.decode("utf-8", errors="replace")
    raise RuntimeError(f"{label}: timed out waiting for {needle!r}:\n{text}")

def start_tdfsd(work_dir, tcp_port, udp_port, log_path):
    conf_path = os.path.join(work_dir, "tdfsd.conf")
    sys_dir = os.path.join(work_dir, "sys")
    drv_a = os.path.join(work_dir, "A")
    nodefile = os.path.join(work_dir, "nodes")
    os.makedirs(sys_dir, exist_ok=True)
    os.makedirs(drv_a, exist_ok=True)
    with open(os.path.join(drv_a, "HELLO.TXT"), "wb") as f:
        f.write(b"Hello from TurboDOS-Zig Step 1.3!\r\n")
    with open(conf_path, "w") as f:
        f.write(
            f"listen = 127.0.0.1:{tcp_port}\n"
            f"node = 0x0101\n"
            f"sysdir = {sys_dir}\n"
            f"drive A = {drv_a}\n"
            f"ether = udp:127.0.0.1:{udp_port}\n"
            f"mac = 02:00:54:44:46:53\n"
            f"assign = 0x0120-0x01FE\n"
            f"nodefile = {nodefile}\n"
        )
    log_f = open(log_path, "wb")
    p = subprocess.Popen(
        [tdfsd_bin, "-v", "-c", conf_path],
        stdout=log_f,
        stderr=subprocess.STDOUT,
    )
    time.sleep(0.15)
    if p.poll() is not None:
        log_f.close()
        with open(log_path, "r", errors="replace") as lf:
            raise RuntimeError(f"private tdfsd exited early ({p.returncode}):\n{lf.read()}")
    return p, log_f

cases = [
    ("RV64", "qemu-system-riscv64", [], rv64_elf, "52:54:00:00:04:01"),
    ("RV32", "qemu-system-riscv32", rv32_bios_args, rv32_elf, "52:54:00:00:04:02"),
]

for name, qemu_bin, extra_args, elf_path, mac in cases:
    print(f"--- Running Step 1.3 live link test on {name} ---")
    work_dir = os.path.join(tmp_dir, f"tdfsd_{name.lower()}")
    os.makedirs(work_dir, exist_ok=True)
    tcp_port = alloc_free_port(socket.SOCK_STREAM)
    tdfsd_udp = alloc_free_port(socket.SOCK_DGRAM)
    qemu_udp = alloc_free_port(socket.SOCK_DGRAM)
    while qemu_udp == tdfsd_udp:
        qemu_udp = alloc_free_port(socket.SOCK_DGRAM)

    tdfsd_proc = None
    tdfsd_log = None
    qemu_proc = None
    try:
        tdfsd_proc, tdfsd_log = start_tdfsd(work_dir, tcp_port, tdfsd_udp, os.path.join(work_dir, "tdfsd1.log"))
        cmd = [
            qemu_bin,
            "-machine", "virt",
            "-m", "128",
            "-nographic",
            "-global", "virtio-mmio.force-legacy=false",
            *extra_args,
            "-kernel", elf_path,
            "-netdev", f"dgram,id=n0,local.type=inet,local.host=127.0.0.1,local.port={qemu_udp},remote.type=inet,remote.host=127.0.0.1,remote.port={tdfsd_udp}",
            "-device", f"virtio-net-device,netdev=n0,mac={mac}",
        ]
        qemu_proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        os.set_blocking(qemu_proc.stdout.fileno(), False)
        buf = bytearray()

        wait_for(qemu_proc, buf, "LINK_TEST: [1/7]", 15.0, name)
        wait_for(qemu_proc, buf, "LINK_TEST: [2/7]", 10.0, name)
        wait_for(qemu_proc, buf, "LINK_TEST: [3/7]", 15.0, name)
        wait_for(qemu_proc, buf, "LINK_TEST: [4/7]", 15.0, name)
        wait_for(qemu_proc, buf, "LINK_TEST: READY_FOR_SOAK", 10.0, name)

        print(f"  Soaking {name} keepalive for {soak_s}s...")
        time.sleep(soak_s)
        qemu_proc.stdin.write(b"C")
        qemu_proc.stdin.flush()

        wait_for(qemu_proc, buf, "LINK_TEST: [5/7]", 10.0, name)
        wait_for(qemu_proc, buf, "LINK_TEST: READY_FOR_PAUSE", 10.0, name)

        print(f"  Pausing {name} private tdfsd (SIGSTOP) for 10s...")
        tdfsd_proc.send_signal(signal.SIGSTOP)
        time.sleep(10.0)
        tdfsd_proc.send_signal(signal.SIGCONT)

        wait_for(qemu_proc, buf, "LINK_TEST: [6/7]", 15.0, name)
        wait_for(qemu_proc, buf, "LINK_TEST: READY_FOR_RESTART", 5.0, name)

        # Restart private tdfsd on the same UDP port (fresh boot_id).
        tdfsd_proc.terminate()
        tdfsd_proc.wait(timeout=5.0)
        tdfsd_log.close()
        tdfsd_proc = None
        tdfsd_log = None

        tcp_port2 = alloc_free_port(socket.SOCK_STREAM)
        tdfsd_proc, tdfsd_log = start_tdfsd(work_dir, tcp_port2, tdfsd_udp, os.path.join(work_dir, "tdfsd2.log"))

        wait_for(qemu_proc, buf, "LINK_TEST: [7/7]", 20.0, name)
        wait_for(qemu_proc, buf, "LINK_TEST_PASS", 5.0, name)

        os.set_blocking(qemu_proc.stdout.fileno(), True)
        rest, _ = qemu_proc.communicate(timeout=5.0)
        if rest:
            buf.extend(rest)
        full_text = buf.decode("utf-8", errors="replace")
        if qemu_proc.returncode != 0:
            raise RuntimeError(f"{name}: QEMU exited with {qemu_proc.returncode}\n{full_text}")

        print(f"{name} Step 1.3 PASS (exit=0)")
        for line in full_text.splitlines():
            if line.startswith(("LINK_TEST:", "LINK_TEST_PASS")):
                print(f"  {line}")
    finally:
        if qemu_proc is not None and qemu_proc.poll() is None:
            qemu_proc.kill()
            qemu_proc.wait(timeout=2)
        if tdfsd_proc is not None and tdfsd_proc.poll() is None:
            tdfsd_proc.terminate()
            tdfsd_proc.wait(timeout=2)
        if tdfsd_log is not None and not tdfsd_log.closed:
            tdfsd_log.close()
PYEOF

echo "=== All Step 1.1, Step 1.2 & Step 1.3 checks passed ==="
