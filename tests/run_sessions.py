#!/usr/bin/env python3
"""Phase 3 Step 4 (Multi-Session) end-to-end QEMU test across RV64, RV32, and x86-64.

Tests on each architecture:
1. SESSION listing, spawn, UART focus switch, independent shell state (USER, drive,
   local FAT32 CWD, and SETATTN 0x1B vs 0x13).
2. Concurrent U-mode MMU + FP/SSE isolation via SESTST MEMFP in two sessions.
3A. Remote tdfsd (A:) open file & C-42 record lock survival across SESSION END and
    U-mode NULL fault cleanup.
3B. Local FAT32 (B:) open file & C-42 record lock survival across SESSION END and
    open-handle sequential write survival (SESTST FATWRITE).
4. Hung raw-mode recovery via SESSION END and refusal to end the last active session.
5. Attention keys: Ctrl-S and a digit (switch) or L (list), at the prompt and
   while a program computes, prints or waits for a server.
6. Clean SHUTDOWN + Linux `fsck.fat -n -v` verification on B:.
"""

import os
import re
import select
import shlex
import shutil
import signal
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

FAT32_PART_LBA = 2048
FAT32_PART_OFF = FAT32_PART_LBA * 512


def has_longname() -> bool:
    """tdfsd knows the requests for files with long names."""
    with open(TDFSD_BIN, "rb") as f:
        return b"LONGNAME" in f.read()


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


def run_tool(cmd: list[str], input_bytes: bytes | None = None) -> subprocess.CompletedProcess:
    res = subprocess.run(
        cmd,
        input=input_bytes,
        env=ENV_WITH_SBIN,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if res.returncode != 0:
        raise RuntimeError(
            f"Command {cmd} failed (rc={res.returncode}):\n"
            f"{res.stdout.decode('latin1', 'replace')}\n{res.stderr.decode('latin1', 'replace')}"
        )
    return res


def fsck_fat(img_path: str, label: str, step: str, part_offset: int = 0) -> None:
    """Runs Linux `fsck.fat -n -v` and asserts zero errors and zero filesystem warnings."""
    check_path = img_path
    tmp_part = None
    try:
        if part_offset > 0:
            fd, tmp_part = tempfile.mkstemp(prefix="fsck_part_", suffix=".img")
            os.close(fd)
            with open(img_path, "rb") as src, open(tmp_part, "wb") as dst:
                src.seek(part_offset)
                shutil.copyfileobj(src, dst)
            check_path = tmp_part

        res = subprocess.run(
            ["fsck.fat", "-n", "-v", check_path],
            env=ENV_WITH_SBIN,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        out = res.stdout.decode("latin1", "replace") + res.stderr.decode("latin1", "replace")
        bad_markers = (
            "Differences between boot sector",
            "Dirty bit is set",
            "Orphaned long file name",
            "Long filename fragment",
            "Free cluster summary wrong",
            "Truncating file",
            "Leaving filesystem unchanged",
            "FATs differ",
            "Circular cluster chain",
            "Reclaimed ",
            "Unclaimed ",
            "Wrong checksum",
        )
        bad_hits = [m for m in bad_markers if m in out]
        if res.returncode != 0 or bad_hits:
            raise RuntimeError(
                f"{label} [{step}] fsck.fat FAILED (rc={res.returncode}, hits={bad_hits}):\n{out}"
            )
    finally:
        if tmp_part and os.path.exists(tmp_part):
            os.unlink(tmp_part)


def make_par(dskast_lines: str, tpamb: int = 16) -> str:
    return (
        "AUTUSR = 0x80\n"
        "COMPAT = 0x80\n"
        "SRHDRV = 0xFF\n"
        "ATNCHR = 0x13\n"
        "DEFDID = (0x0101)\n"
        "NMBCKT = 1\n"
        "CKTAST = (0x0100),(CKTDRA)\n"
        f"DSKAST = {dskast_lines}\n"
        "PTRAST = 0x80,(0x0101)\n"
        "QUEAST = 0x80,(0x0101)\n"
        f"TPAMB = {tpamb}\n"
    )


def build_bundle(
    tmp: str,
    name: str,
    arch_mod: str,
    plat_mod: str,
    elf_name: str,
    dskast_lines: str,
    tpamb: int = 16,
) -> tuple[str, str]:
    gen_path = os.path.join(tmp, f"{name}.GEN")
    par_path = os.path.join(tmp, f"{name}.PAR")
    prefix = os.path.join(tmp, f"out_{name}")
    with open(gen_path, "w") as f:
        f.write(
            f"{arch_mod}\n{plat_mod}\nSTDSLAVE\nCONUART\nCKTVIO\nDISK_VIRTIO\nVFS_FAT32\n"
        )
    with open(par_path, "w") as f:
        f.write(make_par(dskast_lines, tpamb=tpamb))
    subprocess.run([ZIG, "build", f"-Dgen={gen_path}", "-p", prefix], cwd=ROOT, check=True)
    bin_dir = os.path.join(prefix, "bin")
    return os.path.join(bin_dir, elf_name), bin_dir


def create_fat32_image(tmp: str, tag: str) -> str:
    fat32_img = os.path.join(tmp, f"{tag}_fat32.img")
    total_mb = 36
    with open(fat32_img, "wb") as f:
        f.truncate(total_mb * 1024 * 1024)
    run_tool(["sfdisk", fat32_img], input_bytes=f"label: dos\n{FAT32_PART_LBA},,c\n".encode("ascii"))
    part_img = os.path.join(tmp, f"{tag}_fat32_part.img")
    with open(part_img, "wb") as f:
        f.truncate(total_mb * 1024 * 1024 - FAT32_PART_OFF)
    run_tool(["mkfs.fat", "-F", "32", "-n", "TDOSSES", part_img])
    run_tool(["mmd", "-i", part_img, "::/SUB1", "::/SUB2"])
    with open(part_img, "rb") as src, open(fat32_img, "r+b") as dst:
        dst.seek(FAT32_PART_OFF)
        shutil.copyfileobj(src, dst)
    os.unlink(part_img)
    fsck_fat(fat32_img, tag, "baseline B: FAT32", FAT32_PART_OFF)
    return fat32_img


class QemuSession:
    def __init__(self, qemu_cmd: list[str], tdfsd_proc: subprocess.Popen):
        self.tdfsd = tdfsd_proc
        self.proc = subprocess.Popen(
            qemu_cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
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

    def wait_for(self, needle: bytes, timeout: float = 25.0) -> bytes:
        deadline = time.monotonic() + timeout
        fd = self.proc.stdout.fileno()
        while True:
            idx = self.buf.find(needle)
            if idx != -1:
                end = idx + len(needle)
                out = bytes(self.buf[:end])
                del self.buf[:end]
                return out
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise RuntimeError(
                    f"Timeout waiting for {needle!r}; buffered:\n{self.buf.decode('latin1', 'replace')}"
                )
            r, _, _ = select.select([fd], [], [], min(0.25, rem))
            if r:
                chunk = os.read(fd, 4096)
                if not chunk:
                    raise RuntimeError(
                        f"QEMU EOF waiting for {needle!r}; buffered:\n{self.buf.decode('latin1', 'replace')}"
                    )
                self.buf.extend(chunk)

    def run_cmd(self, cmd: str, expect_prompt: bytes = b"0A}", timeout: float = 25.0) -> str:
        self.proc.stdin.write(cmd.encode("ascii") + b"\r")
        self.proc.stdin.flush()
        out = self.wait_for(expect_prompt, timeout=timeout)
        return out.decode("latin1", "replace")


def start_tdfsd(tmp: str, drive_a: str, tag: str, extra: str = "") -> tuple[subprocess.Popen, int, int]:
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
            + extra
        )
    proc = subprocess.Popen([TDFSD_BIN, "-c", conf_path], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    time.sleep(0.25)
    if proc.poll() is not None:
        out = proc.stdout.read().decode("latin1", "replace")
        raise RuntimeError(f"tdfsd failed to start:\n{out}")
    return proc, tdfsd_udp, qemu_udp


def populate_remote_a(drive_a: str, bin_dir: str, ext: str) -> None:
    os.makedirs(drive_a, exist_ok=True)
    cmds = [
        "DIR", "TYPE", "CD", "DRIVE", "VER", "USER",
        "SETATTN", "SESSION", "SHUTDOWN", "SESTST",
        "DELETE", "RENAME", "COPY", "SPIN",
    ]
    for name in cmds:
        src = os.path.join(bin_dir, f"{name}.{ext}")
        dst = os.path.join(drive_a, f"{name}.{ext}")
        shutil.copy(src, dst)
        os.setxattr(dst, "user.turbodos.attr", b"\x10")
    with open(os.path.join(drive_a, "ONE.TXT"), "wb") as f:
        f.write(b"PR27 ONE.TXT 128-BYTE PAYLOAD\r\n".ljust(128, b"X"))
    with open(os.path.join(drive_a, "LINES.TXT"), "wb") as f:
        f.write(b"".join(b"LINE %05d OF THE LONG FILE\r\n" % i for i in range(20000)) + b"\x1a")


def pty_read_once(sess: QemuSession, sid: int, ticks: int = 10) -> str:
    out = sess.run_cmd(f"SESTST PTYREAD {sid} {ticks}", expect_prompt=b"[[/PTY]]\r\n0A}")
    start_tag = f"[[PTY:{sid}]]"
    end_tag = "[[/PTY]]"
    i = out.find(start_tag)
    j = out.find(end_tag, i + len(start_tag)) if i != -1 else -1
    assert i != -1 and j != -1, f"Malformed PTYREAD output for session {sid}:\n{out}"
    return out[i + len(start_tag) : j]


def pty_wait(
    sess: QemuSession,
    sid: int,
    needle: str,
    label: str,
    max_rounds: int = 20,
    ticks: int = 10,
) -> str:
    acc = []
    for _ in range(max_rounds):
        acc.append(pty_read_once(sess, sid, ticks=ticks))
        joined = "".join(acc)
        if needle in joined:
            return joined
    raise AssertionError(
        f"{label}: Timeout waiting for {needle!r} on Session {sid} PTY TX; got:\n{''.join(acc)}"
    )


def spawn_session(sess: QemuSession, label: str) -> int:
    out = sess.run_cmd("SESSION NEW")
    m = re.search(r"Session (\d+) started", out)
    assert m is not None, f"{label}: SESSION NEW failed:\n{out}"
    return int(m.group(1))


def assert_session_absent(sess: QemuSession, sid: int, label: str) -> None:
    out = sess.run_cmd("SESSION")
    for ln in out.splitlines():
        parts = ln.split()
        if not parts or parts[0] == "ID" or parts[0].startswith("0A}"):
            continue
        row_id = parts[1] if parts[0] == "*" and len(parts) > 1 else parts[0]
        if row_id.isdigit():
            assert int(row_id) != sid, f"{label}: Session {sid} still listed in SESSION:\n{out}"
            assert "EXIT" not in parts, f"{label}: EXIT state found in SESSION:\n{out}"


def run_attention_keys_test(sess: QemuSession, label: str) -> None:
    """Ctrl-S and then a digit (switch), L (list) or another key."""

    def send(data: bytes) -> None:
        sess.proc.stdin.write(data)
        sess.proc.stdin.flush()

    def expect(needle: bytes, what: str, timeout: float = 5.0) -> str:
        try:
            return sess.wait_for(needle, timeout=timeout).decode("latin1", "replace")
        except RuntimeError as err:
            raise AssertionError(f"{label}: session keys, {what}: {err}") from None

    def expect_quiet(what: str, seconds: float = 0.4) -> None:
        time.sleep(seconds)
        r, _, _ = select.select([sess.proc.stdout.fileno()], [], [], 0)
        if r:
            sess.buf.extend(os.read(sess.proc.stdout.fileno(), 4096))
        assert not sess.buf, f"{label}: session keys, {what}: unexpected output {bytes(sess.buf)!r}"

    assert spawn_session(sess, label) == 2, f"{label}: the lowest free session number is 2"
    pty_wait(sess, 2, "0A}", label)

    # Unused keys only beep, and the request stays open. L lists. Ctrl-Q shows the prompt again.
    send(b"VE")
    expect(b"VE", "echo")
    send(b"\x13")
    expect(b"\x07", "bell")
    for key in (b"D", b"x"):
        send(key)
        expect(b"\x07", f"bell for {key!r}")
    expect_quiet("after unused keys")
    for key in (b"L", b"l"):
        send(key)
        out = expect(b"   2    0   A:  CMD\r\n", "list")
        assert "*  1    0   A:  CMD" in out, f"{label}: list does not mark session 1:\n{out}"
    send(b"\x11")
    expect(b"\r\n0A}VE", "prompt after Ctrl-Q")

    # A missing session: a message, and the keyboard is the program's again.
    for keys in (b"9", b"L3", b"L\x133"):
        send(b"\x13" + keys)
        expect(b"\r\n[No session %c]\r\n0A}VE" % keys[-1:], f"message after {keys!r}")
        send(b"X")
        expect(b"X", f"echo after {keys!r}")
        send(b"\x08")
        expect(b"\x08 \x08", "erase")
    # The session's own number goes back to the program too.
    send(b"\x13L1")
    expect(b"   2    0   A:  CMD\r\n\r\n0A}VE", "own number after the list")
    send(b"X\x08")
    expect(b"X\x08 \x08", "echo after the own number")

    # Switch at the prompt and back: the unfinished line is still there.
    send(b"\x13")
    expect(b"\x07", "bell")
    send(b"2")
    # Its prompt is shown, although `pty_wait` has read it.
    expect(b"[Session 2]\r\n0A}", "switch to 2")
    out = sess.run_cmd("SESSION")
    assert re.search(r"\*\s+2 .*UART", out), f"{label}: session 2 not in front:\n{out}"
    send(b"\x131")
    expect(b"[Session 1]\r\n0A}VE", "back to 1 with its unfinished line")
    # The number after the list, also with Ctrl-S before it, and as a keyboard
    # sends it while Ctrl is still down (0 for a 2).
    for keys in (b"2", b"\x132", b"\0"):
        send(b"\x13")
        expect(b"\x07", "bell")
        send(b"L")
        expect(b"   2    0   A:  CMD\r\n", "list")
        time.sleep(0.1)
        send(keys)
        expect(b"[Session 2]\r\n0A}", f"switch to 2 with {keys!r} after the list")
        assert "TurboDOS-Zig" in sess.run_cmd("VER"), f"{label}: session 2 doesn't take commands"
        send(b"\x13l1")
        expect(b"[Session 1]\r\n0A}VE", "back to 1 after the list")
    send(b"R\r")
    out = expect(b"0A}", "VER in 1")
    assert "TurboDOS-Zig" in out, f"{label}: the line was not kept:\n{out}"

    # A program that only computes runs on in the background.
    send(b"SPIN\r")
    expect(b"SPINNING", "SPIN")
    send(b"\x132")
    expect(b"[Session 2]\r\n0A}", "switch away from SPIN")
    out = sess.run_cmd("SESSION")
    assert re.search(r"\n\s+1 .*USER", out), f"{label}: SPIN does not run on:\n{out}"
    send(b"\x131")
    expect(b"[Session 1]\r\n", "back to SPIN")
    send(b"\x13\x03")
    expect(b"0A}", "abort SPIN")

    # What was typed ahead stays with its session, and is not taken for the key.
    send(b"SESTST MEMFP 1 40\r")
    expect(b"40\r\n", "MEMFP echo")
    time.sleep(0.3)
    send(b"VER\r1\x132")
    expect(b"[Session 2]\r\n", "switch with typed-ahead input")
    send(b"USER\r")
    out = expect(b"0A}USER\r\n", "session 2 usable")
    assert "VER" not in out, f"{label}: typed-ahead input went to session 2:\n{out}"
    expect(b"0A}", "USER in 2")
    pty_done = time.monotonic() + 30
    while True:
        out = sess.run_cmd("SESSION")
        if re.search(r"\n\s+1 .*CMD", out):
            break
        assert time.monotonic() < pty_done, f"{label}: MEMFP did not end:\n{out}"
        time.sleep(0.3)
    time.sleep(0.5)
    send(b"\x131")
    out = expect(b"0A}1", "typed-ahead commands ran in 1")
    assert "TurboDOS-Zig" in out, f"{label}: typed-ahead VER did not run in session 1:\n{out}"
    send(b"\x08")
    expect(b"\x08 \x08", "erase")

    # Leaving a program that prints: nothing of it shows in the other session.
    send(b"TYPE LINES.TXT\r")
    expect(b"LINE 00005", "TYPE")
    send(b"\x132")
    expect(b"[Session 2]\r\n", "switch away from TYPE")
    out = expect(b"0A}", "prompt of 2")
    out += sess.run_cmd("VER")
    assert "LINE" not in out, f"{label}: output of session 1 in session 2:\n{out}"
    send(b"\x131")
    expect(b"[Session 1]\r\n", "back to TYPE")
    send(b"\x13\x03")
    expect(b"0A}", "TYPE ended")
    send(b"\r")
    expect(b"0A}", "prompt of 1")

    # The key works while the session waits for a server that doesn't answer.
    sess.tdfsd.send_signal(signal.SIGSTOP)
    try:
        send(b"DIR A:\r")
        expect(b"DIR A:\r\n", "DIR echo")
        time.sleep(0.3)
        send(b"\x132")
        expect(b"[Session 2]\r\n", "switch away from a waiting program", timeout=3.0)
        send(b"\x131")
        expect(b"[Session 1]\r\n", "back to the waiting program", timeout=3.0)
    finally:
        sess.tdfsd.send_signal(signal.SIGCONT)
    expect(b"0A}", "DIR after the server is back", timeout=30.0)

    # Ctrl-S Ctrl-C while a program is still loading: it doesn't start.
    sess.tdfsd.send_signal(signal.SIGSTOP)
    try:
        send(b"SPIN\r")
        expect(b"SPIN\r\n", "SPIN echo")
        time.sleep(0.3)
        send(b"\x13\x03")
        expect(b"\x07", "bell while loading")
        time.sleep(0.3)
    finally:
        sess.tdfsd.send_signal(signal.SIGCONT)
    out = expect(b"0A}", "abort while loading", timeout=30.0)
    assert "^C" in out and "SPINNING" not in out, f"{label}: abort while loading was lost:\n{out}"
    out = sess.run_cmd("SESSION END 2")
    assert "Session 2 ended" in out, f"{label}: SESSION END 2 failed:\n{out}"
    sess.run_cmd("VER")


def run_arch_suite(
    tmp: str,
    label: str,
    arch_mod: str,
    plat_mod: str,
    elf_name: str,
    ext: str,
    is_x64: bool,
    qemu_bin: str,
    extra_qemu: list[str],
    tpamb: int = 16,
) -> tuple[str, str]:
    dskast = "0x80,(0x0101), 0x00,(0x0000)"
    elf, bin_dir = build_bundle(tmp, f"{label}SES", arch_mod, plat_mod, elf_name, dskast, tpamb=tpamb)
    drive_a = os.path.join(tmp, f"{label}_ses_driveA")
    populate_remote_a(drive_a, bin_dir, ext)
    fat32_img = create_fat32_image(tmp, label)

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, f"{label}_ses")
    net_dev = "virtio-net-pci" if is_x64 else "virtio-net-device"
    blk_dev = "virtio-blk-pci" if is_x64 else "virtio-blk-device"
    mac = "52:54:00:00:08:01" if label == "RV64" else ("52:54:00:00:08:02" if label == "RV32" else "52:54:00:00:08:03")

    if is_x64:
        qemu_cmd = [qemu_bin, "-no-reboot", *EXTRA_X64, "-m", "128M", "-nographic", "-kernel", elf]
    else:
        qemu_cmd = [
            qemu_bin, "-machine", "virt", "-m", "128M", "-nographic",
            *extra_qemu, "-global", "virtio-mmio.force-legacy=false", "-kernel", elf,
        ]
    qemu_cmd += [
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", f"{net_dev},netdev=n0,mac={mac}",
        "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file={fat32_img}",
        "-device", f"{blk_dev},drive=d0",
    ]

    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)

        # --- Test 1: SESSION listing, spawn, UART focus switch, independent shell state ---
        out = sess.run_cmd("SESSION")
        assert "1" in out and "UART" in out, f"{label}: initial SESSION output unexpected:\n{out}"

        out = sess.run_cmd("SESSION NEW")
        assert "Session 2 started" in out, f"{label}: SESSION NEW failed:\n{out}"

        sess.run_cmd("USER 3", expect_prompt=b"3A}")
        sess.run_cmd("B:", expect_prompt=b"B}")
        sess.run_cmd("CD /SUB1", expect_prompt=b"B/SUB1}")
        out = sess.run_cmd("SETATTN 0x1B", expect_prompt=b"B/SUB1}")
        assert "0x1B" in out, f"{label}: SETATTN 0x1B failed:\n{out}"

        sess.proc.stdin.write(b"SESSION SWITCH 2\r")
        sess.proc.stdin.flush()
        sw2 = sess.wait_for(b"Session 2 ready", timeout=20.0).decode("latin1", "replace")
        sw2 += sess.wait_for(b"0A}", timeout=20.0).decode("latin1", "replace")

        out = sess.run_cmd("SETATTN")
        assert "0x13" in out and "0x1B" not in out, f"{label}: Session 2 SETATTN leaked Session 1:\n{out}"

        sess.run_cmd("B:", expect_prompt=b"B}")
        sess.run_cmd("CD /SUB2", expect_prompt=b"B/SUB2}")

        sess.proc.stdin.write(b"SESSION SWITCH 1\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"B/SUB1}", timeout=20.0)

        out = sess.run_cmd("SETATTN", expect_prompt=b"B/SUB1}")
        assert "0x1B" in out, f"{label}: Session 1 SETATTN lost after switch back:\n{out}"
        sess.run_cmd("CD /", expect_prompt=b"B}")
        sess.run_cmd("A:", expect_prompt=b"3A}")
        sess.run_cmd("0:", expect_prompt=b"0A}")
        out = sess.run_cmd("SETATTN 0x13")
        assert "0x13" in out, f"{label}: reset SETATTN 0x13 failed:\n{out}"

        out = sess.run_cmd("SESTST PTY 2 CD /")
        assert "PTY SENT" in out
        pty_wait(sess, 2, "B}", label)
        out = sess.run_cmd("SESTST PTY 2 A:")
        assert "PTY SENT" in out, f"{label}: SESTST PTY 2 A: failed:\n{out}"
        pty_wait(sess, 2, "0A}", label)

        # --- Test 2: Concurrent U-mode MMU + FP/SSE isolation ---
        out = sess.run_cmd("SESTST PTY 2 SESTST MEMFP 2 40")
        assert "PTY SENT" in out
        out = sess.run_cmd("SESTST MEMFP 1 40", timeout=35.0)
        assert "MEMFP 1 OK" in out and "MEMFP 1 FAIL" not in out, f"{label}: Session 1 MEMFP failed:\n{out}"
        p2 = pty_wait(sess, 2, "MEMFP 2 OK", label, max_rounds=20, ticks=10)
        assert "MEMFP 2 FAIL" not in p2, f"{label}: Session 2 MEMFP failed:\n{p2}"
        if "0A}" not in p2:
            pty_wait(sess, 2, "0A}", label)

        # --- Test 3A: Remote tdfsd A: open file & C-42 record lock survival ---
        out = sess.run_cmd("SESTST PTY 2 SESTST LOCK A:LOCK1.DAT 0 HOLD")
        assert "PTY SENT" in out
        pty_wait(sess, 2, "LOCK HELD 0", label)

        out = sess.run_cmd("SESTST LOCK A:LOCK1.DAT 0 TRY")
        assert "LOCK TRY 8" in out, f"{label}: expected LOCK TRY 8 on A:LOCK1.DAT:\n{out}"

        out = sess.run_cmd("SESSION NEW")
        assert "Session 3 started" in out, f"{label}: SESSION NEW 3 failed:\n{out}"
        out = sess.run_cmd("SESTST PTY 3 SESTST LOCK A:LOCK2.DAT 0 HOLD")
        assert "PTY SENT" in out
        pty_wait(sess, 3, "LOCK HELD 0", label)

        out = sess.run_cmd("SESTST LOCK A:LOCK2.DAT 0 TRY")
        assert "LOCK TRY 8" in out, f"{label}: expected LOCK TRY 8 on A:LOCK2.DAT:\n{out}"

        out = sess.run_cmd("SESSION END 3")
        assert "Session 3 ended" in out, f"{label}: SESSION END 3 failed:\n{out}"

        out = sess.run_cmd("SESTST LOCK A:LOCK2.DAT 0 TRY")
        assert "LOCK TRY 0" in out, f"{label}: Session 3 lock not released on A:LOCK2.DAT:\n{out}"
        out = sess.run_cmd("SESTST LOCK A:LOCK1.DAT 0 TRY")
        assert "LOCK TRY 8" in out, f"{label}: Session 2 lock lost after SESSION END 3:\n{out}"

        out = sess.run_cmd("SESSION NEW")
        assert "Session 3 started" in out, f"{label}: second SESSION NEW failed:\n{out}"
        out = sess.run_cmd("SESTST PTY 3 SESTST LOCK A:LOCK2.DAT 0 HOLDFAULT")
        assert "PTY SENT" in out
        p4 = pty_wait(sess, 3, "Program fault:", label)
        if "0A}" not in p4:
            pty_wait(sess, 3, "0A}", label)

        out = sess.run_cmd("SESTST LOCK A:LOCK2.DAT 0 TRY")
        assert "LOCK TRY 0" in out, f"{label}: fault cleanup did not release A:LOCK2.DAT:\n{out}"
        out = sess.run_cmd("SESTST LOCK A:LOCK1.DAT 0 TRY")
        assert "LOCK TRY 8" in out, f"{label}: Session 2 lock lost after Session 3 fault:\n{out}"

        out = sess.run_cmd("SESSION END 3")
        assert "Session 3 ended" in out

        out = sess.run_cmd("SESTST PTYRAW 2 Q")
        assert "PTY SENT" in out
        p2 = pty_wait(sess, 2, "LOCK RELEASED OK", label)
        if "0A}" not in p2:
            pty_wait(sess, 2, "0A}", label)

        out = sess.run_cmd("SESTST LOCK A:LOCK1.DAT 0 TRY")
        assert "LOCK TRY 0" in out, f"{label}: A:LOCK1.DAT lock not released after Q:\n{out}"

        # --- Test 3B: Local FAT32 B: open file & C-42 lock survival + FATWRITE ---
        out = sess.run_cmd("SESTST PTY 2 SESTST LOCK B:FLOCK1.DAT 0 HOLD")
        assert "PTY SENT" in out
        pty_wait(sess, 2, "LOCK HELD 0", label)

        out = sess.run_cmd("SESTST LOCK B:FLOCK1.DAT 0 TRY")
        assert "LOCK TRY 8" in out, f"{label}: expected LOCK TRY 8 on B:FLOCK1.DAT:\n{out}"

        out = sess.run_cmd("SESSION NEW")
        assert "Session 3 started" in out, f"{label}: second SESSION NEW failed:\n{out}"
        out = sess.run_cmd("SESTST PTY 3 SESTST LOCK B:FLOCK2.DAT 0 HOLD")
        assert "PTY SENT" in out
        pty_wait(sess, 3, "LOCK HELD 0", label)

        out = sess.run_cmd("SESTST LOCK B:FLOCK2.DAT 0 TRY")
        assert "LOCK TRY 8" in out, f"{label}: expected LOCK TRY 8 on B:FLOCK2.DAT:\n{out}"

        out = sess.run_cmd("SESSION END 3")
        assert "Session 3 ended" in out

        out = sess.run_cmd("SESTST LOCK B:FLOCK2.DAT 0 TRY")
        assert "LOCK TRY 0" in out, f"{label}: Session 3 lock not released on B:FLOCK2.DAT:\n{out}"
        out = sess.run_cmd("SESTST LOCK B:FLOCK1.DAT 0 TRY")
        assert "LOCK TRY 8" in out, f"{label}: Session 2 lock lost on B:FLOCK1.DAT:\n{out}"

        out = sess.run_cmd("SESTST PTYRAW 2 Q")
        assert "PTY SENT" in out
        p2 = pty_wait(sess, 2, "LOCK RELEASED OK", label)
        if "0A}" not in p2:
            pty_wait(sess, 2, "0A}", label)

        out = sess.run_cmd("SESTST LOCK B:FLOCK1.DAT 0 TRY")
        assert "LOCK TRY 0" in out, f"{label}: B:FLOCK1.DAT lock not released after Q:\n{out}"

        out = sess.run_cmd("SESTST PTY 2 SESTST FATWRITE B:S1FILE.BIN")
        assert "PTY SENT" in out
        pty_wait(sess, 2, "FATWRITE READY", label)

        out = sess.run_cmd("SESSION NEW")
        assert "Session 3 started" in out, f"{label}: second SESSION NEW failed:\n{out}"
        out = sess.run_cmd("SESTST PTY 3 SESTST LOCK B:S1FILE.BIN 1 HOLD")
        assert "PTY SENT" in out
        pty_wait(sess, 3, "LOCK HELD 0", label)

        out = sess.run_cmd("SESSION END 3")
        assert "Session 3 ended" in out

        out = sess.run_cmd("SESTST PTYRAW 2 G")
        assert "PTY SENT" in out
        p2 = pty_wait(sess, 2, "FATWRITE OK", label)
        if "0A}" not in p2:
            pty_wait(sess, 2, "0A}", label)

        # --- Test 4: Hung raw-mode recovery via SESSION END + last-session refusal ---
        out = sess.run_cmd("SESTST PTY 2 SESTST HANGRAW")
        assert "PTY SENT" in out
        pty_wait(sess, 2, "HANGRAW READY", label)

        out = sess.run_cmd("SESSION")
        s2_lines = [ln for ln in out.splitlines() if ln.strip().startswith("2 ") or " 2 " in ln]
        assert any("RAW8" in ln and "USER" in ln for ln in s2_lines), (
            f"{label}: Session 2 did not show RAW8 and USER in SESSION:\n{out}"
        )

        out = sess.run_cmd("SESSION END 2")
        assert "Session 2 ended" in out, f"{label}: SESSION END 2 failed:\n{out}"

        out = sess.run_cmd("SESSION")
        assert any("UART" in ln and ("*  1" in ln or " 1 " in ln) for ln in out.splitlines()), (
            f"{label}: Session 1 missing after SESSION END 2:\n{out}"
        )
        assert not any(ln.strip().startswith("2 ") or " 2 " in ln for ln in out.splitlines()), (
            f"{label}: Session 2 still listed after SESSION END 2:\n{out}"
        )

        out = sess.run_cmd("SESSION END 1")
        assert "Cannot end the last active session" in out, (
            f"{label}: SESSION END 1 did not refuse last active session:\n{out}"
        )

        # --- Test 5 (Review Point 1): Cross-session open-file protection & OPENMODE ---
        sid5 = spawn_session(sess, label)
        out = sess.run_cmd(f"SESTST PTY {sid5} SESTST FATWRITE B:H.DAT")
        assert "PTY SENT" in out
        pty_wait(sess, sid5, "FATWRITE READY", label)

        out = sess.run_cmd("DELETE B:H.DAT ;N")
        assert "not deleted" in out, f"{label}: DELETE B:H.DAT should fail while open:\n{out}"

        out = sess.run_cmd("RENAME B:H.DAT B:HX.DAT ;N")
        assert "renamed" not in out.lower(), f"{label}: RENAME B:H.DAT unexpectedly succeeded:\n{out}"
        out = sess.run_cmd("DIR B:H.DAT")
        assert "  H.DAT" in out, f"{label}: H.DAT missing after refused RENAME:\n{out}"

        out = sess.run_cmd("COPY A:ONE.TXT B:H.DAT ;N")
        assert "Unable to create destination file" in out, (
            f"{label}: COPY over open B:H.DAT should fail:\n{out}"
        )

        out = sess.run_cmd("SESTST OPENMODE B:H.DAT PERMWRITE")
        assert "OPENMODE PERMWRITE 0 8" in out, (
            f"{label}: expected OPENMODE PERMWRITE 0 8 while open in other session:\n{out}"
        )

        out = sess.run_cmd("SESTST OPENMODE B:H.DAT EXCL")
        assert "OPENMODE EXCL 255" in out, (
            f"{label}: expected OPENMODE EXCL 255 while open in other session:\n{out}"
        )

        out = sess.run_cmd(f"SESTST PTYRAW {sid5} G")
        assert "PTY SENT" in out
        p5 = pty_wait(sess, sid5, "FATWRITE OK", label)
        if "0A}" not in p5:
            pty_wait(sess, sid5, "0A}", label)

        out = sess.run_cmd("DELETE B:H.DAT ;N")
        assert "not deleted" not in out and "H.DAT" in out, (
            f"{label}: DELETE B:H.DAT after close failed:\n{out}"
        )
        out = sess.run_cmd("DIR B:H.DAT")
        assert "No file" in out, f"{label}: B:H.DAT still present after DELETE:\n{out}"

        out = sess.run_cmd(f"SESSION END {sid5}")
        assert f"Session {sid5} ended" in out, f"{label}: SESSION END {sid5} failed:\n{out}"
        assert_session_absent(sess, sid5, label)

        # --- Test 6 (Review Point 4): SESSION END during rapid chained program loads ---
        for rnd in range(3):
            sid6 = spawn_session(sess, label)
            out = sess.run_cmd(f"SESTST PTY {sid6} VER | VER | VER | SPIN")
            assert "PTY SENT" in out
            out = sess.run_cmd(f"SESSION END {sid6}")
            assert f"Session {sid6} ended" in out, (
                f"{label} round {rnd}: SESSION END {sid6} failed/timed out:\n{out}"
            )
            assert_session_absent(sess, sid6, label)

        # --- Test 7 (Review Point 5): Foreground responsiveness beside SPIN ---
        sid7 = spawn_session(sess, label)
        out = sess.run_cmd(f"SESTST PTY {sid7} SPIN")
        assert "PTY SENT" in out
        pty_wait(sess, sid7, "SPINNING", label, max_rounds=15, ticks=5)
        out = sess.run_cmd("SESSION")
        assert any(
            (ln.split()[1] if ln.split()[0] == "*" else ln.split()[0]) == str(sid7)
            and "USER" in ln.split()
            for ln in out.splitlines()
            if ln.split() and ln.split()[0] != "ID"
        ), f"{label}: Session {sid7} not in USER state running SPIN:\n{out}"

        t0 = time.monotonic()
        out = sess.run_cmd("VER")
        ver_sec = time.monotonic() - t0
        assert "TurboDOS-Zig" in out, f"{label}: VER failed beside SPIN:\n{out}"
        assert ver_sec < 1.5, f"{label}: VER beside SPIN too slow: {ver_sec:.3f}s >= 1.5s"

        t0 = time.monotonic()
        out = sess.run_cmd("DIR B:")
        dir_sec = time.monotonic() - t0
        assert "SUB1" in out, f"{label}: DIR B: failed beside SPIN:\n{out}"
        assert dir_sec < 2.0, f"{label}: DIR B: beside SPIN too slow: {dir_sec:.3f}s >= 2.0s"

        out = sess.run_cmd(f"SESSION END {sid7}")
        assert f"Session {sid7} ended" in out, f"{label}: SESSION END {sid7} failed:\n{out}"
        assert_session_absent(sess, sid7, label)

        # --- Test 8: Session keys after the attention character ---
        run_attention_keys_test(sess, label)

        # Clean shutdown
        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    fsck_fat(fat32_img, label, "final B: FAT32 after SHUTDOWN", FAT32_PART_OFF)
    print(
        f"{label} multi-session suite (Tests 1-8, VER={ver_sec:.3f}s, DIR B:={dir_sec:.3f}s, fsck.fat) PASS"
    )
    return elf, bin_dir


def run_blkdebug_sessions_test(tmp: str, elf: str, bin_dir: str) -> None:
    """RV64 blkdebug 2-session tests for PR #27 Review Points 2 & 3."""
    drive_a = os.path.join(tmp, "RV64_blkdbg_driveA")
    populate_remote_a(drive_a, bin_dir, "R64")

    # MBR-partitioned FAT32 image (70 MiB, -s 2 -> 1 KiB clusters) so H.DAT (8 records = 1 KiB)
    # fits in cluster 3 while KEEP.BIN / BADBG.BIN land on clusters 4..6.
    fat32_img = os.path.join(tmp, "RV64_blkdbg_fat32.img")
    total_mb = 70
    with open(fat32_img, "wb") as f:
        f.truncate(total_mb * 1024 * 1024)
    run_tool(["sfdisk", fat32_img], input_bytes=f"label: dos\n{FAT32_PART_LBA},,c\n".encode("ascii"))
    part_img = os.path.join(tmp, "RV64_blkdbg_fat32_part.img")
    with open(part_img, "wb") as f:
        f.truncate(total_mb * 1024 * 1024 - FAT32_PART_OFF)
    run_tool(["mkfs.fat", "-F", "32", "-s", "2", "-n", "BLKDBG32", part_img])
    with open(part_img, "rb") as f:
        bpb = f.read(512)
    sec_per_clus = bpb[13]
    rsvd_secs = struct.unpack_from("<H", bpb, 14)[0]
    num_fats = bpb[16]
    fat_sz32 = struct.unpack_from("<I", bpb, 36)[0]
    data_start_lba = FAT32_PART_LBA + rsvd_secs + num_fats * fat_sz32
    assert sec_per_clus == 2, f"Expected sec_per_clus=2, got {sec_per_clus}"

    with open(part_img, "rb") as src, open(fat32_img, "r+b") as dst:
        dst.seek(FAT32_PART_OFF)
        shutil.copyfileobj(src, dst)
    os.unlink(part_img)
    fsck_fat(fat32_img, "RV64BLKDBG", "baseline B: FAT32", FAT32_PART_OFF)

    # Inject permanent write error on clusters 4, 5, and 6 (cluster 3 stays healthy for H.DAT).
    cfg_path = os.path.join(tmp, "RV64_blkdbg_sessions.conf")
    with open(cfg_path, "w") as f:
        for clus in (4, 5, 6):
            first_sec = data_start_lba + (clus - 2) * sec_per_clus
            for s in range(sec_per_clus):
                f.write(
                    "[inject-error]\n"
                    'event = "none"\n'
                    'iotype = "write"\n'
                    'errno = "5"\n'
                    f'sector = "{first_sec + s}"\n\n'
                )

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "RV64_blkdbg")
    qemu_cmd = [
        "qemu-system-riscv64", "-machine", "virt", "-m", "128M", "-nographic",
        "-global", "virtio-mmio.force-legacy=false", "-kernel", elf,
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:08:09",
        "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file=blkdebug:{cfg_path}:{fat32_img}",
        "-device", "virtio-blk-device,drive=d0",
    ]

    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)

        # --- Review Point 2: Write error + Abort on Session 1 preserves Session 2's dirty H.DAT ---
        sid2 = spawn_session(sess, "RV64BLKDBG")
        assert sid2 == 2, f"Expected Session 2, got {sid2}"
        out = sess.run_cmd("SESTST PTY 2 SESTST FATWRITE B:H.DAT")
        assert "PTY SENT" in out
        pty_wait(sess, 2, "FATWRITE READY", "RV64BLKDBG")

        sess.proc.stdin.write(b"COPY A:ONE.TXT B:KEEP.BIN ;N\r")
        sess.proc.stdin.flush()
        err_out = sess.wait_for(b"[Retry, Ignore, Abort] ", timeout=15.0).decode("latin1", "replace")
        assert "Write Error, Drive B" in err_out, f"Expected Write Error on B::\n{err_out}"
        # The prompt has to be answered before the session can be left.
        sess.proc.stdin.write(b"\x132")
        sess.proc.stdin.flush()
        kept = sess.wait_for(b"\x07\x07", timeout=5.0)
        assert b"[Session" not in kept, f"Left a disk error prompt with Ctrl-S 2:\n{kept!r}"
        sess.proc.stdin.write(b"\x11")
        sess.proc.stdin.flush()
        sess.proc.stdin.write(b"A")
        sess.proc.stdin.flush()
        after = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "Write Error" not in after, f"Unexpected re-prompt after Abort:\n{after}"

        out = sess.run_cmd("SESTST PTYRAW 2 G")
        assert "PTY SENT" in out
        p2 = pty_wait(sess, 2, "FATWRITE OK", "RV64BLKDBG")
        if "0A}" not in p2:
            pty_wait(sess, 2, "0A}", "RV64BLKDBG")

        # --- Review Point 3: Background Session 2 write error auto-aborts without freezing Session 1 ---
        out = sess.run_cmd("SESTST PTY 2 COPY A:ONE.TXT B:BADBG.BIN ;N")
        assert "PTY SENT" in out

        t0 = time.monotonic()
        dir_out = sess.run_cmd("DIR B:", timeout=5.0)
        dir_elapsed = time.monotonic() - t0
        assert dir_elapsed < 5.0, f"DIR B: took too long ({dir_elapsed:.2f}s)"
        assert "  H.DAT" in dir_out, f"H.DAT missing in DIR B::\n{dir_out}"

        p2_err = pty_read_once(sess, 2, ticks=40)
        if "A (background session)" not in p2_err:
            p2_err += pty_wait(sess, 2, "A (background session)", "RV64BLKDBG", max_rounds=10, ticks=10)
        assert "Write Error, Drive B" in p2_err, f"Missing Write Error in Session 2 PTY:\n{p2_err}"
        assert "A (background session)" in p2_err, (
            f"Missing auto-abort marker in Session 2 PTY:\n{p2_err}"
        )

        out = sess.run_cmd("SESSION END 2")
        assert "Session 2 ended" in out, f"SESSION END 2 failed:\n{out}"

        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    fsck_fat(fat32_img, "RV64BLKDBG", "final B: FAT32 after SHUTDOWN", FAT32_PART_OFF)
    print("RV64 blkdebug 2-session suite (Review Points 2 & 3 + fsck.fat) PASS")


def fsck_fat_powerloss(
    img_path: str,
    step: str,
    require_lost: bool = False,
    clean_file: str | None = None,
) -> str:
    """Runs `fsck.fat -n -v` after a crash and asserts zero structural corruption."""
    res = subprocess.run(
        ["fsck.fat", "-n", "-v", img_path],
        env=ENV_WITH_SBIN,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    out = res.stdout.decode("latin1", "replace") + res.stderr.decode("latin1", "replace")
    forbidden_markers = (
        "Contains a free cluster",
        "Cluster chain length",
        "File size is",
        "Truncating file",
        "Circular cluster chain",
        "Shared cluster",
        "share clusters",
        "Wrong checksum",
    )
    hits = [m for m in forbidden_markers if m in out]
    if hits:
        raise RuntimeError(f"RV64PWR [{step}] fsck.fat corruption hits={hits}:\n{out}")
    if require_lost and ("Reclaimed " not in out and "unclaimed" not in out.lower()):
        raise RuntimeError(f"RV64PWR [{step}] expected lost/unclaimed clusters in fsck.fat output:\n{out}")
    if clean_file is not None:
        for line in out.splitlines():
            if clean_file in line:
                raise RuntimeError(
                    f"RV64PWR [{step}] post-crash file {clean_file} mentioned in fsck.fat:\n{out}"
                )
    return out


def run_powerloss_kill_test(tmp: str, elf: str, bin_dir: str) -> None:
    """Kills QEMU mid-write across >256 FAT16 clusters (3 rounds) and verifies fsck.fat + recovery."""
    drive_a = os.path.join(tmp, "RV64_pwr_driveA")
    populate_remote_a(drive_a, bin_dir, "R64")

    # 768 KiB = 1536 clusters (512B/cluster) so every round crosses multiple 256-cluster FAT sectors.
    big_bytes = bytes(((i * 73 + 19) & 0xFF) for i in range(768 * 1024))
    with open(os.path.join(drive_a, "BIG.BIN"), "wb") as f:
        f.write(big_bytes)

    new_bytes = bytes(((i * 37 + 13) & 0xFF) for i in range(3000))
    with open(os.path.join(drive_a, "NEW.TXT"), "wb") as f:
        f.write(new_bytes)

    fat16_img = os.path.join(tmp, "RV64_pwr_fat16.img")
    with open(fat16_img, "wb") as f:
        f.truncate(3 * 1024 * 1024)
    run_tool(["mkfs.fat", "-F", "16", "-s", "1", "-f", "2", "-n", "PWR16", fat16_img])
    fsck_fat(fat16_img, "RV64PWR", "baseline B: FAT16")

    with open(fat16_img, "rb") as f:
        bpb = f.read(512)
    spc = bpb[13]
    rsvd_secs = struct.unpack_from("<H", bpb, 14)[0]
    num_fats = bpb[16]
    root_ent_cnt = struct.unpack_from("<H", bpb, 17)[0]
    tot_secs = struct.unpack_from("<H", bpb, 19)[0] or struct.unpack_from("<I", bpb, 32)[0]
    fat_sz16 = struct.unpack_from("<H", bpb, 22)[0]
    assert spc == 1 and num_fats == 2, f"Unexpected FAT16 geometry: spc={spc}, num_fats={num_fats}"
    root_secs = (root_ent_cnt * 32 + 511) // 512
    data_secs = tot_secs - (rsvd_secs + num_fats * fat_sz16 + root_secs)
    total_clusters = data_secs // spc
    assert 4085 <= total_clusters < 65525, f"Expected FAT16 cluster count >= 4085, got {total_clusters}"

    fat0_off = rsvd_secs * 512
    fat0_len = fat_sz16 * 512

    def count_fat16_used() -> int:
        with open(fat16_img, "rb") as f:
            f.seek(fat0_off)
            fat0 = f.read(fat0_len)
        used = 0
        for c in range(2, total_clusters + 2):
            if struct.unpack_from("<H", fat0, c * 2)[0] != 0:
                used += 1
        return used

    def start_pwr_session(tag: str) -> QemuSession:
        tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, tag)
        qemu_cmd = [
            "qemu-system-riscv64", "-machine", "virt", "-m", "128M", "-nographic",
            "-global", "virtio-mmio.force-legacy=false", "-kernel", elf,
            "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
            "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:08:0A",
            "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file={fat16_img}",
            "-device", "virtio-blk-device,drive=d0",
        ]
        return QemuSession(qemu_cmd, tdfsd_proc)

    kill_targets = (270, 520, 770)
    for rnd, target_new in enumerate(kill_targets):
        baseline_used = count_fat16_used()
        sess = start_pwr_session(f"RV64_pwr_kill_{rnd}")
        try:
            sess.wait_for(b"0A}", timeout=25.0)
            sess.proc.stdin.write(f"COPY A:BIG.BIN B:BIG{rnd}.BIN ;N\r".encode("ascii"))
            sess.proc.stdin.flush()

            fd = sess.proc.stdout.fileno()
            deadline = time.monotonic() + 30.0
            new_used = 0
            while True:
                r, _, _ = select.select([fd], [], [], 0.01)
                if r:
                    chunk = os.read(fd, 4096)
                    if not chunk:
                        raise RuntimeError(f"RV64PWR round {rnd}: QEMU exited prematurely during COPY")
                    sess.buf.extend(chunk)
                    if b"0A}" in sess.buf:
                        raise AssertionError(
                            f"RV64PWR round {rnd}: COPY BIG{rnd}.BIN finished before kill (new_used={new_used})"
                        )
                new_used = count_fat16_used() - baseline_used
                if new_used >= target_new:
                    sess.proc.kill()
                    sess.proc.wait(timeout=5.0)
                    break
                if time.monotonic() >= deadline:
                    raise RuntimeError(
                        f"RV64PWR round {rnd}: timeout waiting for {target_new} clusters (got {new_used})"
                    )
        finally:
            sess.close()

        assert new_used >= target_new and new_used > 256, (
            f"RV64PWR round {rnd}: expected >256 clusters written before kill, got {new_used}"
        )
        fsck_fat_powerloss(
            fat16_img,
            f"round {rnd} after SIGKILL (new_clusters={new_used})",
            require_lost=True,
        )

        # Reboot on the SAME un-repaired FAT16 image, write NEW<r>.TXT, verify readback & fsck.fat.
        sess2 = start_pwr_session(f"RV64_pwr_rec_{rnd}")
        try:
            sess2.wait_for(b"0A}", timeout=25.0)
            out = sess2.run_cmd(f"COPY A:NEW.TXT B:NEW{rnd}.TXT ;N")
            assert "copied to" in out, f"RV64PWR round {rnd}: post-crash COPY NEW{rnd}.TXT failed:\n{out}"
            chk_out = sess2.run_cmd(f"COPY B:NEW{rnd}.TXT A:CHK{rnd}.TXT ;N")
            assert "copied to" in chk_out, f"RV64PWR round {rnd}: readback COPY CHK{rnd}.TXT failed:\n{chk_out}"
            sess2.proc.stdin.write(b"SHUTDOWN\r")
            sess2.proc.stdin.flush()
            sess2.proc.wait(timeout=10.0)
        finally:
            sess2.close()

        fsck_fat_powerloss(
            fat16_img,
            f"round {rnd} post-crash COPY NEW{rnd}.TXT",
            require_lost=False,
            clean_file=f"NEW{rnd}.TXT",
        )
        with open(os.path.join(drive_a, f"CHK{rnd}.TXT"), "rb") as f:
            got_bytes = f.read()
        assert got_bytes == new_bytes, (
            f"RV64PWR round {rnd}: NEW{rnd}.TXT mismatch ({len(got_bytes)} vs {len(new_bytes)} bytes)"
        )

    print("RV64 FAT16 power-loss kill test (3 rounds, >256 clusters, fsck.fat + post-crash COPY) PASS")


def main() -> int:
    if not os.path.exists(TDFSD_BIN):
        raise RuntimeError(f"tdfsd binary not found at {TDFSD_BIN} (set TDFSD_BIN)")

    arch_map = {
        "rv64": ("RV64", "ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf", "R64", False, "qemu-system-riscv64", [], 16),
        "rv32": ("RV32", "ARCH_RV32", "PLAT_QEMU_VIRT", "tdos-rv32.elf", "R32", False, "qemu-system-riscv32", rv32_bios_args(), 8),
        "x64": ("X64", "ARCH_X86_64", "PLAT_PC", "tdos-x64.elf", "X64", True, "qemu-system-x86_64", [], 16),
    }

    req = [a.lower() for a in sys.argv[1:]] if len(sys.argv) > 1 else ["rv64", "rv32", "x64"]
    for a in req:
        if a not in arch_map:
            raise SystemExit(f"Unknown architecture '{a}' (expected one of: rv64, rv32, x64)")

    rv64_bundle: tuple[str, str] | None = None
    with tempfile.TemporaryDirectory(prefix="tdos-sessions-") as tmp:
        for a in req:
            label, arch_mod, plat_mod, elf_name, ext, is_x64, qemu_bin, extra_qemu, tpamb = arch_map[a]
            bundle = run_arch_suite(tmp, label, arch_mod, plat_mod, elf_name, ext, is_x64, qemu_bin, extra_qemu, tpamb=tpamb)
            if a == "rv64":
                rv64_bundle = bundle
        if rv64_bundle is not None:
            run_blkdebug_sessions_test(tmp, rv64_bundle[0], rv64_bundle[1])
            run_powerloss_kill_test(tmp, rv64_bundle[0], rv64_bundle[1])

    print(f"ALL MULTI-SESSION TESTS PASSED ({', '.join(a.upper() for a in req)})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
