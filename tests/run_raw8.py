#!/usr/bin/env python3
"""Step S1 (8-bit console passthrough & VTerm) end-to-end QEMU test across RV64, RV32, and x86-64.

Uses raw QEMU stdio (`-display none -monitor none -serial stdio`, NOT `-nographic`
which intercepts Ctrl-A `0x01` as the QEMU monitor escape) so all 256 byte values
`0x00..0xFF` travel unmodified between the host test harness and the guest UART:

1. `SETATTN` initial status reports `Attention: ON (0x13 ^S), Raw 8-bit: OFF`.
2. `RAW8TST LOOP`: enters `program_mode` (`atn_enable=false, raw_8bit=true`) via
   local `T-41 "CONCTL  "`, receives ALL 256 byte values `0x00..0xFF` (specifically
   including `0x00`, `0x01`, `0x03`, `0x04`, `0x0C`, `0x0D`, `0x0A`, `0x13` ATNCHR,
   `0xFD`, `0xFE`, `0xFF`) in a single 256-byte burst via `C-3` (`RCIFCN`), echoes
   them verbatim via `C-4` (`RCOFCN`), and exits WITHOUT manually clearing `program_mode`.
3. Normal-exit auto-restore: `SETATTN` shows `Attention: ON` again, and running `SPIN`
   followed by `ATNCHR` (`0x13`) -> bell (`0x07`) -> `Ctrl-C` (`0x03`) aborts cleanly.
4. Crash/fault auto-restore: `RAW8TST FAULT` disables attention in `program_mode` and
   triggers a U-mode NULL store fault; `endProgramCleanup()` restores `ATNCHR`, verified
   via `SETATTN` and `SPIN` + `0x13`/`0x03` abort.
5. Session persistence (`SETATTN OFF` / `SETATTN ON`): `SETATTN OFF` persists across
   commands; `RAW8TST SESSION` transfers `0x13, 0x03, 0x00, 0xFF` without setting
   `program_mode`; `SETATTN ON` restores `ATNCHR` (verified via `SPIN` + `0x13`/`0x03`).
6. `RAW8TST TX256`: verifies `C-4` (`RCOFCN`) transmits all 256 bytes `0x00..0xFF`
   unmodified on TX.
"""

import os
import select
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ZIG = os.path.join(ROOT, ".tools", "zig")
EXTRA_X64 = shlex.split(os.environ.get("QEMU_X64_ARGS", ""))
TDFSD_BIN = os.environ.get("TDFSD_BIN", os.path.join(ROOT, "..", "turbodos-lab", "tdfsd", "tdfsd"))
if not os.path.exists(TDFSD_BIN):
    alt = os.path.join(ROOT, "..", "tdfsd", "tdfsd")
    if os.path.exists(alt):
        TDFSD_BIN = alt


def free_port(kind: int) -> int:
    with socket.socket(socket.AF_INET, kind) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def rv32_bios_args() -> list[str]:
    if not os.path.exists("/usr/share/qemu/opensbi-riscv32-generic-fw_dynamic.bin"):
        deb_fw = "/usr/lib/riscv32-linux-gnu/opensbi/generic/fw_dynamic.bin"
        if os.path.exists(deb_fw):
            return ["-bios", deb_fw]
    return []


class QemuSession:
    def __init__(self, qemu_cmd: list[str], tdfsd_proc: subprocess.Popen):
        self.tdfsd = tdfsd_proc
        self.proc = subprocess.Popen(
            qemu_cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
        )
        self.buf = bytearray()

    def close(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        if self.tdfsd.poll() is None:
            self.tdfsd.terminate()
            try:
                self.tdfsd.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.tdfsd.kill()

    def _read_more(self, deadline: float) -> None:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise TimeoutError()
        fd = self.proc.stdout.fileno()
        r, _, _ = select.select([fd], [], [], min(0.25, rem))
        if r:
            chunk = os.read(fd, 4096)
            if not chunk:
                err = self.proc.stderr.read().decode("latin1", "replace")
                raise RuntimeError(
                    f"QEMU EOF; buffered={self.buf!r}\nstderr:\n{err}"
                )
            self.buf.extend(chunk)

    def wait_for(self, needle: bytes, timeout: float = 25.0) -> bytes:
        deadline = time.monotonic() + timeout
        while True:
            idx = self.buf.find(needle)
            if idx != -1:
                end = idx + len(needle)
                out = bytes(self.buf[:end])
                del self.buf[:end]
                return out
            try:
                self._read_more(deadline)
            except TimeoutError:
                err = ""
                if self.proc.poll() is not None:
                    err = self.proc.stderr.read().decode("latin1", "replace")
                raise RuntimeError(
                    f"Timeout waiting for {needle!r}; buffered={bytes(self.buf)!r}\nstderr:\n{err}"
                )

    def read_exact(self, n: int, timeout: float = 15.0) -> bytes:
        deadline = time.monotonic() + timeout
        while len(self.buf) < n:
            try:
                self._read_more(deadline)
            except TimeoutError:
                raise RuntimeError(
                    f"Timeout reading {n} bytes (got {len(self.buf)}): {bytes(self.buf)!r}"
                )
        out = bytes(self.buf[:n])
        del self.buf[:n]
        return out

    def run_cmd(self, cmd: str, expect_prompt: bytes = b"0A}", timeout: float = 20.0) -> str:
        self.proc.stdin.write(cmd.encode("ascii") + b"\r")
        self.proc.stdin.flush()
        return self.wait_for(expect_prompt, timeout=timeout).decode("latin1", "replace")


def start_tdfsd(tmp: str, drive_a: str, tag: str) -> tuple[subprocess.Popen, int, int]:
    tcp_port = free_port(socket.SOCK_STREAM)
    tdfsd_udp = free_port(socket.SOCK_DGRAM)
    qemu_udp = free_port(socket.SOCK_DGRAM)
    conf_path = os.path.join(tmp, f"{tag}_tdfsd.conf")
    nodes_path = os.path.join(tmp, f"{tag}_nodes")
    with open(conf_path, "w") as f:
        f.write(
            f"listen = 127.0.0.1:{tcp_port}\n"
            "node = 0x0101\n"
            f"sysdir = {drive_a}\n"
            "suffix = V\n"
            f"drive A = {drive_a}\n"
            f"ether = udp:127.0.0.1:{tdfsd_udp}\n"
            "mac = 02:00:54:44:46:53\n"
            "assign = 0x0120-0x01FE\n"
            f"nodefile = {nodes_path}\n"
        )
    proc = subprocess.Popen([TDFSD_BIN, "-c", conf_path], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    time.sleep(0.25)
    if proc.poll() is not None:
        out = proc.stdout.read().decode("latin1", "replace")
        raise RuntimeError(f"tdfsd failed to start:\n{out}")
    return proc, tdfsd_udp, qemu_udp


def assert_spin_atn_abort(sess: QemuSession, label: str, stage: str) -> None:
    """Runs SPIN and verifies ATNCHR (0x13) -> BEL (0x07) -> Ctrl-C (0x03) aborts cleanly."""
    sess.proc.stdin.write(b"SPIN\r")
    sess.proc.stdin.flush()
    sess.wait_for(b"SPINNING", timeout=15.0)
    time.sleep(0.05)
    sess.proc.stdin.write(b"\x13")
    sess.proc.stdin.flush()
    sess.wait_for(b"\x07", timeout=10.0)
    sess.proc.stdin.write(b"\x03")
    sess.proc.stdin.flush()
    out = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
    assert "^C" in out, f"{label} [{stage}]: SPIN did not print ^C on ATNCHR+Ctrl-C:\n{out}"


def run_arch(
    tmp: str,
    label: str,
    gen_file: str,
    elf_name: str,
    ext: str,
    is_x64: bool,
    qemu_bin: str,
    extra_qemu: list[str],
    mac: str,
) -> None:
    prefix = os.path.join(tmp, f"out_{label}")
    subprocess.run([ZIG, "build", f"-Dgen={gen_file}", "-p", prefix], cwd=ROOT, check=True)
    bin_dir = os.path.join(prefix, "bin")
    elf = os.path.join(bin_dir, elf_name)

    drive_a = os.path.join(tmp, f"{label}_driveA")
    os.makedirs(drive_a, exist_ok=True)
    for name in ("SETATTN", "RAW8TST", "SPIN", "VER", "SHUTDOWN"):
        shutil.copy(os.path.join(bin_dir, f"{name}.{ext}"), os.path.join(drive_a, f"{name}.{ext}"))

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, label)
    net_dev = "virtio-net-pci" if is_x64 else "virtio-net-device"

    # Use `-display none -monitor none -serial stdio` so QEMU does NOT intercept 0x01 (Ctrl-A)!
    if is_x64:
        qemu_cmd = [
            qemu_bin, "-no-reboot", *EXTRA_X64, "-m", "128",
            "-display", "none", "-monitor", "none", "-serial", "stdio",
            "-kernel", elf,
        ]
    else:
        qemu_cmd = [
            qemu_bin, "-machine", "virt", "-m", "128",
            "-display", "none", "-monitor", "none", "-serial", "stdio",
            *extra_qemu, "-global", "virtio-mmio.force-legacy=false",
            "-kernel", elf,
        ]
    qemu_cmd += [
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", f"{net_dev},netdev=n0,mac={mac}",
    ]

    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)

        # 1) Initial SETATTN status
        out = sess.run_cmd("SETATTN")
        assert "Attention: ON (0x13 ^S), Raw 8-bit: OFF" in out, f"{label}: bad initial SETATTN:\n{out}"

        # 2) All 256 byte values 0x00..0xFF loopback in a single burst via C-3 / C-4
        all_256 = bytes(range(256))
        sess.proc.stdin.write(b"RAW8TST LOOP\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"RAW8_READY\r\n", timeout=15.0)
        sess.proc.stdin.write(all_256)
        sess.proc.stdin.flush()
        echoed = sess.read_exact(256, timeout=15.0)
        if echoed != all_256:
            diffs = [(i, all_256[i], echoed[i]) for i in range(256) if all_256[i] != echoed[i]]
            raise AssertionError(f"{label}: 256-byte loopback mismatch (first diffs={diffs[:10]})")
        done_out = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "RAW8_DONE" in done_out and "RAW8TST_FAIL" not in done_out, f"{label}: RAW8TST LOOP failed:\n{done_out}"

        # 3) Normal-exit auto-restore of ATNCHR
        out = sess.run_cmd("SETATTN")
        assert "Attention: ON (0x13 ^S), Raw 8-bit: OFF" in out, f"{label}: program_mode not restored on exit:\n{out}"
        assert_spin_atn_abort(sess, label, "after normal exit")

        # 4) Crash/fault auto-restore of ATNCHR
        out = sess.run_cmd("RAW8TST FAULT")
        assert "RAW8_FAULTING" in out, f"{label}: RAW8TST FAULT did not start:\n{out}"
        out = sess.run_cmd("SETATTN")
        assert "Attention: ON (0x13 ^S), Raw 8-bit: OFF" in out, f"{label}: program_mode not restored on fault:\n{out}"
        assert_spin_atn_abort(sess, label, "after U-mode fault")

        # 5) SETATTN OFF persists across commands; RAW8TST SESSION transfers 0x13/0x03/0x00/0xFF; SETATTN ON restores
        out = sess.run_cmd("SETATTN OFF")
        assert "Attention: OFF (0x13 ^S), Raw 8-bit: OFF" in out, f"{label}: SETATTN OFF failed:\n{out}"
        out = sess.run_cmd("SETATTN")
        assert "Attention: OFF (0x13 ^S), Raw 8-bit: OFF" in out, f"{label}: SETATTN OFF did not persist:\n{out}"

        sess_payload = bytes([0x13, 0x03, 0x00, 0xFF])
        sess.proc.stdin.write(b"RAW8TST SESSION\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"SESS8_READY\r\n", timeout=15.0)
        sess.proc.stdin.write(sess_payload)
        sess.proc.stdin.flush()
        got_sess = sess.read_exact(4, timeout=15.0)
        assert got_sess == sess_payload, f"{label}: SESSION echo mismatch: {got_sess!r} vs {sess_payload!r}"
        s_done = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "SESS8_DONE" in s_done and "RAW8TST_FAIL" not in s_done, f"{label}: RAW8TST SESSION failed:\n{s_done}"

        out = sess.run_cmd("SETATTN ON")
        assert "Attention: ON (0x13 ^S), Raw 8-bit: OFF" in out, f"{label}: SETATTN ON failed:\n{out}"
        assert_spin_atn_abort(sess, label, "after SETATTN ON")

        # 6) C-4 RCOFCN TX of all 256 bytes 0x00..0xFF verbatim
        sess.proc.stdin.write(b"RAW8TST TX256\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"TX256:", timeout=15.0)
        tx_got = sess.read_exact(256, timeout=15.0)
        if tx_got != all_256:
            diffs = [(i, all_256[i], tx_got[i]) for i in range(256) if all_256[i] != tx_got[i]]
            raise AssertionError(f"{label}: TX256 mismatch (first diffs={diffs[:10]})")
        end_out = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert ":END" in end_out, f"{label}: TX256 missing :END:\n{end_out}"

        # Clean shutdown
        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    print(f"{label} Step S1 (all-256B raw 8-bit RX/TX, exit/fault auto-restore, SETATTN ON/OFF) PASS")


def main() -> int:
    if not os.path.exists(TDFSD_BIN):
        raise RuntimeError(f"tdfsd binary not found at {TDFSD_BIN} (set TDFSD_BIN)")
    with tempfile.TemporaryDirectory(prefix="tdos-raw8-") as tmp:
        run_arch(tmp, "RV64", "sys/RV64SLV.GEN", "tdos-rv64.elf", "R64", False, "qemu-system-riscv64", [], "52:54:00:00:08:01")
        run_arch(tmp, "RV32", "sys/RV32SLV.GEN", "tdos-rv32.elf", "R32", False, "qemu-system-riscv32", rv32_bios_args(), "52:54:00:00:08:02")
        run_arch(tmp, "X64", "sys/X64SLV.GEN", "tdos-x64.elf", "X64", True, "qemu-system-x86_64", [], "52:54:00:00:08:03")
    print("ALL STEP S1 (8-BIT CONSOLE PASSTHROUGH & VTERM) TESTS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
