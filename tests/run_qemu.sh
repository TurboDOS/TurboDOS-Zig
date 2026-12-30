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

echo "=== [1/6] Running host unit tests (sysgen_par & memmgr) ==="
(cd "${ROOT}" && "${ZIG}" build test)

echo "=== [2/6] Running negative .GEN / .PAR build checks ==="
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

echo "=== [3/6] Building normal RV64 and RV32 kernels & verifying .tdos_par / sizes ==="
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV64SLV.GEN)
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV32SLV.GEN)

RV64_ELF="${ROOT}/zig-out/bin/tdos-rv64.elf"
RV32_ELF="${ROOT}/zig-out/bin/tdos-rv32.elf"

readelf -S "${RV64_ELF}" | grep -q "\.tdos_par" || { echo "ERROR: .tdos_par missing in RV64 ELF" >&2; exit 1; }
readelf -S "${RV32_ELF}" | grep -q "\.tdos_par" || { echo "ERROR: .tdos_par missing in RV32 ELF" >&2; exit 1; }
ls -l "${RV64_ELF}" "${RV32_ELF}"
size "${RV64_ELF}" "${RV32_ELF}"

echo "=== [4/6] Running Step 1.1 QEMU boot + UART IRQ echo test (RV64 & RV32) ==="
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

echo "=== [5/6] Building -Dtest_dspchr=true RV64 and RV32 kernels ==="
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV64SLV.GEN -Dtest_dspchr=true)
cp "${RV64_ELF}" "${TMP_DIR}/tdos-rv64-dspchr.elf"
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV32SLV.GEN -Dtest_dspchr=true)
cp "${RV32_ELF}" "${TMP_DIR}/tdos-rv32-dspchr.elf"

# Restore normal kernels in zig-out/bin/
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV64SLV.GEN)
(cd "${ROOT}" && "${ZIG}" build -Dgen=sys/RV32SLV.GEN)

echo "=== [6/6] Running Step 1.2 dispatcher self-test in QEMU (RV64 & RV32) ==="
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

echo "=== All Step 1.1 & Step 1.2 checks passed ==="
