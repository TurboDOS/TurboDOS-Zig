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

echo "=== [1/12] Running host unit tests (sysgen_par, memmgr, link_v3, msgfmt, netmgr, netreq, vfs, cmdint, user_mem, elf_load & par_tool) ==="
(cd "${ROOT}" && "${ZIG}" build test)

echo "=== [2/12] Running negative .GEN / .PAR build checks ==="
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
TPAMB = 2045
EOF
if (cd "${ROOT}" && "${ZIG}" build -Dgen="${TMP_DIR}/BAD_TPA.GEN" >"${TMP_DIR}/bad_tpa.log" 2>&1); then
    echo "ERROR: Expected build to fail on TPAMB = 2045, but it succeeded!" >&2
    exit 1
fi
grep -qi "InvalidTpamb" "${TMP_DIR}/bad_tpa.log" || {
    echo "ERROR: Unexpected error output for TPAMB > 2044:" >&2
    cat "${TMP_DIR}/bad_tpa.log" >&2
    exit 1
}
echo "Negative test PASS: TPAMB > 2044 rejected."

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

sed 's/^STDSLAVE/&\nNETFRM/' "${ROOT}/sys/PANOG1.GEN" > "${TMP_DIR}/PANO_NETFRM.GEN"
if (cd "${ROOT}" && "${ZIG}" build -Dgen="${TMP_DIR}/PANO_NETFRM.GEN" >"${TMP_DIR}/pano_netfrm.log" 2>&1); then
    echo "ERROR: Expected build to fail on NETFRM with PLAT_PANO_G1, but it succeeded!" >&2
    exit 1
fi
grep -q "PLAT_PANO_G1 doesn't support NETFRM" "${TMP_DIR}/pano_netfrm.log" || {
    echo "ERROR: Unexpected error output for NETFRM with PLAT_PANO_G1:" >&2
    cat "${TMP_DIR}/pano_netfrm.log" >&2
    exit 1
}
echo "Negative test PASS: NETFRM rejected for PLAT_PANO_G1."

grep -vE '^(USB|DSKUSB|COMUSB|VFS_FAT32)' "${ROOT}/sys/PANOG1.GEN" > "${TMP_DIR}/PANO_NOBUS.GEN"
if (cd "${ROOT}" && "${ZIG}" build -Dgen="${TMP_DIR}/PANO_NOBUS.GEN" >"${TMP_DIR}/pano_nobus.log" 2>&1); then
    echo "ERROR: Expected build to fail on KBDUSB without USBMGR, but it succeeded!" >&2
    exit 1
fi
grep -q "KBDUSB needs USBMGR" "${TMP_DIR}/pano_nobus.log" || {
    echo "ERROR: Unexpected error output for KBDUSB without USBMGR:" >&2
    cat "${TMP_DIR}/pano_nobus.log" >&2
    exit 1
}
echo "Negative test PASS: KBDUSB without USBMGR rejected."

echo "=== [3/12] Building normal RV64 and RV32 kernels & verifying .tdos_par / sizes ==="
# Only built: the Pano Logic G1 has no emulator here.
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/PANOG1.GEN)
readelf -S "${ROOT}/zig-out/bin/tdos-pano-g1.elf" | grep -q "\.tdos_par" || { echo "ERROR: .tdos_par missing in the Pano ELF" >&2; exit 1; }
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV64SLV.GEN)
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV32SLV.GEN)

RV64_ELF="${ROOT}/zig-out/bin/tdos-rv64.elf"
RV32_ELF="${ROOT}/zig-out/bin/tdos-rv32.elf"

readelf -S "${RV64_ELF}" | grep -q "\.tdos_par" || { echo "ERROR: .tdos_par missing in RV64 ELF" >&2; exit 1; }
readelf -S "${RV32_ELF}" | grep -q "\.tdos_par" || { echo "ERROR: .tdos_par missing in RV32 ELF" >&2; exit 1; }
ls -l "${RV64_ELF}" "${RV32_ELF}"
size "${RV64_ELF}" "${RV32_ELF}"

echo "=== [4/12] Running Step 1.1 QEMU boot + UART IRQ echo test (RV64 & RV32) ==="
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
            ".tdos_par: magic=TDPR ver=1 DEFDID=0x0101 TPAMB=1024 NMBCKT=1 CKTAST[0]=(0x0100, cktvio) AUTUSR=0x80",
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
            ".tdos_par: magic=TDPR ver=1 DEFDID=0x0101 TPAMB=64 NMBCKT=1 CKTAST[0]=(0x0100, cktvio) AUTUSR=0x80",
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

echo "=== [5/12] Building -Dtest_dspchr=true, -Dtest_link=true & -Dtest_netreq=true RV64 & RV32 kernels ==="
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV64SLV.GEN -Dtest_dspchr=true)
cp "${RV64_ELF}" "${TMP_DIR}/tdos-rv64-dspchr.elf"
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV32SLV.GEN -Dtest_dspchr=true)
cp "${RV32_ELF}" "${TMP_DIR}/tdos-rv32-dspchr.elf"

(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV64SLV.GEN -Dtest_link=true)
cp "${RV64_ELF}" "${TMP_DIR}/tdos-rv64-link.elf"
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV32SLV.GEN -Dtest_link=true)
cp "${RV32_ELF}" "${TMP_DIR}/tdos-rv32-link.elf"

(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV64SLV.GEN -Dtest_netreq=true)
cp "${RV64_ELF}" "${TMP_DIR}/tdos-rv64-netreq.elf"
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV32SLV.GEN -Dtest_netreq=true)
cp "${RV32_ELF}" "${TMP_DIR}/tdos-rv32-netreq.elf"

# Restore normal kernels in zig-out/bin/
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV64SLV.GEN)
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV32SLV.GEN)

echo "=== [6/12] Running Step 1.2 dispatcher self-test in QEMU (RV64 & RV32) ==="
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

echo "=== [7/12] Running Step 1.3 legacy VirtIO-MMIO v1 rejection test ==="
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

echo "=== [8/12] Running Step 1.3 live private-tdfsd link test (RV64 & RV32, SOAK_SECONDS=${SOAK_SECONDS:-15}) ==="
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

echo "=== [9/12] Running Step 1.4 live private-tdfsd -t netreq/netmgr test & trace verification (RV64 & RV32) ==="
python3 - "${TMP_DIR}" "${TDFSD_BIN}" "${TMP_DIR}/tdos-rv64-netreq.elf" "${TMP_DIR}/tdos-rv32-netreq.elf" <<'PYEOF'
import os
import re
import socket
import subprocess
import sys
import time

tmp_dir, tdfsd_bin, rv64_elf, rv32_elf = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

def alloc_free_port(kind):
    with socket.socket(socket.AF_INET, kind) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]

rv32_bios_args = []
if not os.path.exists("/usr/share/qemu/opensbi-riscv32-generic-fw_dynamic.bin"):
    deb_fw = "/usr/lib/riscv32-linux-gnu/opensbi/generic/fw_dynamic.bin"
    if os.path.exists(deb_fw):
        rv32_bios_args = ["-bios", deb_fw]

def parse_trace_data_frames(trace_path):
    with open(trace_path, "r", errors="replace") as f:
        lines = f.read().splitlines()
    frames = []
    i = 0
    hdr_re = re.compile(r"link\d+\s+([RT])\s+(\S+)\s+seq=(\d+)\s+len=(\d+)")
    while i < len(lines):
        m = hdr_re.search(lines[i])
        i += 1
        if not m:
            continue
        direction, ftype, seq_s, len_s = m.group(1), m.group(2), int(m.group(3)), int(m.group(4))
        hex_bytes = []
        while i < len(lines) and lines[i].startswith("    "):
            hex_bytes.extend(int(tok, 16) for tok in lines[i].strip().split())
            i += 1
        if ftype == "DATA":
            frames.append((direction, seq_s, len_s, bytes(hex_bytes)))
    return frames

cases = [
    ("RV64", "qemu-system-riscv64", [], rv64_elf, "52:54:00:00:04:03"),
    ("RV32", "qemu-system-riscv32", rv32_bios_args, rv32_elf, "52:54:00:00:04:04"),
]

expected_tx_rec = bytes(((idx * 7 + 0x35) & 0xFF) for idx in range(128))

for name, qemu_bin, extra_args, elf_path, mac in cases:
    print(f"--- Running Step 1.4 live netreq/tdfsd -t test on {name} ---")
    work_dir = os.path.join(tmp_dir, f"netreq_{name.lower()}")
    sys_dir = os.path.join(work_dir, "sys")
    drv_a = os.path.join(work_dir, "A")
    os.makedirs(sys_dir, exist_ok=True)
    os.makedirs(drv_a, exist_ok=True)
    with open(os.path.join(drv_a, "ALPHA.TXT"), "wb") as f:
        f.write(b"Alpha file\r\n")
    with open(os.path.join(drv_a, "BETA.BIN"), "wb") as f:
        f.write(b"\x01\x02\x03\x04")
    with open(os.path.join(drv_a, "HELLO.TXT"), "wb") as f:
        f.write(b"Hello Step 1.4!\r\n")

    tcp_port = alloc_free_port(socket.SOCK_STREAM)
    tdfsd_udp = alloc_free_port(socket.SOCK_DGRAM)
    qemu_udp = alloc_free_port(socket.SOCK_DGRAM)
    while qemu_udp == tdfsd_udp:
        qemu_udp = alloc_free_port(socket.SOCK_DGRAM)

    conf_path = os.path.join(work_dir, "tdfsd.conf")
    trace_path = os.path.join(work_dir, "trace.log")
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

    tdfsd_log = open(log_path, "wb")
    tdfsd_proc = subprocess.Popen(
        [tdfsd_bin, "-v", "-t", trace_path, "-c", conf_path],
        stdout=tdfsd_log,
        stderr=subprocess.STDOUT,
    )
    try:
        time.sleep(0.15)
        if tdfsd_proc.poll() is not None:
            tdfsd_log.close()
            raise RuntimeError(f"private tdfsd exited early ({tdfsd_proc.returncode})")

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
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=25.0)
        if res.returncode != 0:
            raise RuntimeError(f"{name}: QEMU exited with {res.returncode}\n{res.stdout}\n{res.stderr}")
        for needle in (
            "NETREQ_TEST: [1/6] C-17/C-18 directory listing PASS",
            "NETREQ_TEST: [2/6] C-22/C-21/C-16/C-15/C-20/C-19 file lifecycle PASS",
            "NETREQ_TEST: [3/6] T-10 & T-0 resetSession (FCD_LAST) PASS",
            "NETREQ_TEST: [4/6] NOSVC incoming request bounce PASS",
            "NETREQ_TEST: [5/6] Session exit-hook release (20 short procs) PASS",
            "NETREQ_TEST: [6/6] Stale peer_crashed retry guard PASS",
            "NETREQ_TEST_PASS",
        ):
            if needle not in res.stdout:
                raise RuntimeError(f"{name}: missing {needle!r} in output:\n{res.stdout}")
    finally:
        if tdfsd_proc.poll() is None:
            tdfsd_proc.terminate()
            tdfsd_proc.wait(timeout=3.0)
        if not tdfsd_log.closed:
            tdfsd_log.close()

    # Verify tdfsd -t trace bytes match exact TurboDOS 8086 NETREQ.A wire layout!
    frames = parse_trace_data_frames(trace_path)
    rx_msgs = [msg for direction, _, l, msg in frames if direction == "R" and l == len(msg)]
    if not rx_msgs:
        raise RuntimeError(f"{name}: no R DATA frames recorded in {trace_path}")

    def find_cfn(fn_num):
        return [m for m in rx_msgs if (m[10] & 0x80) == 0 and (m[18] & 0x20) == 0 and m[12] == fn_num]

    def find_tfn(fn_num):
        return [m for m in rx_msgs if (m[10] & 0x80) == 0 and (m[18] & 0x20) != 0 and m[12] == fn_num]

    # C-17 Search First (first message -> FCD = 0x68 | 0x01 = 0x69, len = 56)
    c17 = find_cfn(17)
    assert len(c17) == 1 and len(c17[0]) == 56 and c17[0][0] == 56, f"{name} bad C-17: {c17}"
    assert c17[0][10] == 0x69, f"{name} C-17 FCD=0x{c17[0][10]:02x} != 0x69"
    assert c17[0][19] == 1 and c17[0][55] == 0x80, f"{name} C-17 FCB drv/compat mismatch"

    # C-18 Search Next (subsequent -> FCD = 0x68, len = 56)
    c18 = find_cfn(18)
    assert len(c18) >= 3 and all(len(m) == 56 and m[0] == 56 and m[10] == 0x68 and m[19] == 1 for m in c18), f"{name} bad C-18"

    # C-22 Make File (FCD = 0x28, len = 56, FCB drv=1, name='WRTEST  DAT')
    c22 = find_cfn(22)
    assert len(c22) == 1 and len(c22[0]) == 56 and c22[0][10] == 0x28, f"{name} bad C-22"
    assert c22[0][19] == 1 and c22[0][20:31] == b"WRTEST  DAT" and c22[0][55] == 0x80

    # C-21 Write Sequential (FCD = 0x38, len = 184, 128B record at [56:184])
    c21 = find_cfn(21)
    assert len(c21) == 1 and len(c21[0]) == 184 and c21[0][0] == 184 and c21[0][10] == 0x38, f"{name} bad C-21"
    assert c21[0][19] == 1 and c21[0][55] == 0x80 and c21[0][56:184] == expected_tx_rec

    # C-16 Close File (FCD = 0x28, len = 56)
    c16 = find_cfn(16)
    assert len(c16) == 2 and all(len(m) == 56 and m[10] == 0x28 for m in c16), f"{name} bad C-16"

    # C-15 Open File (FCD = 0x28 in [2/6], 0x29 with FCD_FIRST after T-0 in [5/6], len = 56)
    c15 = find_cfn(15)
    assert len(c15) == 3 and all(len(m) == 56 and (m[10] & ~0x01) == 0x28 and m[19] == 1 for m in c15), f"{name} bad C-15"
    assert c15[2][10] == 0x29, f"{name} C-15[2] missing FCD_FIRST"

    # C-20 Read Sequential (FCD = 0x68, len = 56)
    c20 = find_cfn(20)
    assert len(c20) == 1 and len(c20[0]) == 56 and c20[0][10] == 0x68 and c20[0][19] == 1, f"{name} bad C-20"

    # C-19 Delete File (FCD = 0x08, len = 56)
    c19 = find_cfn(19)
    assert len(c19) == 1 and len(c19[0]) == 56 and c19[0][10] == 0x08 and c19[0][19] == 1, f"{name} bad C-19"

    # T-10 Get Date/Time (1 in [3/6] + 20 in [5/6] + 1 retried in [6/6] = 22)
    t10 = find_tfn(10)
    assert len(t10) == 22 and all(len(m) == 19 and m[0] == 19 and (m[18] & 0x20) != 0 for m in t10), f"{name} bad T-10 count={len(t10)}"

    # T-0 resetSession (FCD = FCD_LAST = 0x02, len = 19, USR_TFN bit 0x20 set)
    t0 = find_tfn(0)
    assert len(t0) == 3 and all(len(m) == 19 and m[0] == 19 and m[10] == 0x02 for m in t0), f"{name} bad T-0"

    # NOSVC reply sent over live link (FCD_REPLY=0x80 set, FCD_CONT=0x04 clear, AL=0xFF)
    nosvc_msgs = [m for m in rx_msgs if (m[10] & 0x80) != 0 and len(m) == 19 and m[11] == 0xFF]
    assert len(nosvc_msgs) >= 1 and (nosvc_msgs[0][10] & 0x04) == 0, f"{name} missing NOSVC in trace"

    print(f"{name} Step 1.4 PASS (tdfsd -t trace verified: {len(rx_msgs)} R DATA messages, exit=0)")
    for line in res.stdout.splitlines():
        if line.startswith(("NETREQ_TEST:", "NETREQ_TEST_PASS")):
            print(f"  {line}")
PYEOF

echo "=== [10/12] Running Step 1.5 live cmdint shell test (RV64 & RV32) ==="
mkdir -p "${TMP_DIR}/progs_rv64" "${TMP_DIR}/progs_rv32"
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV64SLV.GEN)
cp "${ROOT}/zig-out/bin/"*.R64 "${TMP_DIR}/progs_rv64/"
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV32SLV.GEN)
cp "${ROOT}/zig-out/bin/"*.R32 "${TMP_DIR}/progs_rv32/"

python3 - "${TMP_DIR}" "${TDFSD_BIN}" "${RV64_ELF}" "${RV32_ELF}" <<'PYEOF'
import os
import re
import shutil
import socket
import subprocess
import sys
import time

tmp_dir, tdfsd_bin, rv64_elf, rv32_elf = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

def alloc_free_port(kind):
    with socket.socket(socket.AF_INET, kind) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]

rv32_bios_args = []
if not os.path.exists("/usr/share/qemu/opensbi-riscv32-generic-fw_dynamic.bin"):
    deb_fw = "/usr/lib/riscv32-linux-gnu/opensbi/generic/fw_dynamic.bin"
    if os.path.exists(deb_fw):
        rv32_bios_args = ["-bios", deb_fw]

def wait_for_since(proc, buf, start_idx, needle, timeout_s, label):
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

def run_cmd(proc, buf, cmd_str, prompt="0A}", timeout_s=8.0, label="shell"):
    start = len(buf)
    proc.stdin.write(cmd_str.encode("ascii") + b"\r")
    proc.stdin.flush()
    return wait_for_since(proc, buf, start, prompt, timeout_s, f"{label} ({cmd_str})")

def parse_trace_data_frames(trace_path):
    with open(trace_path, "r", errors="replace") as f:
        lines = f.read().splitlines()
    frames = []
    i = 0
    hdr_re = re.compile(r"link\d+\s+([RT])\s+(\S+)\s+seq=(\d+)\s+len=(\d+)")
    while i < len(lines):
        m = hdr_re.search(lines[i])
        i += 1
        if not m:
            continue
        direction, ftype, seq_s, len_s = m.group(1), m.group(2), int(m.group(3)), int(m.group(4))
        hex_bytes = []
        while i < len(lines) and lines[i].startswith("    "):
            hex_bytes.extend(int(tok, 16) for tok in lines[i].strip().split())
            i += 1
        if ftype == "DATA":
            frames.append((direction, seq_s, len_s, bytes(hex_bytes)))
    return frames

cases = [
    ("RV64", "qemu-system-riscv64", [], rv64_elf, os.path.join(tmp_dir, "progs_rv64"), "R64", "52:54:00:00:04:05"),
    ("RV32", "qemu-system-riscv32", rv32_bios_args, rv32_elf, os.path.join(tmp_dir, "progs_rv32"), "R32", "52:54:00:00:04:06"),
]

for name, qemu_bin, extra_args, elf_path, prog_dir, ext, mac in cases:
    print(f"--- Running Step 1.5 live cmdint shell test on {name} ---")
    work_dir = os.path.join(tmp_dir, f"cmdint_{name.lower()}")
    sys_dir = os.path.join(work_dir, "sys")
    drv_a = os.path.join(work_dir, "A")
    drv_b = os.path.join(work_dir, "B")
    drv_c = os.path.join(work_dir, "C")
    os.makedirs(sys_dir, exist_ok=True)
    os.makedirs(drv_a, exist_ok=True)
    os.makedirs(drv_b, exist_ok=True)
    os.makedirs(drv_c, exist_ok=True)

    for cmd_name in (
        "VER", "SHUTDOWN", "USER", "DRIVE", "CD", "MKDIR", "RMDIR", "DATE", "DIR", "TYPE", "DELETE", "RENAME",
        "COPY", "SET", "SHOW", "DUMP", "LABEL", "DO",
    ):
        shutil.copy2(os.path.join(prog_dir, f"{cmd_name}.{ext}"), os.path.join(drv_a, f"{cmd_name}.{ext}"))
    for global_cmd in ("VER", "USER", "DELETE"):
        os.setxattr(os.path.join(drv_a, f"{global_cmd}.{ext}"), "user.turbodos.attr", b"\x10")

    with open(os.path.join(drv_c, "CFILE.TXT"), "wb") as f:
        f.write(b"Read-only drive C file.\r\n")

    with open(os.path.join(drv_a, "HELLO.TXT"), "wb") as f:
        f.write(b"Hello from TurboDOS-Zig Step 1.5!\r\nSecond line of HELLO.TXT.\r\n")
    exact_bytes = bytes(range(128)) + b"\x1A\x00XYZ"  # 133 bytes with embedded ^Z and NUL
    with open(os.path.join(drv_a, "EXACT.BIN"), "wb") as f:
        f.write(exact_bytes)
    for cname in ("WCP1.DAT", "WCP2.DAT"):
        with open(os.path.join(drv_a, cname), "wb") as f:
            f.write(f"copy test {cname}\r\n".encode("ascii"))
    with open(os.path.join(drv_a, "TEMP.TXT"), "wb") as f:
        f.write(b"Temporary file for rename and delete.\r\n")
    with open(os.path.join(drv_a, "RO.TXT"), "wb") as f:
        f.write(b"Read-only test file.\r\n")
    os.chmod(os.path.join(drv_a, "RO.TXT"), 0o444)
    for wname in ("W1.TMP", "W2.TMP", "W3.TMP"):
        with open(os.path.join(drv_a, wname), "wb") as f:
            f.write(b"wildcard test\r\n")
    for rname in ("R1.TMP", "R2.TMP"):
        with open(os.path.join(drv_a, rname), "wb") as f:
            f.write(b"rename wildcard\r\n")
    with open(os.path.join(drv_a, "BIG.TXT"), "wb") as f:
        for i in range(1000):
            f.write(f"LINE {i:04d}: TurboDOS-Zig Step 1.5 interruptible output stream test\r\n".encode("ascii"))
        f.write(b"BIG_TXT_END_MARKER\r\n")

    tcp_port = alloc_free_port(socket.SOCK_STREAM)
    tdfsd_udp = alloc_free_port(socket.SOCK_DGRAM)
    qemu_udp = alloc_free_port(socket.SOCK_DGRAM)
    while qemu_udp == tdfsd_udp:
        qemu_udp = alloc_free_port(socket.SOCK_DGRAM)

    conf_path = os.path.join(work_dir, "tdfsd.conf")
    trace_path = os.path.join(work_dir, "trace.log")
    log_path = os.path.join(work_dir, "tdfsd.log")
    with open(conf_path, "w") as f:
        f.write(
            f"listen = 127.0.0.1:{tcp_port}\n"
            f"node = 0x0101\n"
            f"sysdir = {sys_dir}\n"
            f"drive A = {drv_a}\n"
            f"drive B = {drv_b}\n"
            f"drive C = {drv_c} ro\n"
            f"ether = udp:127.0.0.1:{tdfsd_udp}\n"
            f"mac = 02:00:54:44:46:53\n"
            f"assign = 0x0120-0x01FE\n"
            f"nodefile = {os.path.join(work_dir, 'nodes')}\n"
        )

    tdfsd_log = open(log_path, "wb")
    tdfsd_proc = subprocess.Popen(
        [tdfsd_bin, "-v", "-t", trace_path, "-c", conf_path],
        stdout=tdfsd_log,
        stderr=subprocess.STDOUT,
    )
    qemu_proc = None
    try:
        time.sleep(0.15)
        if tdfsd_proc.poll() is not None:
            tdfsd_log.close()
            raise RuntimeError(f"private tdfsd exited early ({tdfsd_proc.returncode})")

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

        # 1. Boot to 0A}
        wait_for_since(qemu_proc, buf, 0, "0A}", 15.0, name)

        # 1b. External VER + Zero built-ins proof (remove VER.<ext> -> Command not found)
        out = run_cmd(qemu_proc, buf, "VER", "0A}", 12.0, name)
        assert f"TurboDOS-Zig 0.1 ({name}," in out and "BDOS=0x0022" in out, f"{name} external VER output mismatch:\n{out}"
        os.rename(os.path.join(drv_a, f"VER.{ext}"), os.path.join(drv_a, "VER.BAK"))
        out = run_cmd(qemu_proc, buf, "VER", "0A}", 8.0, name)
        assert "Command not found" in out, f"{name} VER should not be built into cmdint:\n{out}"
        os.rename(os.path.join(drv_a, "VER.BAK"), os.path.join(drv_a, f"VER.{ext}"))
        out = run_cmd(qemu_proc, buf, "VER", "0A}", 12.0, name)
        assert f"TurboDOS-Zig 0.1 ({name}," in out, f"{name} restored external VER failed:\n{out}"

        # 2. External DIR
        # The drive has more files than one screen, and DIR stops after each.
        out = "".join(run_cmd(qemu_proc, buf, f"DIR {x}", "0A}", 12.0, name) for x in ("*.TXT", "V*.*"))
        assert "  HELLO.TXT" in out and "  BIG.TXT" in out and f"  VER.{ext}" in out, f"{name} DIR output missing files:\n{out}"

        # 3. External TYPE HELLO.TXT
        out = run_cmd(qemu_proc, buf, "TYPE HELLO.TXT", "0A}", 12.0, name)
        assert "Hello from TurboDOS-Zig Step 1.5!" in out and "Second line of HELLO.TXT." in out, f"{name} TYPE output mismatch:\n{out}"

        # 4. External DATE (UG5 2-line dd mmm yy + hh:mm:ss) & interactive DATE SET (C-104 T-9 verified in trace)
        out = run_cmd(qemu_proc, buf, "DATE", "0A}", 12.0, name)
        assert re.search(
            r"Date: \d\d (?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d\d\r?\nTime: \d\d:\d\d:\d\d",
            out,
        ), f"{name} DATE UG5 output invalid:\n{out}"
        out = run_cmd(qemu_proc, buf, "DATE 2026-12-30 14:30:00", "0A}", 12.0, name)
        assert "Usage: DATE [SET]" in out, f"{name} non-UG5 direct DATE args must be rejected:\n{out}"

        ds_start = len(buf)
        qemu_proc.stdin.write(b"DATE SET\r")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, ds_start, "Date: ", 8.0, name)
        dt_start = len(buf)
        qemu_proc.stdin.write(b"30 Dec 26\r")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, dt_start, "Time: ", 8.0, name)
        qemu_proc.stdin.write(b"14:30:05\r")
        qemu_proc.stdin.flush()
        out = wait_for_since(qemu_proc, buf, ds_start, "0A}", 8.0, name)
        assert "Invalid" not in out and "Unable" not in out, f"{name} DATE SET failed:\n{out}"

        # 5. External USER (BDOS 150 P_CLI), bare user/drive switches, and CLSCHR chaining
        run_cmd(qemu_proc, buf, "USER 1", "1A}", 12.0, name)
        run_cmd(qemu_proc, buf, "2:", "2A}", 8.0, name)
        run_cmd(qemu_proc, buf, "0A:", "0A}", 8.0, name)
        out = run_cmd(qemu_proc, buf, "1:\\USER", "1A}", 12.0, name)
        assert "Current user: 1" in out, f"{name} 1:\\USER output mismatch:\n{out}"
        run_cmd(qemu_proc, buf, "0:", "0A}", 8.0, name)
        run_cmd(qemu_proc, buf, "USER 31", "31A}", 12.0, name)
        run_cmd(qemu_proc, buf, "USER 0", "0A}", 8.0, name)

        # 5b. Strict UG2 Global check: VER (Global) works in USER 3; DRIVE (non-Global) fails; 0: returns to user 0
        run_cmd(qemu_proc, buf, "USER 3", "3A}", 12.0, name)
        out = run_cmd(qemu_proc, buf, "VER", "3A}", 12.0, name)
        assert f"TurboDOS-Zig 0.1 ({name}," in out, f"{name} Global VER failed under USER 3:\n{out}"
        out = run_cmd(qemu_proc, buf, "DRIVE", "3A}", 8.0, name)
        assert "Command not found" in out, f"{name} non-Global DRIVE must fail under USER 3:\n{out}"
        run_cmd(qemu_proc, buf, "0:", "0A}", 8.0, name)

        # 6. External DRIVE (UG5 format display with dir blocks/entries & FS type; ;L print; no drive switch)
        out = run_cmd(qemu_proc, buf, "DRIVE", "0A}", 12.0, name)
        assert "Drive A:" in out and "dir blocks" in out and "entries)" in out and "tdfsd)" in out, f"{name} DRIVE output mismatch:\n{out}"
        run_cmd(qemu_proc, buf, "DRIVE A: ;L", "0A}", 12.0, name)

        # 7. External MKDIR SUB, DIR/TYPE with / paths, CD with / prompt, \ chaining without FIXPTH, CD errors
        run_cmd(qemu_proc, buf, "MKDIR SUB", "0A}", 12.0, name)
        assert os.path.isdir(os.path.join(drv_a, "SUB")), f"{name} SUB directory not created on host"
        with open(os.path.join(drv_a, "SUB", "SUBHI.TXT"), "wb") as f:
            f.write(b"Hello inside SUB!\r\n")
        with open(os.path.join(drv_a, "SUB", "X.TXT"), "wb") as f:
            f.write(b"Cross-dir move test.\r\n")
        for sname in ("SD1.TMP", "SD2.TMP"):
            with open(os.path.join(drv_a, "SUB", sname), "wb") as f:
                f.write(b"sub temp\r\n")

        out = run_cmd(qemu_proc, buf, "CD SUB \\VER", "0A/SUB}", 12.0, name)
        assert f"TurboDOS-Zig 0.1 ({name}," in out, f"{name} CD SUB \\VER did not execute VER:\n{out}"
        out = run_cmd(qemu_proc, buf, "CD NOPE", "0A/SUB}", 12.0, name)
        assert "Invalid directory." in out, f"{name} CD NOPE error mismatch:\n{out}"
        run_cmd(qemu_proc, buf, "CD /", "0A}", 12.0, name)

        out = run_cmd(qemu_proc, buf, "DIR S*.*", "0A}", 12.0, name)
        assert "<DIR>" in out, f"{name} DIR missing <DIR> for SUB:\n{out}"
        os.makedirs(os.path.join(drv_a, "SUB.OLD"), exist_ok=True)
        out = run_cmd(qemu_proc, buf, "DIR S*.*", "0A}", 12.0, name)
        assert "<DIR>          SUB.OLD\r" in out, f"{name} wide DIR truncated SUB.OLD:\n{out}"
        out = run_cmd(qemu_proc, buf, "DIR SUB.* ;D", "0A}", 12.0, name)
        assert re.search(r"20\d\d-\d\d-\d\d  \d\d:\d\d +<DIR> +SUB\.OLD\r", out), f"{name} detailed DIR ;D truncated SUB.OLD:\n{out}"
        os.rmdir(os.path.join(drv_a, "SUB.OLD"))
        out = run_cmd(qemu_proc, buf, "DIR SUB", "0A}", 12.0, name)
        assert "Directory of A:/SUB" in out and "  SUBHI.TXT" in out, f"{name} DIR SUB output mismatch:\n{out}"
        out = run_cmd(qemu_proc, buf, "DIR A:/SUB/*.TXT ;D", "0A}", 12.0, name)
        assert "Directory of A:/SUB" in out and re.search(r"20\d\d-\d\d-\d\d  \d\d:\d\d +19   SUBHI\.TXT", out), f"{name} DIR A:/SUB/*.TXT ;D mismatch:\n{out}"
        out = run_cmd(qemu_proc, buf, "TYPE SUB/SUBHI.TXT", "0A}", 12.0, name)
        assert "Hello inside SUB!" in out, f"{name} TYPE SUB/SUBHI.TXT mismatch:\n{out}"

        # \ command chaining without FIXPTH: CD SUB\DIR\CD /
        out = run_cmd(qemu_proc, buf, "CD SUB\\DIR\\CD /", "0A}", 12.0, name)
        assert "Directory of A:/SUB" in out and "  SUBHI.TXT" in out, f"{name} CD SUB\\DIR\\CD / chaining mismatch:\n{out}"

        run_cmd(qemu_proc, buf, "CD SUB", "0A/SUB}", 12.0, name)
        out = run_cmd(qemu_proc, buf, "CD A:", "0A/SUB}", 12.0, name)
        assert "A:/SUB" in out, f"{name} CD A: did not print A:/SUB:\n{out}"
        run_cmd(qemu_proc, buf, "CD /", "0A}", 12.0, name)
        out = run_cmd(qemu_proc, buf, "CD", "0A}", 12.0, name)
        assert "A:/" in out and "/SUB" not in out, f"{name} CD / did not return to root:\n{out}"

        # 8. External RENAME (UG5 only, NO new=old, wildcard, cross-dir) & DELETE (R/O, / path, Y/N, ;N)
        out = run_cmd(qemu_proc, buf, "DEL TEMP.TXT", "0A}", 8.0, name)
        assert "Command not found" in out and os.path.exists(os.path.join(drv_a, "TEMP.TXT")), f"{name} DEL alias should be removed:\n{out}"
        out = run_cmd(qemu_proc, buf, "RENAME TEMP.TXT RENAMED.TXT", "0A}", 12.0, name)
        assert " 0A:TEMP.TXT renamed 0A:RENAMED.TXT" in out, f"{name} RENAME UG5 output mismatch:\n{out}"
        assert not os.path.exists(os.path.join(drv_a, "TEMP.TXT")) and os.path.exists(os.path.join(drv_a, "RENAMED.TXT")), f"{name} RENAME (old new) failed on host"
        out = run_cmd(qemu_proc, buf, "RENAME RENAMED.TXT RENAMED.TXT", "0A}", 12.0, name)
        assert "RENAMED.TXT rename to same filename" in out and " renamed " not in out, f"{name} RENAME same-name error mismatch:\n{out}"
        out = run_cmd(qemu_proc, buf, "RENAME RO.TXT RO2.TXT", "0A}", 12.0, name)
        assert "RO.TXT read only" in out and os.path.exists(os.path.join(drv_a, "RO.TXT")) and not os.path.exists(os.path.join(drv_a, "RO2.TXT")), f"{name} RENAME read-only error mismatch:\n{out}"
        out = run_cmd(qemu_proc, buf, "RENAME RENAMED.TXT HELLO.TXT", "0A}", 12.0, name)
        assert "HELLO.TXT already exists" in out and os.path.exists(os.path.join(drv_a, "RENAMED.TXT")), f"{name} RENAME existing-target error mismatch:\n{out}"
        out = run_cmd(qemu_proc, buf, "RENAME NOFILE.TXT X.TXT", "0A}", 12.0, name)
        assert "File not found" in out, f"{name} RENAME missing-file error mismatch:\n{out}"
        out = run_cmd(qemu_proc, buf, "RENAME C:CFILE.TXT CNEW.TXT", "0A}", 12.0, name)
        assert "Destination drive read only" in out, f"{name} RENAME R/O drive error mismatch:\n{out}"
        out = run_cmd(qemu_proc, buf, "RENAME BACK.TXT=RENAMED.TXT", "0A}", 12.0, name)
        assert os.path.exists(os.path.join(drv_a, "RENAMED.TXT")) and not os.path.exists(os.path.join(drv_a, "BACK.TXT")), f"{name} CP/M new=old syntax must be rejected:\n{out}"
        out = run_cmd(qemu_proc, buf, "DELETE RENAMED.TXT", "0A}", 12.0, name)
        assert "RENAMED.TXT" in out and not os.path.exists(os.path.join(drv_a, "RENAMED.TXT")), f"{name} DELETE failed on host"

        # 8a. 600-file wildcard RENAME (>512 files, verifying zero cap and zero leftovers)
        ren600_dir = os.path.join(drv_a, "REN600")
        os.makedirs(ren600_dir, exist_ok=True)
        for i in range(600):
            with open(os.path.join(ren600_dir, f"F{i:03d}.TMP"), "wb") as f:
                f.write(b"r\r\n")
        out = run_cmd(qemu_proc, buf, "RENAME REN600/*.TMP REN600/*.REN ;N", "0A}", 45.0, name)
        rem_tmp = [f for f in os.listdir(ren600_dir) if f.endswith(".TMP")]
        ren_cnt = len([f for f in os.listdir(ren600_dir) if f.endswith(".REN")])
        assert len(rem_tmp) == 0 and ren_cnt == 600, f"{name} 600-file RENAME failed: tmp={len(rem_tmp)} ren={ren_cnt}\n{out[-1000:]}"
        run_cmd(qemu_proc, buf, "DELETE REN600/*.REN ;N", "0A}", 45.0, name)
        run_cmd(qemu_proc, buf, "RMDIR REN600", "0A}", 12.0, name)
        assert not os.path.exists(ren600_dir), f"{name} REN600 directory not removed"

        # Cross-dir RENAME and wildcard RENAME
        run_cmd(qemu_proc, buf, "RENAME SUB/X.TXT Y.TXT", "0A}", 12.0, name)
        assert not os.path.exists(os.path.join(drv_a, "SUB", "X.TXT")) and os.path.exists(os.path.join(drv_a, "Y.TXT")), f"{name} cross-dir RENAME failed"
        run_cmd(qemu_proc, buf, "DELETE Y.TXT", "0A}", 12.0, name)
        run_cmd(qemu_proc, buf, "RENAME R*.TMP R*.BAK ;N", "0A}", 12.0, name)
        assert os.path.exists(os.path.join(drv_a, "R1.BAK")) and os.path.exists(os.path.join(drv_a, "R2.BAK")) and not os.path.exists(os.path.join(drv_a, "R1.TMP")), f"{name} wildcard RENAME failed"
        run_cmd(qemu_proc, buf, "DELETE R*.BAK ;N", "0A}", 12.0, name)

        # Read-only DELETE message
        out = run_cmd(qemu_proc, buf, "DELETE RO.TXT", "0A}", 12.0, name)
        assert "RO.TXT read-only, not deleted" in out and os.path.exists(os.path.join(drv_a, "RO.TXT")), f"{name} read-only DELETE message mismatch:\n{out}"
        os.chmod(os.path.join(drv_a, "RO.TXT"), 0o644)
        run_cmd(qemu_proc, buf, "DELETE RO.TXT", "0A}", 12.0, name)

        # DELETE with / path prefix and clean up SUB
        run_cmd(qemu_proc, buf, "DELETE SUB/*.TMP ;N", "0A}", 12.0, name)
        assert not os.path.exists(os.path.join(drv_a, "SUB", "SD1.TMP")) and not os.path.exists(os.path.join(drv_a, "SUB", "SD2.TMP")), f"{name} DELETE SUB/*.TMP ;N failed"
        run_cmd(qemu_proc, buf, "DELETE SUB/SUBHI.TXT", "0A}", 12.0, name)
        run_cmd(qemu_proc, buf, "RMDIR SUB", "0A}", 12.0, name)
        assert not os.path.exists(os.path.join(drv_a, "SUB")), f"{name} SUB directory not removed on host"

        # Wildcard DELETE with individual Y/N confirmation: delete 1, keep 2, then ;N deletes rest.
        w_start = len(buf)
        qemu_proc.stdin.write(b"DELETE W?.TMP\r")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, w_start, "Ambiguous filename: confirm individual files (y/n)? ", 8.0, name)
        p_idx = len(buf)
        qemu_proc.stdin.write(b"y")
        qemu_proc.stdin.flush()
        for k in range(3):
            wait_for_since(qemu_proc, buf, p_idx, "Ok to delete (y/n)? ", 8.0, name)
            p_idx = len(buf)
            qemu_proc.stdin.write(b"y" if k == 0 else b"n")
            qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, p_idx, "0A}", 8.0, name)
        remaining_tmp = [f for f in ("W1.TMP", "W2.TMP", "W3.TMP") if os.path.exists(os.path.join(drv_a, f))]
        assert len(remaining_tmp) == 2, f"{name} expected 2 remaining .TMP files, got {remaining_tmp}"
        out = run_cmd(qemu_proc, buf, "DELETE W?.TMP;N", "0A}", 12.0, name)
        remaining_tmp = [f for f in ("W1.TMP", "W2.TMP", "W3.TMP") if os.path.exists(os.path.join(drv_a, f))]
        assert len(remaining_tmp) == 0, f"{name} DELETE W?.TMP;N left files behind: {remaining_tmp}\n{out}"

        # 8b. Issue #9: wildcard DELETE across >256 files (;N and interactive Y/N)
        for i in range(300):
            with open(os.path.join(drv_a, f"E{i}.TMP"), "wb") as f:
                f.write(b"x\r\n")
        out = run_cmd(qemu_proc, buf, "DELETE E*.TMP ;N", "0A}", 25.0, name)
        remaining_e = [f for f in os.listdir(drv_a) if f.startswith("E") and f.endswith(".TMP")]
        assert len(remaining_e) == 0, f"{name} DELETE E*.TMP ;N left {len(remaining_e)} files behind: {remaining_e[:10]}\n{out}"

        for i in range(300):
            with open(os.path.join(drv_a, f"C{i}.TMP"), "wb") as f:
                f.write(b"x\r\n")
        c_start = len(buf)
        qemu_proc.stdin.write(b"DELETE C*.TMP\r")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, c_start, "Ambiguous filename: confirm individual files (y/n)? ", 10.0, name)
        p_idx = len(buf)
        qemu_proc.stdin.write(b"y")
        qemu_proc.stdin.flush()

        prompt_re = re.compile(rb"(C\d+\.TMP) Ok to delete \(y/n\)\? ")
        decline_indices = {10, 50, 100, 150, 200}
        prompted_files = []
        declined_files = set()
        t_c = time.monotonic()
        while time.monotonic() - t_c < 30.0:
            try:
                chunk = qemu_proc.stdout.read(4096)
                if chunk:
                    buf.extend(chunk)
            except BlockingIOError:
                pass
            tail_bytes = bytes(buf[p_idx:])
            if b"*** KERNEL PANIC ***" in tail_bytes or b"[TRAP]" in tail_bytes:
                raise RuntimeError(f"{name}: kernel panic/trap during DELETE C*.TMP:\n{tail_bytes.decode('utf-8', errors='replace')}")
            if b"Ambiguous filename:" in tail_bytes:
                raise RuntimeError(f"{name}: 'Ambiguous filename' prompted more than once during DELETE C*.TMP")
            m = prompt_re.search(tail_bytes)
            if m:
                fname = m.group(1).decode("ascii")
                p_idx += m.end()
                idx = len(prompted_files)
                prompted_files.append(fname)
                if idx in decline_indices:
                    declined_files.add(fname)
                    qemu_proc.stdin.write(b"n")
                else:
                    qemu_proc.stdin.write(b"y")
                qemu_proc.stdin.flush()
                continue
            if b"0A}" in tail_bytes:
                break
            if qemu_proc.poll() is not None:
                raise RuntimeError(f"{name}: QEMU exited prematurely during DELETE C*.TMP ({qemu_proc.returncode})")
            time.sleep(0.005)
        else:
            raise RuntimeError(f"{name}: timed out in DELETE C*.TMP after {len(prompted_files)} prompts")

        expected_c = {f"C{i}.TMP" for i in range(300)}
        assert len(prompted_files) == 300, f"{name} expected 300 prompts, got {len(prompted_files)}"
        assert len(set(prompted_files)) == 300, f"{name} duplicate prompts in DELETE C*.TMP!"
        assert set(prompted_files) == expected_c, f"{name} prompted files mismatch"
        assert len(declined_files) == 5, f"{name} expected 5 declined files, got {declined_files}"
        remaining_c = {f for f in os.listdir(drv_a) if f.startswith("C") and f.endswith(".TMP")}
        assert remaining_c == declined_files, f"{name} expected {declined_files} remaining, got {remaining_c}"

        out = run_cmd(qemu_proc, buf, "DELETE C*.TMP;N", "0A}", 10.0, name)
        remaining_c = [f for f in os.listdir(drv_a) if f.startswith("C") and f.endswith(".TMP")]
        assert len(remaining_c) == 0, f"{name} cleanup DELETE C*.TMP;N left files behind: {remaining_c}\n{out}"

        # 9. TYPE BIG.TXT: Ctrl-S (0x13) pauses + bell, Ctrl-Q (0x11) resumes, second Ctrl-S + Ctrl-C aborts!
        big_start = len(buf)
        qemu_proc.stdin.write(b"TYPE BIG.TXT\r")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, big_start, "LINE 0000:", 8.0, name)
        qemu_proc.stdin.write(b"\x13")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, big_start, "\x07", 5.0, name)
        time.sleep(0.25)
        while True:
            try:
                chunk = qemu_proc.stdout.read(4096)
                if not chunk:
                    break
                buf.extend(chunk)
            except BlockingIOError:
                break
        paused_len = len(buf)
        time.sleep(0.30)
        try:
            chunk = qemu_proc.stdout.read(4096)
            if chunk:
                buf.extend(chunk)
        except BlockingIOError:
            pass
        assert len(buf) == paused_len, f"{name} output continued while paused by Ctrl-S!"
        assert "0A}" not in buf[big_start:].decode("utf-8", errors="replace"), f"{name} returned to prompt on Ctrl-S!"

        # Resume with Ctrl-Q (0x11)
        qemu_proc.stdin.write(b"\x11")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, paused_len, "LINE ", 5.0, name)

        # Second Ctrl-S (0x13) + Ctrl-C (0x03) aborts cleanly back to 0A}
        qemu_proc.stdin.write(b"\x13\x03")
        qemu_proc.stdin.flush()
        big_out = wait_for_since(qemu_proc, buf, big_start, "0A}", 8.0, name)
        assert "BIG_TXT_END_MARKER" not in big_out, f"{name} TYPE BIG.TXT was not aborted before end!"

        # 10. Paste ~50 commands (~650 bytes) while TYPE BIG.TXT runs — zero commands lost!
        paste_start = len(buf)
        qemu_proc.stdin.write(b"TYPE BIG.TXT\r")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, paste_start, "LINE 0000:", 8.0, name)

        pasted_cmds = [f"USER {(i % 31) + 1:02d}     \r" for i in range(49)]
        pasted_cmds.append("USER 0      \r")
        paste_bytes = "".join(pasted_cmds).encode("ascii")
        assert len(paste_bytes) == 650
        qemu_proc.stdin.write(paste_bytes)
        qemu_proc.stdin.flush()

        wait_for_since(qemu_proc, buf, paste_start, "BIG_TXT_END_MARKER", 20.0, name)
        # Wait for all 50 pasted USER commands to finish and return to 0A}
        end_pos = len(buf)
        t_paste = time.monotonic()
        expected_prompts = [f"{(i % 31) + 1}A}}" for i in range(49)] + ["0A}"]
        while time.monotonic() - t_paste < 15.0:
            try:
                chunk = qemu_proc.stdout.read(4096)
                if chunk:
                    buf.extend(chunk)
            except BlockingIOError:
                pass
            tail_text = buf[paste_start:].decode("utf-8", errors="replace")
            marker_idx = tail_text.find("BIG_TXT_END_MARKER")
            if marker_idx >= 0:
                after = tail_text[marker_idx + len("BIG_TXT_END_MARKER"):]
                scan_pos = after.find("0A}")
                if scan_pos >= 0:
                    scan_pos += 3
                    matched = True
                    for ep in expected_prompts:
                        found = after.find(ep, scan_pos)
                        if found < 0:
                            matched = False
                            break
                        scan_pos = found + len(ep)
                    if matched:
                        break
            if qemu_proc.poll() is not None:
                raise RuntimeError(f"{name}: QEMU exited during paste test")
            time.sleep(0.02)
        else:
            raise RuntimeError(f"{name}: lost pasted commands during TYPE BIG.TXT!\nTail:\n{buf[end_pos:].decode('utf-8', errors='replace')}")

        # 10b. Wave 2 external utilities: COPY, SET, SHOW, DUMP, LABEL
        out = run_cmd(qemu_proc, buf, "COPY EXACT.BIN EXACT2.BIN", "0A}", 12.0, name)
        assert "copied to" in out, f"{name} COPY output mismatch:\n{out}"
        with open(os.path.join(drv_a, "EXACT2.BIN"), "rb") as f:
            assert f.read() == exact_bytes, f"{name} COPY exact length + 0x1A content mismatch"

        for bad_opt in ("B", "C"):
            out = run_cmd(qemu_proc, buf, f"COPY EXACT.BIN EXACT2.BIN ;{bad_opt}", "0A}", 12.0, name)
            assert "Invalid option" in out, f"{name} COPY ;{bad_opt} must be rejected:\n{out}"

        out = run_cmd(qemu_proc, buf, "COPY EXACT.BIN EXACT.BIN", "0A}", 12.0, name)
        assert "copy to same filename" in out, f"{name} COPY self-copy refusal missing:\n{out}"

        run_cmd(qemu_proc, buf, "COPY HELLO.TXT EXACT2.BIN ;X", "0A}", 12.0, name)
        with open(os.path.join(drv_a, "EXACT2.BIN"), "rb") as f:
            assert f.read() == exact_bytes, f"{name} COPY ;X overwrote existing file"

        run_cmd(qemu_proc, buf, "COPY HELLO.TXT EXACT2.BIN ;R", "0A}", 12.0, name)
        with open(os.path.join(drv_a, "EXACT2.BIN"), "rb") as f:
            assert f.read() == open(os.path.join(drv_a, "HELLO.TXT"), "rb").read(), f"{name} COPY ;R failed to replace"

        run_cmd(qemu_proc, buf, "COPY HELLO.TXT NOPE.TXT ;R", "0A}", 12.0, name)
        assert not os.path.exists(os.path.join(drv_a, "NOPE.TXT")), f"{name} COPY ;R created non-existent file"

        run_cmd(qemu_proc, buf, "MKDIR SUB", "0A}", 12.0, name)
        run_cmd(qemu_proc, buf, "COPY WCP*.DAT SUB/ ;N", "0A}", 12.0, name)
        assert os.path.exists(os.path.join(drv_a, "SUB", "WCP1.DAT")) and os.path.exists(os.path.join(drv_a, "SUB", "WCP2.DAT")), f"{name} COPY wildcard to SUB/ failed"

        out = run_cmd(qemu_proc, buf, "COPY WCP1.DAT WCP1MV.DAT ;E", "0A}", 12.0, name)
        assert "deleted" in out and not os.path.exists(os.path.join(drv_a, "WCP1.DAT")) and os.path.exists(os.path.join(drv_a, "WCP1MV.DAT")), f"{name} COPY ;E failed:\n{out}"

        run_cmd(qemu_proc, buf, "COPY WCP2.DAT WCP2AR.DAT ;A", "0A}", 12.0, name)
        out = run_cmd(qemu_proc, buf, "SHOW WCP2.DAT", "0A}", 12.0, name)
        assert "Archive" in out, f"{name} COPY ;A / SHOW Archive mismatch:\n{out}"

        # User-prefixed COPY specs (0A:ONE.TXT -> B:, BIN.DAT -> 7B:, 0A:HELLO.TXT -> 3B:)
        out = run_cmd(qemu_proc, buf, "COPY 0A:HELLO.TXT B:", "0A}", 12.0, name)
        assert "0A:HELLO.TXT copied to 0B:HELLO.TXT" in out, f"{name} COPY 0A:HELLO.TXT B: output mismatch:\n{out}"
        with open(os.path.join(drv_b, "HELLO.TXT"), "rb") as f:
            assert f.read() == open(os.path.join(drv_a, "HELLO.TXT"), "rb").read(), f"{name} B:HELLO.TXT content mismatch"

        out = run_cmd(qemu_proc, buf, "COPY EXACT.BIN 7B:", "0A}", 12.0, name)
        assert "0A:EXACT.BIN copied to 7B:EXACT.BIN" in out, f"{name} COPY EXACT.BIN 7B: output mismatch:\n{out}"
        with open(os.path.join(drv_b, "7", "EXACT.BIN"), "rb") as f:
            assert f.read() == exact_bytes, f"{name} 7B:EXACT.BIN (with 0x1A) content mismatch"

        out = run_cmd(qemu_proc, buf, "COPY 0A:HELLO.TXT 3B:", "0A}", 12.0, name)
        assert "0A:HELLO.TXT copied to 3B:HELLO.TXT" in out, f"{name} COPY 0A:HELLO.TXT 3B: output mismatch:\n{out}"
        with open(os.path.join(drv_b, "3", "HELLO.TXT"), "rb") as f:
            assert f.read() == open(os.path.join(drv_a, "HELLO.TXT"), "rb").read(), f"{name} 3B:HELLO.TXT content mismatch"

        user_out = run_cmd(qemu_proc, buf, "USER", "0A}", 8.0, name)
        assert "Current user: 0" in user_out, f"{name} COPY leaked user number:\n{user_out}"

        # >512 wildcard COPY, SET, and SHOW (600 files, zero 512-file cap)
        cp600_dir = os.path.join(drv_a, "CP600")
        os.makedirs(cp600_dir, exist_ok=True)
        for i in range(600):
            with open(os.path.join(cp600_dir, f"F{i:03d}.TMP"), "wb") as f:
                f.write(b"x\r\n")
        run_cmd(qemu_proc, buf, "COPY CP600/*.TMP B: ;N", "0A}", 60.0, name)
        copied600 = [f for f in os.listdir(drv_b) if f.endswith(".TMP")]
        assert len(copied600) == 600, f"{name} 600-file COPY failed: copied={len(copied600)}"

        run_cmd(qemu_proc, buf, "SET CP600/*.TMP ;+R ;N", "0A}", 60.0, name)
        out = run_cmd(qemu_proc, buf, "SHOW CP600/*.TMP ;N", "0A}", 60.0, name)
        ro_lines = sum(1 for line in out.splitlines() if "has attributes:" in line and "R/O" in line)
        assert ro_lines == 600, f"{name} 600-file SET/SHOW failed: ro_lines={ro_lines}\n{out[-800:]}"
        run_cmd(qemu_proc, buf, "SHOW CP600/*.TMP ;L ;N", "0A}", 30.0, name)
        run_cmd(qemu_proc, buf, "SET CP600/*.TMP ;-R ;N", "0A}", 60.0, name)
        run_cmd(qemu_proc, buf, "DELETE CP600/*.TMP ;N", "0A}", 45.0, name)
        run_cmd(qemu_proc, buf, "RMDIR CP600", "0A}", 12.0, name)
        assert not os.path.exists(cp600_dir), f"{name} CP600 directory not removed"
        run_cmd(qemu_proc, buf, "DELETE B:*.TMP ;N", "0A}", 45.0, name)
        assert len([f for f in os.listdir(drv_b) if f.endswith(".TMP")]) == 0, f"{name} B:*.TMP cleanup failed"

        # SET (;+G, ;+D, ;-D, ;+R, ;-R) & SHOW (including ;L) + DELETE refusal
        out = run_cmd(qemu_proc, buf, "SET EXACT2.BIN ;+G ;+D ;+R", "0A}", 12.0, name)
        assert "set to" in out and "D" in out and "G" in out and "R" in out, f"{name} SET ;+G;+D;+R mismatch:\n{out}"
        out = run_cmd(qemu_proc, buf, "SHOW EXACT2.BIN", "0A}", 12.0, name)
        assert "R/O" in out and "Dir" in out and "Global" in out, f"{name} SHOW D/G/R mismatch:\n{out}"
        run_cmd(qemu_proc, buf, "SET EXACT2.BIN ;-D ;-G", "0A}", 12.0, name)
        run_cmd(qemu_proc, buf, "SHOW EXACT2.BIN ;L", "0A}", 12.0, name)
        out = run_cmd(qemu_proc, buf, "DELETE EXACT2.BIN", "0A}", 12.0, name)
        assert "EXACT2.BIN read-only, not deleted" in out and os.path.exists(os.path.join(drv_a, "EXACT2.BIN")), f"{name} DELETE after SET ;+R failed:\n{out}"
        run_cmd(qemu_proc, buf, "SET EXACT2.BIN ;-R", "0A}", 12.0, name)
        out = run_cmd(qemu_proc, buf, "SHOW EXACT2.BIN", "0A}", 12.0, name)
        assert "R/W" in out, f"{name} SHOW R/W mismatch:\n{out}"
        run_cmd(qemu_proc, buf, "DELETE EXACT2.BIN", "0A}", 12.0, name)
        assert not os.path.exists(os.path.join(drv_a, "EXACT2.BIN")), f"{name} DELETE after SET ;-R failed"

        # SET B: ;+R / ;-R and SHOW B:
        out = run_cmd(qemu_proc, buf, "SET B: ;+R", "0A}", 12.0, name)
        assert "Drive B set to read-only" in out, f"{name} SET B: ;+R mismatch:\n{out}"
        out = run_cmd(qemu_proc, buf, "SHOW B:", "0A}", 12.0, name)
        assert "Drive B is read-only" in out, f"{name} SHOW B: read-only mismatch:\n{out}"
        out = run_cmd(qemu_proc, buf, "COPY HELLO.TXT B:ROTEST.TXT", "0A}", 12.0, name)
        assert "Destination drive read-only" in out and not os.path.exists(os.path.join(drv_b, "ROTEST.TXT")), f"{name} COPY succeeded on R/O drive B:\n{out}"
        out = run_cmd(qemu_proc, buf, "SET B: ;-R", "0A}", 12.0, name)
        assert "Drive B set to read/write" in out, f"{name} SET B: ;-R mismatch:\n{out}"
        out = run_cmd(qemu_proc, buf, "SHOW B:", "0A}", 12.0, name)
        assert "Drive B is read/write" in out, f"{name} SHOW B: read/write mismatch:\n{out}"

        # DUMP HELLO.TXT & DUMP HELLO.TXT ;L
        out = run_cmd(qemu_proc, buf, "DUMP HELLO.TXT", "0A}", 12.0, name)
        assert "0000: 48 65 6C 6C" in out and "|Hello from Turbo|" in out, f"{name} DUMP HELLO.TXT mismatch:\n{out}"
        run_cmd(qemu_proc, buf, "DUMP HELLO.TXT ;L", "0A}", 12.0, name)

        # LABEL (UG5 write-only)
        out = run_cmd(qemu_proc, buf, "LABEL", "0A}", 12.0, name)
        assert "Usage: LABEL" in out, f"{name} LABEL usage mismatch:\n{out}"
        out = run_cmd(qemu_proc, buf, "LABEL B:", "0A}", 12.0, name)
        assert "Invalid disk label" in out, f"{name} LABEL B: mismatch:\n{out}"
        out = run_cmd(qemu_proc, buf, "LABEL B:TEST", "0A}", 12.0, name)
        assert "Unable to label disk" in out, f"{name} LABEL B:TEST mismatch:\n{out}"

        # Clean up Wave 2 test artifacts
        run_cmd(qemu_proc, buf, "DELETE SUB/*.DAT ;N", "0A}", 12.0, name)
        run_cmd(qemu_proc, buf, "RMDIR SUB", "0A}", 12.0, name)
        run_cmd(qemu_proc, buf, "DELETE WCP*.DAT ;N", "0A}", 12.0, name)
        run_cmd(qemu_proc, buf, "DELETE B:HELLO.TXT", "0A}", 12.0, name)

        # 10c. DOMGR & pure-Zig DO utility (12 comprehensive tests)
        def run_do_until(cmd_str, marker, prompt="0A}", timeout_s=20.0, prompts=2):
            start = len(buf)
            qemu_proc.stdin.write(cmd_str.encode("ascii") + b"\r")
            qemu_proc.stdin.flush()
            wait_for_since(qemu_proc, buf, start, marker, timeout_s, f"{name} DO ({cmd_str}) marker")
            pos = buf.index(marker.encode("ascii"), start) + len(marker)
            for p_num in range(prompts):
                wait_for_since(qemu_proc, buf, pos, prompt, timeout_s, f"{name} DO ({cmd_str}) prompt {p_num + 1}/{prompts}")
                pos = buf.index(prompt.encode("ascii"), pos) + len(prompt)
            if prompts == 1:
                # Confirm no trailing second prompt arrives once the command settles.
                time.sleep(0.05)
                while True:
                    try:
                        chunk = qemu_proc.stdout.read(4096)
                        if not chunk:
                            break
                        buf.extend(chunk)
                    except BlockingIOError:
                        break
            return buf[start:].decode("utf-8", errors="replace")

        with open(os.path.join(drv_a, "ONE.TXT"), "wb") as f:
            f.write(b"ONE_TXT_MARKER\r\n")
        with open(os.path.join(drv_a, "INNER.DO"), "wb") as f:
            f.write(b"USER 2\r\nUSER\r\nUSER 0\r\n")
        with open(os.path.join(drv_a, "OUTER1.DO"), "wb") as f:
            f.write(b"DO INNER\r\nTYPE ONE.TXT\r\n")
        with open(os.path.join(drv_a, "OUTER2.DO"), "wb") as f:
            f.write(b"DO INNER\r\nDO INNER\r\nTYPE ONE.TXT\r\n")
        with open(os.path.join(drv_a, "X.DO"), "wb") as f:
            f.write(b"TYPE ONE.TXT\r\n")
        with open(os.path.join(drv_a, "UG4DEL.DO"), "wb") as f:
            f.write(b"DELETE\r\nUD1.TMP\r\nUD2.TMP\r\n\r\nTYPE ONE.TXT\r\n")
        with open(os.path.join(drv_a, "YNJOB.DO"), "wb") as f:
            f.write(b"DELETE YN*.TMP ;Y\r\ny\r\nn\r\nTYPE ONE.TXT\r\n")
        with open(os.path.join(drv_a, "LONG.DO"), "wb") as f:
            for _ in range(160):
                f.write(b"0:\r\n")
            for _ in range(160):
                f.write(b"0A:\r\n")
            f.write(b"USER 7\r\nUSER\r\nUSER 0\r\nTYPE ONE.TXT\r\n")
        assert os.path.getsize(os.path.join(drv_a, "LONG.DO")) > 1400
        with open(os.path.join(drv_a, "BADIN.DO"), "wb") as f:
            f.write(b"NOSUCH\r\nTYPE ONE.TXT\r\n")
        with open(os.path.join(drv_a, "BADOUT.DO"), "wb") as f:
            f.write(b"DO BADIN\r\nTYPE ONE.TXT\r\n")
        with open(os.path.join(drv_a, "WAITIN.DO"), "wb") as f:
            f.write(b"TYPE BIG.TXT\r\nTYPE ONE.TXT\r\n")
        with open(os.path.join(drv_a, "WAITOUT.DO"), "wb") as f:
            f.write(b"DO WAITIN\r\nTYPE ONE.TXT\r\n")
        with open(os.path.join(drv_a, "NOCRLF.DO"), "wb") as f:
            f.write(b"TYPE ONE.TXT")
        with open(os.path.join(drv_a, "NOCRLF2.DO"), "wb") as f:
            f.write(b"USER 4\r\nUSER\r\nUSER 0")
        with open(os.path.join(drv_a, "PARAM.DO"), "wb") as f:
            f.write(b"TYPE {1}\r\nUSER {2}\r\n{3,VER}\r\n")
        with open(os.path.join(drv_a, "PARAM2.DO"), "wb") as f:
            f.write(b"TYPE {1,ONE.TXT}\r\n{2,VER}\r\n")

        # (1) Nested DO in middle of file
        out = run_do_until("DO OUTER1", "ONE_TXT_MARKER")
        assert "Current user: 2" in out and out.index("Current user: 2") < out.index("ONE_TXT_MARKER"), (
            f"{name} DO OUTER1 order mismatch:\n{out}"
        )

        # (2) Nested DO twice in a row
        out = run_do_until("DO OUTER2", "ONE_TXT_MARKER")
        assert out.count("Current user: 2") == 2 and out.rindex("Current user: 2") < out.index("ONE_TXT_MARKER"), (
            f"{name} DO OUTER2 mismatch:\n{out}"
        )

        # (3) DO X\VER (chained command after DO)
        out = run_do_until("DO X\\VER", "BDOS=0x0022", prompts=1)
        assert "ONE_TXT_MARKER" in out and out.index("ONE_TXT_MARKER") < out.index("BDOS=0x0022"), (
            f"{name} DO X\\VER order mismatch:\n{out}"
        )

        # (4) UG4 interactive DELETE inside a .DO file
        for fname in ("UD1.TMP", "UD2.TMP", "UD3.TMP"):
            with open(os.path.join(drv_a, fname), "wb") as f:
                f.write(b"tmp\r\n")
        run_do_until("DO UG4DEL", "ONE_TXT_MARKER")
        assert not os.path.exists(os.path.join(drv_a, "UD1.TMP")) and not os.path.exists(os.path.join(drv_a, "UD2.TMP")), (
            f"{name} DO UG4DEL did not delete UD1/UD2"
        )
        assert os.path.exists(os.path.join(drv_a, "UD3.TMP")), f"{name} DO UG4DEL deleted UD3.TMP!"

        # (5) y/n prompt inside a .DO file
        for fname in ("YN1.TMP", "YN2.TMP"):
            with open(os.path.join(drv_a, fname), "wb") as f:
                f.write(b"yn\r\n")
        run_do_until("DO YNJOB", "ONE_TXT_MARKER")
        assert not os.path.exists(os.path.join(drv_a, "YN1.TMP")), f"{name} DO YNJOB did not delete YN1.TMP"
        assert os.path.exists(os.path.join(drv_a, "YN2.TMP")), f"{name} DO YNJOB deleted YN2.TMP!"
        run_cmd(qemu_proc, buf, "DELETE UD3.TMP", "0A}", 8.0, name)
        run_cmd(qemu_proc, buf, "DELETE YN2.TMP", "0A}", 8.0, name)

        # (6) Multi-record .DO file (> 1400 bytes / > 11 records)
        out = run_do_until("DO LONG", "ONE_TXT_MARKER", timeout_s=30.0)
        assert "Current user: 7" in out and out.index("Current user: 7") < out.index("ONE_TXT_MARKER"), (
            f"{name} DO LONG failed:\n{out[-1000:]}"
        )

        # (7) Wrong command in inner .DO cancels both inner and outer .DO files
        out = run_do_until("DO BADOUT", "NOSUCH <-- Command not found", prompts=1)
        assert "ONE_TXT_MARKER" not in out, f"{name} DO BADOUT did not cancel remaining commands:\n{out}"

        # (8) Ctrl-C (\x03 and \x13\x03) sent while nested .DO file is running cancels inner and outer .DO files
        wdo_start = len(buf)
        qemu_proc.stdin.write(b"DO WAITOUT\r")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, wdo_start, "LINE 0000:", 12.0, name)
        qemu_proc.stdin.write(b"\x03")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, wdo_start, "^C", 15.0, name)
        c_pos = buf.index(b"^C", wdo_start) + 2
        wait_for_since(qemu_proc, buf, c_pos, "0A}", 8.0, name)
        wdo_out = buf[wdo_start:].decode("utf-8", errors="replace")
        assert "ONE_TXT_MARKER" not in wdo_out, (
            f"{name} DO bare Ctrl-C did not cancel inner/outer DO:\n{wdo_out[-800:]}"
        )

        wdo2_start = len(buf)
        qemu_proc.stdin.write(b"DO WAITOUT\r")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, wdo2_start, "LINE 0000:", 12.0, name)
        qemu_proc.stdin.write(b"\x13\x03")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, wdo2_start, "^C", 8.0, name)
        c2_pos = buf.index(b"^C", wdo2_start) + 2
        wait_for_since(qemu_proc, buf, c2_pos, "0A}", 8.0, name)
        wdo2_out = buf[wdo2_start:].decode("utf-8", errors="replace")
        assert "BIG_TXT_END_MARKER" not in wdo2_out and "ONE_TXT_MARKER" not in wdo2_out, (
            f"{name} DO Ctrl-S+Ctrl-C did not abort and cancel inner/outer DO:\n{wdo2_out[-800:]}"
        )

        # (9) .DO file without trailing CR/LF (standalone and chained with \VER)
        run_do_until("DO NOCRLF", "ONE_TXT_MARKER", prompts=1)
        out = run_do_until("DO NOCRLF2\\VER", "BDOS=0x0022", prompts=1)
        assert "Current user: 4" in out and out.index("Current user: 4") < out.index("BDOS=0x0022"), (
            f"{name} DO NOCRLF2\\VER mismatch:\n{out}"
        )

        # (10) Parameterized DO with {1}, {2}, {3,default}, "" empty arg, quoted arg, and .DO$ auto-delete
        out = run_do_until('DO PARAM ONE.TXT ""', "PARAM.DO$")
        assert "ONE_TXT_MARKER" in out and "Current user: 0" in out and "BDOS=0x0022" in out, (
            f"{name} DO PARAM mismatch:\n{out}"
        )
        assert not os.path.exists(os.path.join(drv_a, "PARAM.DO$")), f"{name} PARAM.DO$ not auto-deleted"

        out = run_do_until('DO PARAM2 "" "TYPE ONE.TXT"', "PARAM2.DO$")
        assert out.count("ONE_TXT_MARKER") == 2, f"{name} DO PARAM2 mismatch:\n{out}"
        assert not os.path.exists(os.path.join(drv_a, "PARAM2.DO$")), f"{name} PARAM2.DO$ not auto-deleted"

        out = run_cmd(qemu_proc, buf, "DO NOSUCH", "0A}", 8.0, name)
        assert "Unable to activate DO file" in out, f"{name} DO NOSUCH error missing:\n{out}"

        with open(os.path.join(drv_b, "BX.DO"), "wb") as f:
            f.write(b"TYPE ONE.TXT\r\n")
        run_do_until("DO B:BX", "ONE_TXT_MARKER")
        os.remove(os.path.join(drv_b, "BX.DO"))

        # (11) Tail-recursive DO LOOP (no trailing CR/LF) runs >= 25 rounds (>17) without stack overflow
        with open(os.path.join(drv_a, "LOOP.DO"), "wb") as f:
            f.write(b"VER\r\nDO LOOP")
        loop_start = len(buf)
        qemu_proc.stdin.write(b"DO LOOP\r")
        qemu_proc.stdin.flush()
        t_loop = time.monotonic()
        while time.monotonic() - t_loop < 30.0:
            try:
                chunk = qemu_proc.stdout.read(4096)
                if chunk:
                    buf.extend(chunk)
            except BlockingIOError:
                pass
            loop_text = buf[loop_start:].decode("utf-8", errors="replace")
            if "*** KERNEL PANIC ***" in loop_text or "[TRAP]" in loop_text:
                raise RuntimeError(f"{name}: kernel panic/trap during DO LOOP:\n{loop_text[-1000:]}")
            if "Unable to activate DO file" in loop_text:
                raise RuntimeError(f"{name}: DO LOOP failed with Unable to activate DO file:\n{loop_text[-1000:]}")
            if loop_text.count("TurboDOS-Zig") >= 25:
                break
            if qemu_proc.poll() is not None:
                raise RuntimeError(f"{name}: QEMU exited prematurely during DO LOOP")
            time.sleep(0.01)
        else:
            raise RuntimeError(f"{name}: timed out waiting for 25 rounds of DO LOOP")
        qemu_proc.stdin.write(b"\x03")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, loop_start, "^C", 10.0, name)
        loop_c_pos = buf.index(b"^C", loop_start) + 2
        wait_for_since(qemu_proc, buf, loop_c_pos, "0A}", 8.0, name)
        loop_out = buf[loop_start:].decode("utf-8", errors="replace")
        assert loop_out.count("TurboDOS-Zig") >= 25, f"{name} DO LOOP count < 25:\n{loop_out[-800:]}"
        assert "Unable to activate DO file" not in loop_out, f"{name} DO LOOP hit activation error:\n{loop_out[-800:]}"

        # (12) Parameterized DO B:BXARG creates B:BXARG.DO$ (not A:), switches to USER 3, and
        #      DELETE 0B:BXARG.DO$ cleans up B:; also verify user-prefixed DELETE directly.
        with open(os.path.join(drv_b, "BXARG.DO"), "wb") as f:
            f.write(b"TYPE {1}\r\nUSER 3\r\nVER\r\n")
        out = run_do_until("DO B:BXARG ONE.TXT", "BXARG.DO$", prompt="3A}")
        assert "ONE_TXT_MARKER" in out and "BDOS=0x0022" in out, f"{name} DO B:BXARG mismatch:\n{out}"
        assert not os.path.exists(os.path.join(drv_a, "BXARG.DO$")), f"{name} stray BXARG.DO$ created on A:"
        assert not os.path.exists(os.path.join(drv_b, "BXARG.DO$")), f"{name} BXARG.DO$ not deleted from B:"

        with open(os.path.join(drv_b, "DELUSR.TMP"), "wb") as f:
            f.write(b"user0\r\n")
        out = run_cmd(qemu_proc, buf, "DELETE 0B:DELUSR.TMP", "3A}", 8.0, name)
        assert "DELUSR.TMP" in out and not os.path.exists(os.path.join(drv_b, "DELUSR.TMP")), (
            f"{name} DELETE 0B:DELUSR.TMP from USER 3 failed:\n{out}"
        )
        run_cmd(qemu_proc, buf, "0:", "0A}", 8.0, name)

        os.makedirs(os.path.join(drv_b, "3"), exist_ok=True)
        with open(os.path.join(drv_b, "3", "DELUSR3.TMP"), "wb") as f:
            f.write(b"user3\r\n")
        out = run_cmd(qemu_proc, buf, "DELETE 3B:DELUSR3.TMP", "0A}", 8.0, name)
        assert "DELUSR3.TMP" in out and not os.path.exists(os.path.join(drv_b, "3", "DELUSR3.TMP")), (
            f"{name} DELETE 3B:DELUSR3.TMP from USER 0 failed:\n{out}"
        )
        os.remove(os.path.join(drv_b, "BXARG.DO"))

        for df in ("ONE.TXT", "INNER.DO", "OUTER1.DO", "OUTER2.DO", "X.DO", "UG4DEL.DO",
                   "YNJOB.DO", "LONG.DO", "BADIN.DO", "BADOUT.DO", "WAITIN.DO", "WAITOUT.DO",
                   "NOCRLF.DO", "NOCRLF2.DO", "PARAM.DO", "PARAM2.DO", "LOOP.DO"):
            os.remove(os.path.join(drv_a, df))
        print(f"  [{name}] DOMGR & DO (all 12 scenarios) PASS")

        # 11. Bare Ctrl-D at empty prompt does NOT shut down; SHUTDOWN command shuts down cleanly.
        ctrl_d_start = len(buf)
        qemu_proc.stdin.write(b"\x04\r")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, ctrl_d_start, "0A}", 5.0, name)
        assert qemu_proc.poll() is None, f"{name}: bare Ctrl-D unexpectedly shut down shell!"

        qemu_proc.stdin.write(b"SHUTDOWN\r")
        qemu_proc.stdin.flush()
        os.set_blocking(qemu_proc.stdout.fileno(), True)
        rest, _ = qemu_proc.communicate(timeout=5.0)
        if rest:
            buf.extend(rest)
        if qemu_proc.returncode != 0:
            raise RuntimeError(f"{name}: QEMU exited with code {qemu_proc.returncode}\n{buf.decode('utf-8', errors='replace')}")
        assert "Shutting down." in buf.decode("utf-8", errors="replace")

        print(f"{name} Step 1.5 PASS (all shell commands + wildcard DELETE + Ctrl-S/Ctrl-Q/Ctrl-C + 650B paste + SHUTDOWN, exit=0)")
    finally:
        if qemu_proc is not None and qemu_proc.poll() is None:
            qemu_proc.kill()
            qemu_proc.wait(timeout=2)
        if tdfsd_proc.poll() is None:
            tdfsd_proc.terminate()
            tdfsd_proc.wait(timeout=3.0)
        if not tdfsd_log.closed:
            tdfsd_log.close()

    # Verify DATE SET actually sent T-9 (CL=9, USR_TFN=0x20) with entered 30 Dec 26 14:30:05 bytes.
    frames = parse_trace_data_frames(trace_path)
    rx_msgs = [msg for direction, _, l, msg in frames if direction == "R" and l == len(msg)]
    t9_msgs = [
        m for m in rx_msgs
        if len(m) == 19 and m[0] == 19 and (m[10] & 0x80) == 0 and (m[18] & 0x20) != 0 and m[12] == 9
    ]
    assert len(t9_msgs) == 1, f"{name}: expected 1 T-9 message in trace, got {len(t9_msgs)}"
    t9 = t9_msgs[0]
    tdos_days = t9[16] | (t9[17] << 8)
    cpm_days = (tdos_days - 0x2ACE) & 0xFFFF
    assert cpm_days == 17896, f"{name}: T-9 cpm_days={cpm_days} != 17896 (30 Dec 26)"
    assert t9[15] == 14 and t9[14] == 30 and t9[13] == 5, (
        f"{name}: T-9 time mismatch: hour={t9[15]} min={t9[14]} sec={t9[13]}"
    )
    print(f"  [{name}] DATE SET T-9 trace verified (cpm_days={cpm_days}, 14:30:05)")
PYEOF

echo "=== [11/12] Running Step 1.6 U-mode programs test (RV64 & RV32, SPIN_SECONDS=${SPIN_SECONDS:-10}) ==="

python3 - "${TMP_DIR}" "${TDFSD_BIN}" "${RV64_ELF}" "${RV32_ELF}" "${SPIN_SECONDS:-10}" <<'PYEOF'
import os
import shutil
import socket
import subprocess
import sys
import time

tmp_dir, tdfsd_bin, rv64_elf, rv32_elf, spin_s = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5])

def alloc_free_port(kind):
    with socket.socket(socket.AF_INET, kind) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]

rv32_bios_args = []
if not os.path.exists("/usr/share/qemu/opensbi-riscv32-generic-fw_dynamic.bin"):
    deb_fw = "/usr/lib/riscv32-linux-gnu/opensbi/generic/fw_dynamic.bin"
    if os.path.exists(deb_fw):
        rv32_bios_args = ["-bios", deb_fw]

def wait_for_since(proc, buf, start_idx, needle, timeout_s, label):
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

def run_cmd(proc, buf, cmd_str, prompt="0A}", timeout_s=12.0, label="shell"):
    start = len(buf)
    proc.stdin.write(cmd_str.encode("ascii") + b"\r")
    proc.stdin.flush()
    return wait_for_since(proc, buf, start, prompt, timeout_s, f"{label} ({cmd_str})")

cases = [
    ("RV64", "qemu-system-riscv64", [], rv64_elf, os.path.join(tmp_dir, "progs_rv64"), "R64", "52:54:00:00:04:07"),
    ("RV32", "qemu-system-riscv32", rv32_bios_args, rv32_elf, os.path.join(tmp_dir, "progs_rv32"), "R32", "52:54:00:00:04:08"),
]

for name, qemu_bin, extra_args, elf_path, prog_dir, ext, mac in cases:
    print(f"--- Running Step 1.6 U-mode programs test on {name} ---")
    work_dir = os.path.join(tmp_dir, f"prog_{name.lower()}")
    sys_dir = os.path.join(work_dir, "sys")
    drv_a = os.path.join(work_dir, "A")
    os.makedirs(sys_dir, exist_ok=True)
    os.makedirs(drv_a, exist_ok=True)

    for fname in os.listdir(prog_dir):
        dst = os.path.join(drv_a, fname)
        shutil.copy2(os.path.join(prog_dir, fname), dst)
        if fname.startswith("USER."):
            os.setxattr(dst, "user.turbodos.attr", b"\x10")
    with open(os.path.join(drv_a, "LOCKME.TXT"), "wb") as f:
        f.write(b"Record 0 data for OPENFILE lock cleanup test.\r\n")
    with open(os.path.join(drv_a, "ONE.TXT"), "wb") as f:
        f.write(b"Single record for EOFCHECK test.\r\n")
    with open(os.path.join(drv_a, "LOCKEX.TXT"), "wb") as f:
        f.write(b"Record 0 data for OPENEXIT lock cleanup test.\r\n")
    with open(os.path.join(drv_a, "LOCKFL.TXT"), "wb") as f:
        f.write(b"Record 0 data for OPENFLT lock cleanup test.\r\n")

    tcp_port = alloc_free_port(socket.SOCK_STREAM)
    tdfsd_udp = alloc_free_port(socket.SOCK_DGRAM)
    qemu_udp = alloc_free_port(socket.SOCK_DGRAM)
    while qemu_udp == tdfsd_udp:
        qemu_udp = alloc_free_port(socket.SOCK_DGRAM)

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

    tdfsd_log = open(log_path, "wb")
    tdfsd_proc = subprocess.Popen(
        [tdfsd_bin, "-v", "-c", conf_path],
        stdout=tdfsd_log,
        stderr=subprocess.STDOUT,
    )
    qemu_proc = None
    try:
        time.sleep(0.15)
        if tdfsd_proc.poll() is not None:
            tdfsd_log.close()
            raise RuntimeError(f"private tdfsd exited early ({tdfsd_proc.returncode})")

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

        wait_for_since(qemu_proc, buf, 0, "0A}", 15.0, name)

        # 1. HELLO with command tail
        out = run_cmd(qemu_proc, buf, "HELLO WORLD 123", "0A}", 12.0, name)
        assert f"HELLO from U-mode {name}!" in out, f"{name} HELLO greeting missing:\n{out}"
        assert "TAIL[10]: WORLD 123" in out, f"{name} HELLO tail missing:\n{out}"
        print(f"  [{name}] HELLO.{ext} PASS")

        # 2. FPCHECK run 1 & run 2 (proving f0/fcsr cleared cleanly between runs)
        for run_idx in (1, 2):
            out = run_cmd(qemu_proc, buf, "FPCHECK", "0A}", 12.0, name)
            assert "FP_INIT_OK" in out, f"{name} FPCHECK run {run_idx} initial FP state dirty:\n{out}"
            assert "FP_CALC=7283185" in out, f"{name} FPCHECK run {run_idx} math wrong:\n{out}"
        print(f"  [{name}] FPCHECK.{ext} x2 PASS")

        # 3. NULLFLT (NULL pointer dereference caught in U-mode, returns to 0A})
        out = run_cmd(qemu_proc, buf, "NULLFLT", "0A}", 12.0, name)
        assert "NULLFLT_START" in out, f"{name} NULLFLT did not start:\n{out}"
        assert "NULLFLT_UNEXPECTED" not in out, f"{name} NULLFLT did not fault!\n{out}"
        assert "scause=0x" in out and "sepc=0x" in out and "stval=0x0" in out, f"{name} NULLFLT fault info missing:\n{out}"
        print(f"  [{name}] NULLFLT.{ext} PASS")

        # 4. SPIN (endless loop keeps link alive for SPIN_SECONDS, aborted via 0x13 0x03)
        spin_start = len(buf)
        qemu_proc.stdin.write(b"SPIN\r")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, spin_start, "SPINNING", 12.0, name)
        print(f"  [{name}] SPIN.{ext} running for {spin_s}s while checking tdfsd link...")
        time.sleep(spin_s)
        assert tdfsd_proc.poll() is None, f"{name} private tdfsd died during spin"
        qemu_proc.stdin.write(b"\x13\x03")
        qemu_proc.stdin.flush()
        spin_out = wait_for_since(qemu_proc, buf, spin_start, "0A}", 8.0, name)
        assert "^C" in spin_out, f"{name} SPIN missing ^C:\n{spin_out}"
        # Verify tdfsd link is immediately responsive after spin
        out = run_cmd(qemu_proc, buf, f"DIR H*.{ext}", "0A}", 8.0, name)
        assert f"  HELLO.{ext}" in out, f"{name} DIR after SPIN failed:\n{out}"
        print(f"  [{name}] SPIN.{ext} ({spin_s}s + abort + link alive) PASS")

        # 5. WAITKEY (blocked in C-1 C_READ, aborted via 0x13 0x03)
        wk_start = len(buf)
        qemu_proc.stdin.write(b"WAITKEY\r")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, wk_start, "WAITING_KEY", 12.0, name)
        qemu_proc.stdin.write(b"\x13\x03")
        qemu_proc.stdin.flush()
        wk_out = wait_for_since(qemu_proc, buf, wk_start, "0A}", 8.0, name)
        assert "^C" in wk_out and "GOT_KEY=" not in wk_out, f"{name} WAITKEY abort failed:\n{wk_out}"
        print(f"  [{name}] WAITKEY.{ext} PASS")

        # 6. OPENFILE (opens & locks LOCKME.TXT, aborted via 0x13 0x03, then DELETE LOCKME.TXT succeeds)
        of_start = len(buf)
        qemu_proc.stdin.write(b"OPENFILE\r")
        qemu_proc.stdin.flush()
        wait_for_since(qemu_proc, buf, of_start, "OPEN_AND_LOCKED", 12.0, name)
        qemu_proc.stdin.write(b"\x13\x03")
        qemu_proc.stdin.flush()
        of_out = wait_for_since(qemu_proc, buf, of_start, "0A}", 8.0, name)
        assert "^C" in of_out, f"{name} OPENFILE abort failed:\n{of_out}"
        del_out = run_cmd(qemu_proc, buf, "DELETE LOCKME.TXT", "0A}", 8.0, name)
        assert "File not found" not in del_out, f"{name} DELETE LOCKME.TXT failed:\n{del_out}"
        assert not os.path.exists(os.path.join(drv_a, "LOCKME.TXT")), f"{name} LOCKME.TXT still exists on host (T-0 lock leak?)"
        print(f"  [{name}] OPENFILE.{ext} + T-0 lock cleanup PASS")

        # 7. BADPTR (C-9, C-15, C-26 with NULL, kernel, and wraparound pointers refused)
        out = run_cmd(qemu_proc, buf, "BADPTR", "0A}", 12.0, name)
        assert "BADPTR_FAIL" not in out, f"{name} BADPTR failed:\n{out}"
        assert "BADPTR_VALID_C9" in out and "BADPTR_PASS" in out, f"{name} BADPTR missing pass marker:\n{out}"
        print(f"  [{name}] BADPTR.{ext} PASS")

        # 8. EOFCHECK (C-20 EOF must NOT overwrite user DMA buffer)
        out = run_cmd(qemu_proc, buf, "EOFCHECK", "0A}", 12.0, name)
        assert "EOFCHECK_FAIL" not in out, f"{name} EOFCHECK failed:\n{out}"
        assert "EOFCHECK_PASS" in out, f"{name} EOFCHECK missing pass marker:\n{out}"
        print(f"  [{name}] EOFCHECK.{ext} PASS")

        # 9. USRCHK (C-32 user=5 + 5000B C-9 string + USRSAV restores prompt to 0A})
        out = run_cmd(qemu_proc, buf, "USRCHK", "0A}", 15.0, name)
        assert "USRCHK_FAIL" not in out, f"{name} USRCHK failed:\n{out}"
        expected_5000 = "USR5000:" + "".join(chr(ord("A") + (i % 26)) for i in range(8, 4992)) + ":END5000"
        assert len(expected_5000) == 5000
        assert expected_5000 in out, f"{name} USRCHK 5000-byte C-9 string truncated or corrupted!\nlen={len(out)}"
        assert "USRCHK_PASS" in out, f"{name} USRCHK missing pass marker:\n{out}"
        assert "5A}" not in out, f"{name} USRCHK leaked user=5 to shell prompt!\n{out}"
        user_out = run_cmd(qemu_proc, buf, "USER", "0A}", 8.0, name)
        assert "Current user: 0" in user_out, f"{name} USRCHK did not restore session user to 0:\n{user_out}"
        print(f"  [{name}] USRCHK.{ext} (5000B C-9 + USRSAV -> 0A}}) PASS")

        # 10. OPENEXIT (open & lock LOCKEX.TXT, normal ECALL 0 exit -> DELETE succeeds)
        out = run_cmd(qemu_proc, buf, "OPENEXIT", "0A}", 12.0, name)
        assert "OPENEXIT_" not in out and "OPEN_EXIT_OK" in out, f"{name} OPENEXIT failed:\n{out}"
        del_out = run_cmd(qemu_proc, buf, "DELETE LOCKEX.TXT", "0A}", 8.0, name)
        assert "File not found" not in del_out, f"{name} DELETE LOCKEX.TXT failed:\n{del_out}"
        assert not os.path.exists(os.path.join(drv_a, "LOCKEX.TXT")), f"{name} LOCKEX.TXT still exists on host!"
        print(f"  [{name}] OPENEXIT.{ext} + T-0 lock cleanup PASS")

        # 11. OPENFLT (open & lock LOCKFL.TXT, fault on VA 0 -> DELETE succeeds)
        out = run_cmd(qemu_proc, buf, "OPENFLT", "0A}", 12.0, name)
        assert "OPENFLT_OPEN_FAIL" not in out and "OPENFLT_LOCK_FAIL" not in out and "OPENFLT_UNEXPECTED" not in out, f"{name} OPENFLT failed:\n{out}"
        assert "OPEN_FLT_OK" in out and "scause=0x" in out and "stval=0x0" in out, f"{name} OPENFLT missing marker or fault info:\n{out}"
        del_out = run_cmd(qemu_proc, buf, "DELETE LOCKFL.TXT", "0A}", 8.0, name)
        assert "File not found" not in del_out, f"{name} DELETE LOCKFL.TXT failed:\n{del_out}"
        assert not os.path.exists(os.path.join(drv_a, "LOCKFL.TXT")), f"{name} LOCKFL.TXT still exists on host!"
        print(f"  [{name}] OPENFLT.{ext} + T-0 lock cleanup PASS")

        # 12. FILDAT (C-102 F_TIMEDATE non-zero stamp on tdfsd user 0, 0xFF on missing/wildcard)
        out = run_cmd(qemu_proc, buf, "FILDAT", "0A}", 12.0, name)
        assert "FILDAT_FAIL" not in out and "FILDAT_PASS" in out, f"{name} FILDAT failed:\n{out}"
        print(f"  [{name}] FILDAT.{ext} (C-102 F_TIMEDATE) PASS")

        # 13. Clean shutdown via SHUTDOWN command
        qemu_proc.stdin.write(b"SHUTDOWN\r")
        qemu_proc.stdin.flush()
        os.set_blocking(qemu_proc.stdout.fileno(), True)
        rest, _ = qemu_proc.communicate(timeout=5.0)
        if rest:
            buf.extend(rest)
        if qemu_proc.returncode != 0:
            raise RuntimeError(f"{name}: QEMU exited with code {qemu_proc.returncode}\n{buf.decode('utf-8', errors='replace')}")

        tdfsd_proc.terminate()
        tdfsd_proc.wait(timeout=3.0)
        tdfsd_log.close()
        with open(log_path, "r", errors="replace") as lf:
            log_text = lf.read()
        if "timed out" in log_text.lower() or "crashed" in log_text.lower():
            raise RuntimeError(f"{name} tdfsd logged link drop during Step 1.6 test:\n{log_text}")

        print(f"{name} Step 1.6 PASS (all 12 programs + link alive + cleanup, exit=0)")
    finally:
        if qemu_proc is not None and qemu_proc.poll() is None:
            qemu_proc.kill()
            qemu_proc.wait(timeout=2)
        if tdfsd_proc.poll() is None:
            tdfsd_proc.terminate()
            tdfsd_proc.wait(timeout=3.0)
        if not tdfsd_log.closed:
            tdfsd_log.close()
PYEOF

echo "=== [12/12] Running Step 1.7 C stress test (STRESRV) & post-link par tool test (RV64 & RV32) ==="
cat > "${TMP_DIR}/patched.par" <<'EOF'
AUTUSR = 0x82
COMPAT = 0x80
SRHDRV = 0xFF
ATNCHR = 0x13
DEFDID = (0x0101)
NMBCKT = 1
CKTAST = (0x0100),(CKTDRA)
DSKAST = 0x80,(0x0101)
         0x81,(0x0101)
PTRAST = 0x80,(0x0101)
QUEAST = 0x80,(0x0101)
TPAMB = 12
EOF

cat > "${TMP_DIR}/bad_par_key.par" <<'EOF'
BOGUS_PAR_KEY = 1
TPAMB = 12
EOF

cat > "${TMP_DIR}/bad_par_tpamb.par" <<'EOF'
CKTAST = (0x0100),(CKTDRA)
TPAMB = 2045
EOF

if (cd "${ROOT}" && "${ZIG}" build par -- "${RV64_ELF}" "${TMP_DIR}/bad_par_key.par" -o "${TMP_DIR}/bad_out.elf" >"${TMP_DIR}/par_bad1.log" 2>&1); then
    echo "ERROR: Expected zig build par to reject unknown .PAR key, but it succeeded!" >&2
    exit 1
fi
grep -qi "UnknownParKey" "${TMP_DIR}/par_bad1.log" || {
    echo "ERROR: Unexpected par tool error for unknown key:" >&2
    cat "${TMP_DIR}/par_bad1.log" >&2
    exit 1
}

if (cd "${ROOT}" && "${ZIG}" build par -- "${RV64_ELF}" "${TMP_DIR}/bad_par_tpamb.par" -o "${TMP_DIR}/bad_out.elf" >"${TMP_DIR}/par_bad2.log" 2>&1); then
    echo "ERROR: Expected zig build par to reject TPAMB=2045, but it succeeded!" >&2
    exit 1
fi
grep -qi "InvalidTpamb" "${TMP_DIR}/par_bad2.log" || {
    echo "ERROR: Unexpected par tool error for TPAMB=2045:" >&2
    cat "${TMP_DIR}/par_bad2.log" >&2
    exit 1
}
echo "Negative test PASS: zig build par rejects invalid .PAR files."

(cd "${ROOT}" && "${ZIG}" build par -- "${RV64_ELF}" "${TMP_DIR}/patched.par" -o "${TMP_DIR}/tdos-rv64-patched.elf")
(cd "${ROOT}" && "${ZIG}" build par -- "${RV32_ELF}" "${TMP_DIR}/patched.par" -o "${TMP_DIR}/tdos-rv32-patched.elf")

python3 - "${TMP_DIR}" "${TDFSD_BIN}" "${RV64_ELF}" "${RV32_ELF}" "${TMP_DIR}/tdos-rv64-patched.elf" "${TMP_DIR}/tdos-rv32-patched.elf" <<'PYEOF'
import os
import shutil
import socket
import subprocess
import sys
import time

tmp_dir, tdfsd_bin, rv64_elf, rv32_elf, rv64_patched, rv32_patched = sys.argv[1:7]

def alloc_free_port(kind):
    with socket.socket(socket.AF_INET, kind) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]

rv32_bios_args = []
if not os.path.exists("/usr/share/qemu/opensbi-riscv32-generic-fw_dynamic.bin"):
    deb_fw = "/usr/lib/riscv32-linux-gnu/opensbi/generic/fw_dynamic.bin"
    if os.path.exists(deb_fw):
        rv32_bios_args = ["-bios", deb_fw]

def wait_for_since(proc, buf, start_idx, needle, timeout_s, label):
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

def run_cmd(proc, buf, cmd_str, prompt, timeout_s, label):
    start = len(buf)
    proc.stdin.write(cmd_str.encode("ascii") + b"\r")
    proc.stdin.flush()
    return wait_for_since(proc, buf, start, prompt, timeout_s, f"{label} ({cmd_str})")

def start_tdfsd(work_dir, prog_dir, tcp_port, tdfsd_udp):
    sys_dir = os.path.join(work_dir, "sys")
    drv_a = os.path.join(work_dir, "A")
    os.makedirs(sys_dir, exist_ok=True)
    os.makedirs(drv_a, exist_ok=True)
    for fname in os.listdir(prog_dir):
        dst = os.path.join(drv_a, fname)
        shutil.copy2(os.path.join(prog_dir, fname), dst)
        if fname.startswith("USER."):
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
    p = subprocess.Popen([tdfsd_bin, "-v", "-c", conf_path], stdout=log_f, stderr=subprocess.STDOUT)
    time.sleep(0.15)
    if p.poll() is not None:
        log_f.close()
        raise RuntimeError(f"private tdfsd exited early ({p.returncode})")
    return p, log_f, drv_a

# Part A: STRESRV FAULT + STRESRV ALPHA 42 on RV64 & RV32
stresrv_cases = [
    ("RV64", "qemu-system-riscv64", [], rv64_elf, os.path.join(tmp_dir, "progs_rv64"), "R64", "52:54:00:00:04:09"),
    ("RV32", "qemu-system-riscv32", rv32_bios_args, rv32_elf, os.path.join(tmp_dir, "progs_rv32"), "R32", "52:54:00:00:04:0A"),
]

for name, qemu_bin, extra_args, elf_path, prog_dir, ext, mac in stresrv_cases:
    print(f"--- Running Step 1.7 STRESRV.{ext} on {name} ---")
    work_dir = os.path.join(tmp_dir, f"stresrv_{name.lower()}")
    tcp_port = alloc_free_port(socket.SOCK_STREAM)
    tdfsd_udp = alloc_free_port(socket.SOCK_DGRAM)
    qemu_udp = alloc_free_port(socket.SOCK_DGRAM)
    while qemu_udp == tdfsd_udp:
        qemu_udp = alloc_free_port(socket.SOCK_DGRAM)

    tdfsd_proc, tdfsd_log, drv_a = start_tdfsd(work_dir, prog_dir, tcp_port, tdfsd_udp)
    qemu_proc = None
    try:
        cmd = [
            qemu_bin, "-machine", "virt", "-m", "128", "-nographic",
            "-global", "virtio-mmio.force-legacy=false", *extra_args,
            "-kernel", elf_path,
            "-netdev", f"dgram,id=n0,local.type=inet,local.host=127.0.0.1,local.port={qemu_udp},remote.type=inet,remote.host=127.0.0.1,remote.port={tdfsd_udp}",
            "-device", f"virtio-net-device,netdev=n0,mac={mac}",
        ]
        qemu_proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        os.set_blocking(qemu_proc.stdout.fileno(), False)
        buf = bytearray()

        wait_for_since(qemu_proc, buf, 0, "0A}", 15.0, name)

        out = run_cmd(qemu_proc, buf, "STRESRV FAULT", "0A}", 15.0, name)
        assert "STRESRV_FAULT_START" in out, f"{name} STRESRV FAULT did not start:\n{out}"
        assert "STRESRV_FAIL" not in out, f"{name} STRESRV FAULT did not trap:\n{out}"
        assert "scause=0x" in out and "sepc=0x" in out and "stval=0x0" in out, f"{name} STRESRV FAULT missing fault details:\n{out}"
        print(f"  [{name}] STRESRV.{ext} FAULT recovery PASS")

        out = run_cmd(qemu_proc, buf, "STRESRV ALPHA 42", "0A}", 25.0, name)
        assert "STRESRV_FAIL" not in out, f"{name} STRESRV ALPHA 42 failed:\n{out}"
        for marker in (
            "STRESRV [1/5] args PASS",
            "STRESRV [2/5] stdio/dir PASS",
            "STRESRV [3/5] malloc/calloc/realloc/free PASS",
            "STRESRV [4/5] setjmp/longjmp (int + double) PASS",
            "STRESRV [5/5] T-41 FATDIR PASS",
            "STRESRV_PASS",
        ):
            assert marker in out, f"{name} missing {marker!r}:\n{out}"
        assert not os.path.exists(os.path.join(drv_a, "ST1.DAT")), f"{name} ST1.DAT not deleted"
        assert not os.path.exists(os.path.join(drv_a, "STDIR")), f"{name} STDIR not deleted"
        print(f"  [{name}] STRESRV.{ext} ALPHA 42 PASS")

        qemu_proc.stdin.write(b"SHUTDOWN\r")
        qemu_proc.stdin.flush()
        os.set_blocking(qemu_proc.stdout.fileno(), True)
        rest, _ = qemu_proc.communicate(timeout=5.0)
        if rest:
            buf.extend(rest)
        if qemu_proc.returncode != 0:
            raise RuntimeError(f"{name}: QEMU exited with code {qemu_proc.returncode}")
    finally:
        if qemu_proc is not None and qemu_proc.poll() is None:
            qemu_proc.kill()
            qemu_proc.wait(timeout=2)
        if tdfsd_proc.poll() is None:
            tdfsd_proc.terminate()
            tdfsd_proc.wait(timeout=3.0)
        if not tdfsd_log.closed:
            tdfsd_log.close()

# Part B: Boot par-stamped ELFs without rebuilding and verify TPAMB=12, AUTUSR=0x82, prompt 2A}
par_cases = [
    ("RV64-PAR", "qemu-system-riscv64", [], rv64_patched, os.path.join(tmp_dir, "progs_rv64"), "52:54:00:00:04:0B"),
    ("RV32-PAR", "qemu-system-riscv32", rv32_bios_args, rv32_patched, os.path.join(tmp_dir, "progs_rv32"), "52:54:00:00:04:0C"),
]

for name, qemu_bin, extra_args, elf_path, prog_dir, mac in par_cases:
    print(f"--- Booting par-stamped ELF {name} ---")
    work_dir = os.path.join(tmp_dir, f"par_{name.lower()}")
    tcp_port = alloc_free_port(socket.SOCK_STREAM)
    tdfsd_udp = alloc_free_port(socket.SOCK_DGRAM)
    qemu_udp = alloc_free_port(socket.SOCK_DGRAM)
    while qemu_udp == tdfsd_udp:
        qemu_udp = alloc_free_port(socket.SOCK_DGRAM)

    tdfsd_proc, tdfsd_log, _ = start_tdfsd(work_dir, prog_dir, tcp_port, tdfsd_udp)
    qemu_proc = None
    try:
        cmd = [
            qemu_bin, "-machine", "virt", "-m", "128", "-nographic",
            "-global", "virtio-mmio.force-legacy=false", *extra_args,
            "-kernel", elf_path,
            "-netdev", f"dgram,id=n0,local.type=inet,local.host=127.0.0.1,local.port={qemu_udp},remote.type=inet,remote.host=127.0.0.1,remote.port={tdfsd_udp}",
            "-device", f"virtio-net-device,netdev=n0,mac={mac}",
        ]
        qemu_proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        os.set_blocking(qemu_proc.stdout.fileno(), False)
        buf = bytearray()

        boot_text = wait_for_since(qemu_proc, buf, 0, "2A}", 15.0, name)
        expected_par_line = ".tdos_par: magic=TDPR ver=1 DEFDID=0x0101 TPAMB=12 NMBCKT=1 CKTAST[0]=(0x0100, cktvio) AUTUSR=0x82"
        assert expected_par_line in boot_text, f"{name} missing stamped .tdos_par sign-on:\n{boot_text}"

        user_out = run_cmd(qemu_proc, buf, "USER", "2A}", 8.0, name)
        assert "Current user: 2" in user_out, f"{name} unexpected USER output:\n{user_out}"
        run_cmd(qemu_proc, buf, "USER 0", "0A}", 8.0, name)

        out = run_cmd(qemu_proc, buf, "STRESRV ALPHA 42", "0A}", 25.0, name)
        assert "STRESRV_PASS" in out and "STRESRV_FAIL" not in out, f"{name} STRESRV on patched TPAMB=12 failed:\n{out}"

        qemu_proc.stdin.write(b"SHUTDOWN\r")
        qemu_proc.stdin.flush()
        os.set_blocking(qemu_proc.stdout.fileno(), True)
        rest, _ = qemu_proc.communicate(timeout=5.0)
        if rest:
            buf.extend(rest)
        if qemu_proc.returncode != 0:
            raise RuntimeError(f"{name}: QEMU exited with code {qemu_proc.returncode}")
        print(f"  [{name}] stamped ELF (TPAMB=12, AUTUSR=0x82 -> 2A}}, STRESRV_PASS) PASS")
    finally:
        if qemu_proc is not None and qemu_proc.poll() is None:
            qemu_proc.kill()
            qemu_proc.wait(timeout=2)
        if tdfsd_proc.poll() is None:
            tdfsd_proc.terminate()
            tdfsd_proc.wait(timeout=3.0)
        if not tdfsd_log.closed:
            tdfsd_log.close()
PYEOF

echo "=== All Step 1.1..1.7 checks passed ==="
