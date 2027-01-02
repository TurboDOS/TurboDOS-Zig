#!/usr/bin/env python3
"""End-to-end live QEMU test for Phase 2 Step 3b disk maintenance utilities
(VERIFY, CHANGE, FIXDIR, FIXMAP) across RV64, RV32, and x86-64.

Tests on RV64, RV32, and x86-64:
1. FIXDIR & FIXMAP non-CP/M refusal on both local FAT (B:) and remote tdfsd (A:),
   confirming zero modification (SHA-256 unchanged, fsck.fat clean).
2. VERIFY on clean local FAT32 (C:) and remote drive refusal (A:).
3. CHANGE B: media swap: DIR B: mounts OLD.TXT, CHANGE B: flushes & drops mount/cache,
   host swaps disk image in-place while paused at <CR>, after <CR> DIR B:/TYPE B:
   sees NEW.TXT (and not OLD.TXT).
4. CHANGE B: and VERIFY B: 2-session busy refusal while Session 2 holds B:NEW.TXT open,
   plus CHANGE * ;N and CHANGE Z: invalid drive refusal.
5. Non-privileged logon (AUTUSR=0x00, RV64): VERIFY/FIXDIR/FIXMAP print
   "Non-privileged user", while CHANGE B: ;N succeeds.
6. QEMU blkdebug bad-sector VERIFY test (RV64, FAT16 + FAT32):
   injects read errors on a free cluster, an in-use file cluster, and a system-area
   sector; verifies VERIFY isolates exact sectors, reports "Bad directory block",
   marks ONLY the free cluster as Microsoft BAD (0xFFF7 / 0x0FFFFFF7) in both FAT
   copies + updates FAT32 FSInfo, leaves the in-use file cluster untouched, and
   passes `fsck.fat -n -v` cleanly.
"""

import hashlib
import os
import re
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


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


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


def run_tool(cmd: list[str]) -> str:
    res = subprocess.run(cmd, env=ENV_WITH_SBIN, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out = res.stdout.decode("latin1", "replace") + res.stderr.decode("latin1", "replace")
    if res.returncode != 0:
        raise RuntimeError(f"Command failed ({res.returncode}): {cmd}\n{out}")
    return out


def fsck_fat(img_path: str, label: str, step: str, part_offset: int = 0) -> str:
    check_path = img_path
    tmp_part = None
    try:
        if part_offset > 0:
            fd, tmp_part = tempfile.mkstemp(prefix="fsck_maint_", suffix=".img")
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
        hits = [m for m in bad_markers if m in out]
        if res.returncode != 0 or hits:
            raise AssertionError(
                f"{label} fsck.fat failed at [{step}] (rc={res.returncode}, hits={hits}):\n{out}"
            )
        return out
    finally:
        if tmp_part and os.path.exists(tmp_part):
            os.unlink(tmp_part)


def make_fat_image(path: str, size_mb: int, fat_bits: int, label: str, files: dict[str, bytes]) -> None:
    with open(path, "wb") as f:
        f.truncate(size_mb * 1024 * 1024)
    if fat_bits == 16:
        run_tool(["mkfs.fat", "-F", "16", "-s", "2", "-n", label, path])
    elif fat_bits == 32:
        run_tool(["mkfs.fat", "-F", "32", "-s", "1", "-n", label, path])
    else:
        run_tool(["mkfs.fat", "-F", "12", "-s", "1", "-n", label, path])

    for name, payload in files.items():
        with tempfile.NamedTemporaryFile(delete=False) as tf:
            tf.write(payload)
            tmp_src = tf.name
        try:
            run_tool(["mcopy", "-i", path, tmp_src, f"::{name}"])
        finally:
            os.unlink(tmp_src)


def parse_bpb_and_file_cluster(img_path: str, name83: bytes) -> dict:
    """Reads FAT16/FAT32 superfloppy BPB and finds the starting cluster of root file `name83`."""
    with open(img_path, "rb") as f:
        boot = f.read(512)
        bps = struct.unpack_from("<H", boot, 11)[0]
        spc = boot[13]
        rsvd = struct.unpack_from("<H", boot, 14)[0]
        nfats = boot[16]
        root_ent = struct.unpack_from("<H", boot, 17)[0]
        tot16 = struct.unpack_from("<H", boot, 19)[0]
        fat16 = struct.unpack_from("<H", boot, 22)[0]
        tot32 = struct.unpack_from("<I", boot, 32)[0]
        fat32 = struct.unpack_from("<I", boot, 36)[0]
        tot = tot16 if tot16 else tot32
        fat_sz = fat16 if fat16 else fat32
        root_secs = (root_ent * 32 + bps - 1) // bps
        data_start = rsvd + nfats * fat_sz + root_secs
        clusters = (tot - data_start) // spc
        is_fat32 = clusters >= 65525
        root_clus = struct.unpack_from("<I", boot, 44)[0] & 0x0FFF_FFFF if is_fat32 else 0
        fs_info_sec = struct.unpack_from("<H", boot, 48)[0] if is_fat32 else 0

        if is_fat32:
            root_off = (data_start + (root_clus - 2) * spc) * 512
            f.seek(root_off)
            root_data = f.read(spc * 512)
        else:
            f.seek((rsvd + nfats * fat_sz) * 512)
            root_data = f.read(root_secs * 512)

        file_clus = None
        for off in range(0, len(root_data), 32):
            ent = root_data[off : off + 32]
            if ent[0] == 0x00:
                break
            if ent[0] == 0xE5 or ent[11] == 0x0F:
                continue
            if ent[0:11] == name83:
                hi = struct.unpack_from("<H", ent, 20)[0]
                lo = struct.unpack_from("<H", ent, 26)[0]
                file_clus = (hi << 16) | lo if is_fat32 else lo
                break
        if file_clus is None:
            raise RuntimeError(f"File {name83!r} not found in {img_path}")

        return {
            "spc": spc,
            "rsvd": rsvd,
            "nfats": nfats,
            "fat_sz": fat_sz,
            "root_secs": root_secs,
            "data_start": data_start,
            "clusters": clusters,
            "is_fat32": is_fat32,
            "root_clus": root_clus,
            "fs_info_sec": fs_info_sec,
            "file_clus": file_clus,
        }


def read_fat_entry_img(img_path: str, meta: dict, clus: int, fat_copy: int = 0) -> int:
    fat_base = (meta["rsvd"] + fat_copy * meta["fat_sz"]) * 512
    with open(img_path, "rb") as f:
        if meta["is_fat32"]:
            f.seek(fat_base + clus * 4)
            return struct.unpack("<I", f.read(4))[0] & 0x0FFF_FFFF
        else:
            f.seek(fat_base + clus * 2)
            return struct.unpack("<H", f.read(2))[0]


def read_fsinfo_free(img_path: str, meta: dict) -> int:
    with open(img_path, "rb") as f:
        f.seek(meta["fs_info_sec"] * 512 + 488)
        return struct.unpack("<I", f.read(4))[0]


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
        self.buf = b""

    def wait_for(self, needle: bytes, timeout: float = 25.0) -> bytes:
        fd = self.proc.stdout.fileno()
        deadline = time.monotonic() + timeout
        while True:
            idx = self.buf.find(needle)
            if idx != -1:
                end = idx + len(needle)
                chunk = self.buf[:end]
                self.buf = self.buf[end:]
                return chunk
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError(
                    f"Timed out waiting for {needle!r}; buffered:\n{self.buf.decode('latin1', 'replace')}"
                )
            rlist, _, _ = select.select([fd], [], [], min(rem, 0.2))
            if rlist:
                data = os.read(fd, 4096)
                if not data:
                    raise EOFError(
                        f"QEMU exited before {needle!r}; buffered:\n{self.buf.decode('latin1', 'replace')}"
                    )
                self.buf += data

    def run_cmd(self, cmd: str, prompt: bytes = b"0A}", timeout: float = 35.0) -> str:
        self.proc.stdin.write(cmd.encode("ascii") + b"\r")
        self.proc.stdin.flush()
        return self.wait_for(prompt, timeout=timeout).decode("latin1", "replace")

    def close(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        if self.tdfsd.poll() is None:
            self.tdfsd.terminate()
            try:
                self.tdfsd.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.tdfsd.kill()
                self.tdfsd.wait()


def make_par(dskast_lines: str, tpamb: int = 16, autusr: int = 0x80) -> str:
    return (
        f"AUTUSR = 0x{autusr:02X}\n"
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


def build_maint_bundle(tmp: str, name: str, arch_mod: str, plat_mod: str, elf_name: str) -> tuple[str, str]:
    gen_path = os.path.join(tmp, f"{name}.GEN")
    par_path = os.path.join(tmp, f"{name}.PAR")
    out_prefix = os.path.join(tmp, f"out_{name}")

    with open(gen_path, "w") as f:
        f.write(
            f"{arch_mod}\n{plat_mod}\nSTDSLAVE\nCONUART\nCKTVIO\nDISK_VIRTIO\nVFS_FAT32\n"
        )
    with open(par_path, "w") as f:
        # A: remote tdfsd; B: local vd0; C: local vd1
        f.write(make_par("0x80,(0x0101), 0x00,(0x0000), 0x01,(0x0000)"))

    res = subprocess.run(
        [ZIG, "build", f"-Dgen={gen_path}", "-p", out_prefix],
        cwd=ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if res.returncode != 0:
        raise RuntimeError(f"zig build failed for {name}:\n{res.stdout.decode('latin1', 'replace')}")
    bin_dir = os.path.join(out_prefix, "bin")
    return os.path.join(bin_dir, elf_name), bin_dir


def start_tdfsd(tmp: str, drive_a: str, tag: str) -> tuple[subprocess.Popen, int, int]:
    tdfsd_udp = free_port(socket.SOCK_DGRAM)
    qemu_udp = free_port(socket.SOCK_DGRAM)
    tcp_port = free_port(socket.SOCK_STREAM)
    conf_path = os.path.join(tmp, f"tdfsd_{tag}.conf")
    nodes_path = os.path.join(tmp, f"nodes_{tag}")
    with open(conf_path, "w") as f:
        f.write(
            f"listen = 127.0.0.1:{tcp_port}\n"
            "node = 0x0101\n"
            f"sysdir = {drive_a}\n"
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


def populate_remote_a(drive_a: str, bin_dir: str, ext: str) -> None:
    os.makedirs(drive_a, exist_ok=True)
    cmds = [
        "VERIFY", "CHANGE", "FIXDIR", "FIXMAP",
        "DIR", "TYPE", "COPY", "SET", "SESSION", "SHUTDOWN", "SESTST",
    ]
    for name in cmds:
        src = os.path.join(bin_dir, f"{name}.{ext}")
        dst = os.path.join(drive_a, f"{name}.{ext}")
        shutil.copy(src, dst)
        os.setxattr(dst, "user.turbodos.attr", b"\x10")


def pty_wait(sess: QemuSession, sid: int, expected: str, label: str, max_rounds: int = 25, ticks: int = 10) -> str:
    acc = ""
    start_tag = f"[[PTY:{sid}]]"
    end_tag = "[[/PTY]]"
    for _ in range(max_rounds):
        out = sess.run_cmd(f"SESTST PTYREAD {sid} {ticks}", prompt=b"[[/PTY]]\r\n0A}")
        i = out.find(start_tag)
        j = out.find(end_tag, i + len(start_tag)) if i != -1 else -1
        assert i != -1 and j != -1, f"{label}: Malformed PTYREAD output for session {sid}:\n{out}"
        acc += out[i + len(start_tag) : j]
        if expected in acc:
            return acc
    raise AssertionError(f"{label}: Timed out waiting for {expected!r} in session {sid} PTY; got:\n{acc}")


def make_qemu_cmd(arch: str, elf: str, tdfsd_udp: int, qemu_udp: int, drives: list[str], mac_tail: str) -> list[str]:
    if arch == "rv64":
        cmd = [
            "qemu-system-riscv64", "-machine", "virt", "-m", "128", "-nographic",
            "-global", "virtio-mmio.force-legacy=false", "-kernel", elf,
            "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
            "-device", f"virtio-net-device,netdev=n0,mac=52:54:00:00:09:{mac_tail}",
        ]
        for idx, darg in enumerate(drives):
            cmd += ["-drive", f"if=none,id=d{idx},{darg}", "-device", f"virtio-blk-device,drive=d{idx}"]
        return cmd
    if arch == "rv32":
        cmd = [
            "qemu-system-riscv32", "-machine", "virt", *rv32_bios_args(), "-m", "128", "-nographic",
            "-global", "virtio-mmio.force-legacy=false", "-kernel", elf,
            "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
            "-device", f"virtio-net-device,netdev=n0,mac=52:54:00:00:09:{mac_tail}",
        ]
        for idx, darg in enumerate(drives):
            cmd += ["-drive", f"if=none,id=d{idx},{darg}", "-device", f"virtio-blk-device,drive=d{idx}"]
        return cmd
    cmd = [
        "qemu-system-x86_64", "-machine", "pc", *EXTRA_X64, "-m", "128", "-display", "none",
        "-monitor", "none", "-serial", "stdio", "-kernel", elf,
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", f"virtio-net-pci,netdev=n0,mac=52:54:00:00:09:{mac_tail}",
    ]
    for idx, darg in enumerate(drives):
        cmd += ["-drive", f"if=none,id=d{idx},{darg}", "-device", f"virtio-blk-pci,drive=d{idx}"]
    return cmd


def run_arch_suite(tmp: str, arch: str, label: str, arch_mod: str, plat_mod: str, elf_name: str, ext: str) -> None:
    elf, bin_dir = build_maint_bundle(tmp, f"{label}MAINT", arch_mod, plat_mod, elf_name)
    drive_a = os.path.join(tmp, f"{label}_driveA")
    populate_remote_a(drive_a, bin_dir, ext)

    disk_b = os.path.join(tmp, f"{label}_b_fat16.img")
    disk_b_new = os.path.join(tmp, f"{label}_b_fat16_new.img")
    disk_c = os.path.join(tmp, f"{label}_c_fat32.img")

    make_fat_image(disk_b, 8, 16, "OLDDISK", {"OLD.TXT": b"ORIGINAL MEDIA PAYLOAD\r\n"})
    make_fat_image(disk_b_new, 8, 16, "NEWDISK", {"NEW.TXT": b"SWAPPED MEDIA PAYLOAD!\r\n"})
    make_fat_image(disk_c, 36, 32, "CLEAN32", {"KEEP.TXT": b"FAT32 VERIFY CLEAN\r\n"})

    sha_b_before = sha256_file(disk_b)
    sha_c_before = sha256_file(disk_c)

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, label)
    qemu_cmd = make_qemu_cmd(
        arch, elf, tdfsd_udp, qemu_udp,
        [
            f"format=raw,cache=writethrough,file={disk_b}",
            f"format=raw,cache=writethrough,file={disk_c}",
        ],
        "01" if arch == "rv64" else ("02" if arch == "rv32" else "03"),
    )

    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)

        # 1) FIXDIR & FIXMAP blocked on non-CP/M drives (local FAT B: and remote tdfsd A:)
        for cmd, err_line in (
            ("FIXDIR B:", "Unable to reorganize directory"),
            ("FIXMAP B:", "Unable to regenerate disk map"),
            ("FIXDIR A:", "Unable to reorganize directory"),
            ("FIXMAP A:", "Unable to regenerate disk map"),
        ):
            out = sess.run_cmd(cmd)
            assert "only supported on CP/M drives" in out and err_line in out, (
                f"{label}: {cmd} not blocked properly:\n{out}"
            )
        assert "No drive specified" in sess.run_cmd("FIXDIR")
        assert "No drive specified" in sess.run_cmd("FIXMAP")
        assert sha256_file(disk_b) == sha_b_before, f"{label}: FIXDIR/FIXMAP mutated B:!"

        # 2) VERIFY on clean local FAT32 (C:) and remote refusal (A:)
        out = sess.run_cmd("VERIFY C: ;N", timeout=60.0)
        assert "Verifying blocks on drive: C" in out and "Verify completed - 0 bad blocks found" in out, (
            f"{label}: VERIFY C: ;N failed:\n{out}"
        )
        assert sha256_file(disk_c) == sha_c_before, f"{label}: VERIFY mutated clean C:!"
        out = sess.run_cmd("VERIFY A: ;N")
        assert "not a local disk drive" in out, f"{label}: VERIFY A: not refused:\n{out}"
        assert "No verify drive specified" in sess.run_cmd("VERIFY")

        # 3) CHANGE B: media swap (mount/cache drop + in-place host swap)
        out = sess.run_cmd("DIR B:")
        assert "OLD.TXT" in out, f"{label}: initial DIR B: missing OLD.TXT:\n{out}"

        sess.proc.stdin.write(b"CHANGE B:\r")
        sess.proc.stdin.flush()
        ch_out = sess.wait_for(b"Enter <CR> when change complete ", timeout=15.0).decode("latin1", "replace")
        assert "Change drive(s) B" in ch_out, f"{label}: CHANGE B: missing header:\n{ch_out}"

        # Overwrite disk_b in-place while CHANGE B: holds the T-25 lock & waits for <CR>
        with open(disk_b_new, "rb") as src, open(disk_b, "r+b") as dst:
            dst.seek(0)
            shutil.copyfileobj(src, dst)
            dst.flush()
            os.fsync(dst.fileno())

        sess.proc.stdin.write(b"\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"0A}", timeout=15.0)

        out = sess.run_cmd("DIR B:")
        assert "NEW.TXT" in out and "OLD.TXT" not in out, (
            f"{label}: DIR B: after CHANGE media swap did not show NEW.TXT:\n{out}"
        )
        out = sess.run_cmd("TYPE B:NEW.TXT")
        assert "SWAPPED MEDIA PAYLOAD!" in out, f"{label}: TYPE B:NEW.TXT mismatch:\n{out}"

        # 4) 2-session busy refusal for CHANGE B: and VERIFY B:
        out = sess.run_cmd("SESSION NEW")
        m_sid = re.search(r"Session (\d+) started", out)
        assert m_sid is not None, f"{label}: SESSION NEW failed:\n{out}"
        sid2 = int(m_sid.group(1))
        assert "PTY SENT" in sess.run_cmd(f"SESTST PTY {sid2} SESTST LOCK B:NEW.TXT 0 HOLD")
        pty_wait(sess, sid2, "LOCK HELD 0", label)

        out = sess.run_cmd("CHANGE B: ;N")
        assert "Following drive(s) in use: B" in out, f"{label}: CHANGE B: while busy not refused:\n{out}"
        out = sess.run_cmd("VERIFY B: ;N")
        assert "Unable to lockout verify drive" in out, f"{label}: VERIFY B: while busy not refused:\n{out}"

        assert "PTY SENT" in sess.run_cmd(f"SESTST PTYRAW {sid2} Q")
        pty_wait(sess, sid2, "LOCK RELEASED OK", label)
        out = sess.run_cmd(f"SESSION END {sid2}")
        assert f"Session {sid2} ended" in out

        # CHANGE * ;N and invalid drive refusal
        out = sess.run_cmd("CHANGE * ;N")
        assert "Change drive(s) ABC" in out, f"{label}: CHANGE * ;N failed:\n{out}"
        out = sess.run_cmd("CHANGE Z:")
        assert "Invalid drive(s) requested" in out, f"{label}: CHANGE Z: not refused:\n{out}"

        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    fsck_fat(disk_b, label, "final B:")
    fsck_fat(disk_c, label, "final C:")
    print(f"{label} Step 3b suite (VERIFY, CHANGE media swap + busy, FIXDIR/FIXMAP block) PASS")


def run_rv64_unprivileged_and_blkdebug(tmp: str) -> None:
    elf, bin_dir = build_maint_bundle(tmp, "RV64DBG", "ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf")
    drive_a = os.path.join(tmp, "RV64DBG_driveA")
    populate_remote_a(drive_a, bin_dir, "R64")

    # --- A) Non-privileged logon (AUTUSR = 0x00) ---
    unpriv_par = os.path.join(tmp, "unpriv.par")
    unpriv_elf = os.path.join(tmp, "tdos-rv64-unpriv.elf")
    with open(unpriv_par, "w") as f:
        f.write(make_par("0x80,(0x0101), 0x00,(0x0000), 0x01,(0x0000)", autusr=0x00))
    run_tool([ZIG, "build", "par", "--", elf, unpriv_par, "-o", unpriv_elf])

    img_u = os.path.join(tmp, "unpriv_b.img")
    make_fat_image(img_u, 8, 16, "UNPRIV", {"A.TXT": b"hi\r\n"})
    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "UNPRIV")
    qemu_cmd = make_qemu_cmd(
        "rv64", unpriv_elf, tdfsd_udp, qemu_udp,
        [f"format=raw,cache=writethrough,file={img_u}"],
        "10",
    )
    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)
        for cmd in ("VERIFY B: ;N", "FIXDIR B:", "FIXMAP B:"):
            out = sess.run_cmd(cmd)
            assert "Non-privileged user" in out, f"RV64 unpriv {cmd} did not print Non-privileged user:\n{out}"
        # CHANGE is NOT restricted to privileged users per UG5
        out = sess.run_cmd("CHANGE B: ;N")
        assert "Change drive(s) B" in out and "Non-privileged" not in out, (
            f"RV64 unpriv CHANGE B: ;N failed:\n{out}"
        )
    finally:
        sess.close()
    print("RV64 non-privileged checks (VERIFY/FIXDIR/FIXMAP refused, CHANGE allowed) PASS")

    # --- B) blkdebug bad-sector VERIFY + Microsoft FAT BAD marking (FAT16 B: & FAT32 C:) ---
    img16 = os.path.join(tmp, "bad_fat16.img")
    img32 = os.path.join(tmp, "bad_fat32.img")
    make_fat_image(img16, 8, 16, "BAD16", {"INUSE.TXT": b"PROTECTED FAT16 DATA\r\n" * 60})
    make_fat_image(img32, 36, 32, "BAD32", {"INUSE.TXT": b"PROTECTED FAT32 DATA\r\n" * 60})

    m16 = parse_bpb_and_file_cluster(img16, b"INUSE   TXT")
    m32 = parse_bpb_and_file_cluster(img32, b"INUSE   TXT")

    # Choose 1 in-use cluster sector, 1 free cluster sector, and 1 system-area sector (root dir / rsvd)
    inuse16_clus = m16["file_clus"]
    free16_clus = inuse16_clus + 50
    assert read_fat_entry_img(img16, m16, free16_clus, 0) == 0
    inuse16_lba = m16["data_start"] + (inuse16_clus - 2) * m16["spc"]
    free16_lba = m16["data_start"] + (free16_clus - 2) * m16["spc"]
    sys16_lba = m16["rsvd"] + m16["nfats"] * m16["fat_sz"] + 1  # FAT16 root dir sector 1

    inuse32_clus = m32["file_clus"]
    free32_clus = inuse32_clus + 50
    assert read_fat_entry_img(img32, m32, free32_clus, 0) == 0
    inuse32_lba = m32["data_start"] + (inuse32_clus - 2) * m32["spc"]
    free32_lba = m32["data_start"] + (free32_clus - 2) * m32["spc"]
    fsinfo32_before = read_fsinfo_free(img32, m32)

    dbg16 = os.path.join(tmp, "dbg16.conf")
    with open(dbg16, "w") as f:
        for sec in (sys16_lba, inuse16_lba, free16_lba):
            f.write(
                "[inject-error]\n"
                'event = "read_aio"\n'
                'errno = "5"\n'
                f'sector = "{sec}"\n\n'
            )

    dbg32 = os.path.join(tmp, "dbg32.conf")
    with open(dbg32, "w") as f:
        for sec in (inuse32_lba, free32_lba):
            f.write(
                "[inject-error]\n"
                'event = "read_aio"\n'
                'errno = "5"\n'
                f'sector = "{sec}"\n\n'
            )

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "BLKDBG")
    qemu_cmd = make_qemu_cmd(
        "rv64", elf, tdfsd_udp, qemu_udp,
        [
            f"format=raw,cache=writethrough,file=blkdebug:{dbg16}:{img16}",
            f"format=raw,cache=writethrough,file=blkdebug:{dbg32}:{img32}",
        ],
        "11",
    )

    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)

        # VERIFY B: (FAT16 with 1 sys sector + 1 in-use cluster + 1 free cluster)
        sess.proc.stdin.write(b"VERIFY B: ;N\r")
        sess.proc.stdin.flush()
        v16 = sess.wait_for(b"Mark bad blocks in directory (y/n)? ", timeout=60.0).decode("latin1", "replace")
        assert "Bad directory block" in v16, f"FAT16 VERIFY missing 'Bad directory block':\n{v16}"
        assert "3 bad block(s) found (3 bad sector(s))" in v16, f"FAT16 VERIFY wrong count:\n{v16}"
        sess.proc.stdin.write(b"Y\r")
        sess.proc.stdin.flush()
        v16_done = sess.wait_for(b"0A}", timeout=30.0).decode("latin1", "replace")
        assert f"Cluster {inuse16_clus} is in use" in v16_done, f"FAT16 VERIFY missed in-use cluster:\n{v16_done}"
        assert "Marked 1 free bad cluster(s) as BAD in FAT16 FAT, 1 in use (unchanged)" in v16_done, (
            f"FAT16 VERIFY unexpected mark summary:\n{v16_done}"
        )

        # VERIFY C: (FAT32 with 1 in-use cluster + 1 free cluster)
        sess.proc.stdin.write(b"VERIFY C: ;N\r")
        sess.proc.stdin.flush()
        v32 = sess.wait_for(b"Mark bad blocks in directory (y/n)? ", timeout=90.0).decode("latin1", "replace")
        assert "2 bad block(s) found (2 bad sector(s))" in v32, f"FAT32 VERIFY wrong count:\n{v32}"
        sess.proc.stdin.write(b"Y\r")
        sess.proc.stdin.flush()
        v32_done = sess.wait_for(b"0A}", timeout=30.0).decode("latin1", "replace")
        assert f"Cluster {inuse32_clus} is in use" in v32_done, f"FAT32 VERIFY missed in-use cluster:\n{v32_done}"
        assert "Marked 1 free bad cluster(s) as BAD in FAT32 FAT, 1 in use (unchanged)" in v32_done, (
            f"FAT32 VERIFY unexpected mark summary:\n{v32_done}"
        )

        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    # Verify FAT16 both FAT copies + in-use cluster untouched + fsck.fat clean
    assert read_fat_entry_img(img16, m16, free16_clus, 0) == 0xFFF7
    assert read_fat_entry_img(img16, m16, free16_clus, 1) == 0xFFF7
    assert read_fat_entry_img(img16, m16, inuse16_clus, 0) not in (0, 0xFFF7)
    fsck16 = fsck_fat(img16, "RV64DBG", "FAT16 after VERIFY BAD mark")
    assert "bad" in fsck16.lower() or "1" in fsck16

    # Verify FAT32 both FAT copies + FSInfo decremented by 1 + in-use cluster untouched + fsck.fat clean
    assert read_fat_entry_img(img32, m32, free32_clus, 0) == 0x0FFF_FFF7
    assert read_fat_entry_img(img32, m32, free32_clus, 1) == 0x0FFF_FFF7
    assert read_fat_entry_img(img32, m32, inuse32_clus, 0) not in (0, 0x0FFF_FFF7)
    fsinfo32_after = read_fsinfo_free(img32, m32)
    assert fsinfo32_after == fsinfo32_before - 1, (
        f"FAT32 FSInfo free_count mismatch: before={fsinfo32_before}, after={fsinfo32_after}"
    )
    fsck_fat(img32, "RV64DBG", "FAT32 after VERIFY BAD mark")
    print("RV64 blkdebug VERIFY + Microsoft FAT16/FAT32 BAD cluster marking + fsck.fat PASS")


def main() -> int:
    if not os.path.exists(TDFSD_BIN):
        raise RuntimeError(f"tdfsd binary not found at {TDFSD_BIN}; set TDFSD_BIN")

    tmp = tempfile.mkdtemp(prefix="tdos-disk-maint-")
    try:
        part = sys.argv[1] if len(sys.argv) > 1 else ""
        if part in ("", "rv64"):
            run_arch_suite(tmp, "rv64", "RV64", "ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf", "R64")
        if part in ("", "rv32"):
            run_arch_suite(tmp, "rv32", "RV32", "ARCH_RV32", "PLAT_QEMU_VIRT", "tdos-rv32.elf", "R32")
        if part in ("", "x64"):
            run_arch_suite(tmp, "x64", "X64", "ARCH_X86_64", "PLAT_PC", "tdos-x64.elf", "X64")
        if part in ("", "bad"):
            run_rv64_unprivileged_and_blkdebug(tmp)
        print("ALL STEP 3B DISK MAINTENANCE TESTS PASSED (RV64, RV32, X64)")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
