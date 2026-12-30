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
import struct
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

ENV_WITH_SBIN = os.environ.copy()
ENV_WITH_SBIN["PATH"] = ENV_WITH_SBIN.get("PATH", "") + ":/sbin:/usr/sbin"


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
    for name in ("SETATTN", "RAW8TST", "SPIN", "VER", "USER", "SHUTDOWN"):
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
        # 0) Early-boot typeahead preservation: send `USER 5\r` immediately after the
        #    early boot banner (while kmain is initializing conmgr/attachUart/link_v3,
        #    before 0A} prompt) and verify every byte reaches the shell -> 5A}.
        sess.wait_for(b"TurboDOS-Zig 0.1", timeout=25.0)
        sess.proc.stdin.write(b"USER 5\r")
        sess.proc.stdin.flush()
        boot_out = sess.wait_for(b"5A}", timeout=25.0).decode("latin1", "replace")
        assert "0A}" in boot_out, f"{label}: missing initial 0A}} prompt before 5A}}:\n{boot_out}"
        sess.run_cmd("0:", expect_prompt=b"0A}")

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


def run_tool(cmd: list[str]) -> subprocess.CompletedProcess:
    res = subprocess.run(cmd, env=ENV_WITH_SBIN, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if res.returncode != 0:
        raise RuntimeError(
            f"Command {cmd} failed (rc={res.returncode}):\n"
            f"{res.stdout.decode('latin1', 'replace')}\n{res.stderr.decode('latin1', 'replace')}"
        )
    return res


def fsck_fat_clean(img_path: str, step: str) -> None:
    res = subprocess.run(
        ["fsck.fat", "-n", "-v", img_path],
        env=ENV_WITH_SBIN, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    out = res.stdout.decode("latin1", "replace") + res.stderr.decode("latin1", "replace")
    if res.returncode != 0 or "Leaving filesystem unchanged" in out:
        raise RuntimeError(f"fsck.fat FAILED [{step}] (rc={res.returncode}):\n{out}")


def run_raw_disk_error_rv64(tmp: str) -> None:
    """Verifies diskErrorPrompt auto-aborts and drains trailing RX in program raw_8bit mode,
    while preserving interactive [Retry, Ignore, Abort] under session-only SETATTN RAW."""
    gen_path = os.path.join(tmp, "RV64RAWFAT.GEN")
    par_path = os.path.join(tmp, "RV64RAWFAT.PAR")
    prefix = os.path.join(tmp, "out_RV64RAWFAT")
    with open(gen_path, "w") as f:
        f.write("ARCH_RV64\nPLAT_QEMU_VIRT\nSTDSLAVE\nCONUART\nCKTVIO\nDISK_VIRTIO\nVFS_FAT32\n")
    with open(par_path, "w") as f:
        f.write(
            "AUTUSR = 0x80\nCOMPAT = 0x80\nSRHDRV = 0xFF\nATNCHR = 0x13\n"
            "DEFDID = (0x0101)\nNMBCKT = 1\nCKTAST = (0x0100),(CKTDRA)\n"
            "DSKAST = 0x80,(0x0101), 0x00,(0x0000)\n"
            "PTRAST = 0x80,(0x0101)\nQUEAST = 0x80,(0x0101)\nTPAMB = 16\n"
        )
    subprocess.run([ZIG, "build", f"-Dgen={gen_path}", "-p", prefix], cwd=ROOT, check=True)
    bin_dir = os.path.join(prefix, "bin")
    elf = os.path.join(bin_dir, "tdos-rv64.elf")

    drive_a = os.path.join(tmp, "rawfat_driveA")
    os.makedirs(drive_a, exist_ok=True)
    for name in ("SETATTN", "RAW8TST", "COPY", "TYPE", "DELETE", "VER", "SHUTDOWN"):
        shutil.copy(os.path.join(bin_dir, f"{name}.R64"), os.path.join(drive_a, f"{name}.R64"))
    with open(os.path.join(drive_a, "EXACT.BIN"), "wb") as f:
        f.write(b"Manual copy payload for SETATTN RAW prompt test\r\n")

    # FAT16 B: with KEEP.TXT on cluster 2; inject persistent write error on cluster 3 (first sector).
    img_b = os.path.join(tmp, "rawfat_b.img")
    with open(img_b, "wb") as f:
        f.truncate(8 * 1024 * 1024)
    run_tool(["mkfs.fat", "-F", "16", "-s", "2", "-n", "RAWERR16", img_b])
    keep_src = os.path.join(tmp, "KEEP.TXT")
    with open(keep_src, "wb") as f:
        f.write(b"KEEP_SAFE_123\r\n")
    run_tool(["mcopy", "-o", "-i", img_b, keep_src, "::KEEP.TXT"])

    with open(img_b, "rb") as f:
        bpb = f.read(512)
    spc = bpb[13]
    rsvd = struct.unpack_from("<H", bpb, 14)[0]
    nfats = bpb[16]
    root_ents = struct.unpack_from("<H", bpb, 17)[0]
    fat_sz = struct.unpack_from("<H", bpb, 22)[0]
    root_secs = (root_ents * 32 + 511) // 512
    data_start = rsvd + nfats * fat_sz + root_secs
    bad_data_lba1 = data_start + spc      # Cluster 3 (RECV.BIN)
    bad_data_lba2 = data_start + 2 * spc  # Cluster 4 (MANUAL.BIN after hint advances)

    blkdbg_cfg = os.path.join(tmp, "rawfat_werr.conf")
    with open(blkdbg_cfg, "w") as f:
        f.write(
            "[inject-error]\n"
            'event = "none"\n'
            'iotype = "write"\n'
            'errno = "5"\n'
            f'sector = "{bad_data_lba1}"\n\n'
            "[inject-error]\n"
            'event = "none"\n'
            'iotype = "write"\n'
            'errno = "5"\n'
            f'sector = "{bad_data_lba2}"\n'
        )

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "RAWFAT")
    qemu_cmd = [
        "qemu-system-riscv64", "-machine", "virt", "-m", "128",
        "-display", "none", "-monitor", "none", "-serial", "stdio",
        "-global", "virtio-mmio.force-legacy=false", "-kernel", elf,
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:08:09",
        "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file=blkdebug:{blkdbg_cfg}:{img_b}",
        "-device", "virtio-blk-device,drive=d0",
    ]

    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)

        # Case A: RAW8TST RECV enables program raw_8bit, writes 512B to B:RECV.BIN while
        # trailing binary bytes containing 'I', 'VER\r', 'DELETE B:KEEP.TXT\r' keep arriving.
        # Must auto-abort (NEVER accept 'I'!) and drain trailing bytes (NEVER execute VER/DELETE!).
        poison_chunk = b"IIII\rVER\rDELETE B:KEEP.TXT\rRRRR\x13"
        payload_512 = (poison_chunk * 20)[:512]
        trailing_burst = b"I\rVER\rDELETE B:KEEP.TXT\r\x13I\rVER\r"

        sess.proc.stdin.write(b"RAW8TST RECV\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"RECV_READY\r\n", timeout=15.0)
        sess.proc.stdin.write(payload_512 + trailing_burst)
        sess.proc.stdin.flush()

        # Auto-abort waits 1s quiet period then returns cleanly to 0A}.
        abort_out = sess.wait_for(b"0A}", timeout=20.0).decode("latin1", "replace")
        assert "Write Error, Drive B," in abort_out, f"Missing Write Error message:\n{abort_out}"
        assert "RECV_DONE" not in abort_out, f"RAW8TST RECV unexpectedly succeeded (prompt took 'I'!):\n{abort_out}"
        assert "TurboDOS-Zig" not in abort_out, f"Trailing file data ran VER at shell prompt:\n{abort_out}"
        assert "KEEP.TXT" not in abort_out, f"Trailing file data ran DELETE at shell prompt:\n{abort_out}"

        out = sess.run_cmd("SETATTN")
        assert "Attention: ON (0x13 ^S), Raw 8-bit: OFF" in out, f"program_mode not restored after disk abort:\n{out}"
        out = sess.run_cmd("TYPE B:KEEP.TXT")
        assert "KEEP_SAFE_123" in out, f"KEEP.TXT missing or modified:\n{out}"
        fsck_fat_clean(img_b, "after RAW8TST RECV auto-abort")

        # Case B: Session-only SETATTN RAW (no program_mode override) MUST still prompt interactively!
        out = sess.run_cmd("SETATTN RAW")
        assert "Attention: OFF (0x13 ^S), Raw 8-bit: ON" in out, f"SETATTN RAW failed:\n{out}"
        sess.proc.stdin.write(b"COPY A:EXACT.BIN B:MANUAL.BIN ;N\r")
        sess.proc.stdin.flush()
        p_out = sess.wait_for(b"[Retry, Ignore, Abort] ", timeout=15.0).decode("latin1", "replace")
        assert "Write Error, Drive B," in p_out, f"SETATTN RAW did not prompt interactively:\n{p_out}"
        # Confirm it waits for operator input rather than auto-aborting.
        time.sleep(0.3)
        fd = sess.proc.stdout.fileno()
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            sess.buf.extend(os.read(fd, 4096))
        assert b"0A}" not in sess.buf, f"SETATTN RAW unexpectedly auto-aborted without operator input: {bytes(sess.buf)!r}"
        sess.proc.stdin.write(b"A")
        sess.proc.stdin.flush()
        after = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "copied to" not in after, f"COPY unexpectedly succeeded after Abort:\n{after}"

        sess.run_cmd("SETATTN ON")
        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    fsck_fat_clean(img_b, "final after SHUTDOWN")
    print("RV64 raw-mode disk error auto-abort + quiet RX drain + SETATTN RAW interactive prompt PASS")


def main() -> int:
    if not os.path.exists(TDFSD_BIN):
        raise RuntimeError(f"tdfsd binary not found at {TDFSD_BIN} (set TDFSD_BIN)")
    with tempfile.TemporaryDirectory(prefix="tdos-raw8-") as tmp:
        run_arch(tmp, "RV64", "sys/RV64SLV.GEN", "tdos-rv64.elf", "R64", False, "qemu-system-riscv64", [], "52:54:00:00:08:01")
        run_arch(tmp, "RV32", "sys/RV32SLV.GEN", "tdos-rv32.elf", "R32", False, "qemu-system-riscv32", rv32_bios_args(), "52:54:00:00:08:02")
        run_arch(tmp, "X64", "sys/X64SLV.GEN", "tdos-x64.elf", "X64", True, "qemu-system-x86_64", [], "52:54:00:00:08:03")
        run_raw_disk_error_rv64(tmp)
    print("ALL STEP S1 (8-BIT CONSOLE PASSTHROUGH & VTERM) TESTS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
