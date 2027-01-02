#!/usr/bin/env python3
"""End-to-end live QEMU test for TDFDISK and FORMAT across RV64, RV32, and x86-64.

Tests on each architecture:
1. `TDFDISK LIST` across 4 VirtIO-blk devices (72 MiB, 2 MiB, 4 MiB GPT, 4 MiB RO).
2. `TDFDISK` Microsoft MBR partitioning on blank Disk 0 (`ADD`, `ACTIVE`, `PRINT`).
3. `TDFDISK` interactive menu on blank 2 MiB Disk 1 (63-sector alignment), `PRINT`, `DEL`.
4. `FORMAT` FAT32 (`B:`), FAT16 (`C:`), and FAT12 (`D:` superfloppy) + immediate
   file I/O (`MKDIR`, `COPY` round-trip byte check) + `FORMAT B: ;V`.
5. Safety checks: GPT (`0xEE`) refusal, hardware RO refusal, software RO (`SET D: ;+R`),
   invalid FAT32 size on 2 MiB disk, and 2-session busy refusal (`FORMAT B:` &
   `TDFDISK DEL 0 1` refused while `B:` has an open file, while `FORMAT C:` on the
   same Disk 0 succeeds).
6. Clean `SHUTDOWN` + host Microsoft MBR verification (55AA, non-zero disk signature,
   exact 255x63 CHS, `BPB_HiddSec`) + `fsck.fat -n -v` on FAT32/FAT16/FAT12 +
   byte-for-byte unchanged GPT image.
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

CHS_MAX_LBA = 1024 * 255 * 63
DISK0_MB = 72
DISK1_MB = 2
DISK2_MB = 4
DISK3_MB = 4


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


def lba_to_chs(lba: int) -> bytes:
    if lba >= CHS_MAX_LBA:
        return bytes((0xFE, 0xFF, 0xFF))
    spc = 255 * 63
    cyl = lba // spc
    rem = lba % spc
    head = rem // 63
    sec = (rem % 63) + 1
    return bytes((head, (sec & 0x3F) | ((cyl >> 2) & 0xC0), cyl & 0xFF))


def fsck_fat(img_path: str, label: str, step: str, part_offset: int = 0, part_sectors: int = 0) -> None:
    """Runs Linux `fsck.fat -n -v` and asserts zero errors and zero filesystem warnings."""
    check_path = img_path
    tmp_part = None
    try:
        if part_offset > 0 or part_sectors > 0:
            fd, tmp_part = tempfile.mkstemp(prefix="fsck_part_", suffix=".img")
            os.close(fd)
            with open(img_path, "rb") as src, open(tmp_part, "wb") as dst:
                src.seek(part_offset)
                if part_sectors > 0:
                    rem = part_sectors * 512
                    while rem > 0:
                        chunk = src.read(min(65536, rem))
                        if not chunk:
                            break
                        dst.write(chunk)
                        rem -= len(chunk)
                else:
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

    def wait_for(self, needle: bytes, timeout: float = 30.0) -> bytes:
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

    def run_cmd(self, cmd: str, expect_prompt: bytes = b"0A}", timeout: float = 30.0) -> str:
        self.proc.stdin.write(cmd.encode("ascii") + b"\r")
        self.proc.stdin.flush()
        out = self.wait_for(expect_prompt, timeout=timeout)
        return out.decode("latin1", "replace")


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


def populate_remote_a(drive_a: str, bin_dir: str, ext: str) -> bytes:
    os.makedirs(drive_a, exist_ok=True)
    cmds = [
        "TDFDISK", "FORMAT", "DIR", "CD", "COPY", "MKDIR",
        "DELETE", "SET", "SESSION", "SHUTDOWN", "SESTST",
    ]
    for name in cmds:
        src = os.path.join(bin_dir, f"{name}.{ext}")
        dst = os.path.join(drive_a, f"{name}.{ext}")
        shutil.copy(src, dst)
        os.setxattr(dst, "user.turbodos.attr", b"\x10")

    lines = [
        f"Line {i:04d}: TurboDOS-Zig TDFDISK/FORMAT deterministic sample payload ({(i * 37) % 97:02d}).\r\n"
        for i in range(69)
    ]
    sample_bytes = "".join(lines).encode("ascii") + b"END_OF_SAMPLE_5K!\r\n"
    assert 4800 <= len(sample_bytes) <= 5600, f"Unexpected SAMPLE.TXT size: {len(sample_bytes)}"
    with open(os.path.join(drive_a, "SAMPLE.TXT"), "wb") as f:
        f.write(sample_bytes)
    return sample_bytes


def create_disk_images(tmp: str, tag: str) -> dict[str, object]:
    disk0 = os.path.join(tmp, f"{tag}_disk0.img")
    disk1 = os.path.join(tmp, f"{tag}_disk1.img")
    disk2_gpt = os.path.join(tmp, f"{tag}_disk2_gpt.img")
    disk3_ro = os.path.join(tmp, f"{tag}_disk3_ro.img")

    with open(disk0, "wb") as f:
        f.truncate(DISK0_MB * 1024 * 1024)
    with open(disk1, "wb") as f:
        f.truncate(DISK1_MB * 1024 * 1024)
    with open(disk3_ro, "wb") as f:
        f.truncate(DISK3_MB * 1024 * 1024)

    # Valid Microsoft GPT Protective MBR: 0xEE at slot 0, start_lba=1, sector_count=8191, 0x55AA.
    mbr_gpt = bytearray(512)
    entry0 = (
        bytes((0x00,))
        + lba_to_chs(1)
        + bytes((0xEE,))
        + lba_to_chs(8191)
        + struct.pack("<II", 1, 8191)
    )
    mbr_gpt[446:462] = entry0
    mbr_gpt[510] = 0x55
    mbr_gpt[511] = 0xAA
    with open(disk2_gpt, "wb") as f:
        f.truncate(DISK2_MB * 1024 * 1024)
        f.seek(0)
        f.write(mbr_gpt)

    gpt_sha256 = sha256_file(disk2_gpt)
    ro_sha256 = sha256_file(disk3_ro)
    return {
        "disk0": disk0,
        "disk1": disk1,
        "disk2_gpt": disk2_gpt,
        "disk3_ro": disk3_ro,
        "gpt_sha256": gpt_sha256,
        "ro_sha256": ro_sha256,
    }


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


def verify_host_images(imgs: dict[str, object], label: str) -> None:
    # 1) Verify GPT protective disk & hardware RO disk are byte-for-byte unchanged.
    assert sha256_file(imgs["disk2_gpt"]) == imgs["gpt_sha256"], (
        f"{label}: disk2_gpt.img was modified!"
    )
    assert sha256_file(imgs["disk3_ro"]) == imgs["ro_sha256"], (
        f"{label}: disk3_ro.img was modified!"
    )

    # 2) Parse disk0.img LBA 0 and assert all Microsoft MBR rules.
    disk0_path = imgs["disk0"]
    dev_sectors = DISK0_MB * 2048
    with open(disk0_path, "rb") as f:
        mbr = f.read(512)
        assert len(mbr) == 512

        assert mbr[510] == 0x55 and mbr[511] == 0xAA, f"{label}: missing 0x55AA signature in disk0 MBR"
        disk_sig = struct.unpack_from("<I", mbr, 440)[0]
        assert disk_sig != 0, f"{label}: disk0 MBR disk signature is zero"
        assert mbr[444] == 0x00 and mbr[445] == 0x00, f"{label}: disk0 MBR bytes 444..446 not 0x0000"

        entries = []
        for i in range(4):
            base = 446 + i * 16
            status = mbr[base]
            start_chs = mbr[base + 1 : base + 4]
            ptype = mbr[base + 4]
            end_chs = mbr[base + 5 : base + 8]
            start_lba, sec_cnt = struct.unpack_from("<II", mbr, base + 8)
            entries.append((status, start_chs, ptype, end_chs, start_lba, sec_cnt, mbr[base : base + 16]))

        # Partition 1: status=0x00, type=0x0C, start_lba=2048, sector_count=40*2048, exact CHS.
        s1, sc1, t1, ec1, lba1, cnt1, _ = entries[0]
        assert s1 == 0x00, f"{label}: P1 status 0x{s1:02X} != 0x00"
        assert t1 == 0x0C, f"{label}: P1 type 0x{t1:02X} != 0x0C"
        assert lba1 == 2048, f"{label}: P1 start_lba {lba1} != 2048"
        assert cnt1 == 40 * 2048, f"{label}: P1 sector_count {cnt1} != {40 * 2048}"
        assert sc1 == lba_to_chs(lba1), f"{label}: P1 start_chs {sc1.hex()} != {lba_to_chs(lba1).hex()}"
        assert ec1 == lba_to_chs(lba1 + cnt1 - 1), (
            f"{label}: P1 end_chs {ec1.hex()} != {lba_to_chs(lba1 + cnt1 - 1).hex()}"
        )

        # Partition 2: status=0x80, type in (0x04, 0x06, 0x0E), aligned, exact CHS.
        s2, sc2, t2, ec2, lba2, cnt2, _ = entries[1]
        p1_end = lba1 + cnt1
        p2_end = lba2 + cnt2
        assert s2 == 0x80, f"{label}: P2 status 0x{s2:02X} != 0x80"
        assert t2 in (0x04, 0x06, 0x0E), f"{label}: P2 type 0x{t2:02X} not in (0x04, 0x06, 0x0E)"
        assert lba2 % 2048 == 0, f"{label}: P2 start_lba {lba2} not 2048-aligned"
        assert lba2 >= p1_end, f"{label}: P2 start_lba {lba2} < p1_end {p1_end}"
        assert cnt2 > 0 and p2_end <= dev_sectors, f"{label}: P2 bounds ({lba2}..{p2_end}) exceed {dev_sectors}"
        assert sc2 == lba_to_chs(lba2), f"{label}: P2 start_chs {sc2.hex()} != {lba_to_chs(lba2).hex()}"
        assert ec2 == lba_to_chs(p2_end - 1), (
            f"{label}: P2 end_chs {ec2.hex()} != {lba_to_chs(p2_end - 1).hex()}"
        )

        # Slots 3 & 4 all zero.
        assert entries[2][6] == b"\x00" * 16, f"{label}: MBR slot 3 non-zero: {entries[2][6].hex()}"
        assert entries[3][6] == b"\x00" * 16, f"{label}: MBR slot 4 non-zero: {entries[3][6].hex()}"

        # Verify BPB_HiddSec inside Partition 1 FAT32 VBR and Partition 2 FAT16 VBR.
        f.seek(lba1 * 512)
        vbr1 = f.read(512)
        hidd1 = struct.unpack_from("<I", vbr1, 28)[0]
        assert hidd1 == lba1, f"{label}: P1 FAT32 BPB_HiddSec {hidd1} != {lba1}"

        f.seek(lba2 * 512)
        vbr2 = f.read(512)
        hidd2 = struct.unpack_from("<I", vbr2, 28)[0]
        assert hidd2 == lba2, f"{label}: P2 FAT16 BPB_HiddSec {hidd2} != {lba2}"

    # Verify BPB_HiddSec == 0 inside disk1.img FAT12 superfloppy VBR.
    disk1_path = imgs["disk1"]
    with open(disk1_path, "rb") as f:
        vbr_d1 = f.read(512)
        assert vbr_d1[510] == 0x55 and vbr_d1[511] == 0xAA, f"{label}: disk1 VBR missing 0x55AA"
        hidd_d1 = struct.unpack_from("<I", vbr_d1, 28)[0]
        assert hidd_d1 == 0, f"{label}: disk1 FAT12 superfloppy BPB_HiddSec {hidd_d1} != 0"
        assert vbr_d1[54:62] == b"FAT12   ", f"{label}: disk1 BS_FilSysType={vbr_d1[54:62]!r}"

    # 3) Run Linux `fsck.fat -n -v` on Partition 1 (FAT32), Partition 2 (FAT16), and disk1 (FAT12).
    fsck_fat(disk0_path, label, "disk0 Partition 1 (FAT32)", part_offset=lba1 * 512, part_sectors=cnt1)
    fsck_fat(disk0_path, label, "disk0 Partition 2 (FAT16)", part_offset=lba2 * 512, part_sectors=cnt2)
    fsck_fat(disk1_path, label, "disk1 superfloppy (FAT12)")


def run_rv64_unpriv_check(
    tmp: str,
    elf: str,
    dskast: str,
    tpamb: int,
    drive_a: str,
    disk0_path: str,
    qemu_bin: str,
    extra_qemu: list[str],
) -> None:
    unpriv_par = os.path.join(tmp, "rv64_unpriv.par")
    unpriv_elf = os.path.join(tmp, "tdos-rv64-unpriv.elf")
    with open(unpriv_par, "w") as f:
        f.write(make_par(dskast, tpamb=tpamb, autusr=0x00))
    subprocess.run([ZIG, "build", "par", "--", elf, unpriv_par, "-o", unpriv_elf], cwd=ROOT, check=True)

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "RV64_unpriv")
    qemu_cmd = [
        qemu_bin, "-machine", "virt", "-m", "128M", "-nographic",
        *extra_qemu, "-global", "virtio-mmio.force-legacy=false", "-kernel", unpriv_elf,
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:09:11",
        "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file={disk0_path},readonly=on",
        "-device", "virtio-blk-device,drive=d0",
    ]
    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=30.0)
        out = sess.run_cmd("TDFDISK PRINT 0")
        assert "Privileged logon required" in out, (
            f"RV64-unpriv: TDFDISK PRINT 0 did not refuse unprivileged DISKIO read:\n{out}"
        )
        out = sess.run_cmd("FORMAT B: ;N ;Q")
        assert "privileged logon" in out.lower(), (
            f"RV64-unpriv: FORMAT B: did not refuse unprivileged caller:\n{out}"
        )
    finally:
        sess.close()
    print("  [RV64] unprivileged DISKIO refusal (AUTUSR=0x00) PASS")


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
) -> None:
    dskast = (
        "0x80,(0x0101), "  # A: remote tdfsd
        "0x00,(0x0001), "  # B: dev 0 Partition 1
        "0x00,(0x0002), "  # C: dev 0 Partition 2
        "0x01,(0x0000), "  # D: dev 1 auto/superfloppy
        "0x02,(0x0000), "  # E: dev 2 GPT protective disk
        "0x03,(0x0000), "  # F: dev 3 hardware RO disk
        "0x00,(0x0000), "  # G: dev 0 auto -> aliases Partition 1 (B:)
        "0x04,(0x0000)"    # H: dev 4 (not attached in QEMU -> missing physical disk)
    )
    elf, bin_dir = build_bundle(tmp, f"{label}FDISK", arch_mod, plat_mod, elf_name, dskast, tpamb=tpamb)
    drive_a = os.path.join(tmp, f"{label}_driveA")
    sample_bytes = populate_remote_a(drive_a, bin_dir, ext)
    imgs = create_disk_images(tmp, label)

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, f"{label}_fdisk")
    net_dev = "virtio-net-pci" if is_x64 else "virtio-net-device"
    blk_dev = "virtio-blk-pci" if is_x64 else "virtio-blk-device"
    mac = "52:54:00:00:09:01" if label == "RV64" else ("52:54:00:00:09:02" if label == "RV32" else "52:54:00:00:09:03")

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
        "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file={imgs['disk0']}",
        "-device", f"{blk_dev},drive=d0",
        "-drive", f"if=none,id=d1,format=raw,cache=writethrough,file={imgs['disk1']}",
        "-device", f"{blk_dev},drive=d1",
        "-drive", f"if=none,id=d2,format=raw,cache=writethrough,file={imgs['disk2_gpt']}",
        "-device", f"{blk_dev},drive=d2",
        "-drive", f"if=none,id=d3,format=raw,cache=writethrough,file={imgs['disk3_ro']},readonly=on",
        "-device", f"{blk_dev},drive=d3",
    ]

    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=30.0)

        # 1) TDFDISK LIST: all 4 devices in exact order (72 MB, 2 MB, 4 MB, 4 MB [RO])
        out = sess.run_cmd("TDFDISK LIST")
        assert re.search(r"Disk 0:.*72 MB.*\[R/W\]", out), f"{label}: Disk 0 missing/wrong in LIST:\n{out}"
        assert re.search(r"Disk 1:.*2 MB.*\[R/W\]", out), f"{label}: Disk 1 missing/wrong in LIST:\n{out}"
        assert re.search(r"Disk 2:.*4 MB.*\[R/W\]", out), f"{label}: Disk 2 missing/wrong in LIST:\n{out}"
        assert re.search(r"Disk 3:.*4 MB.*\[RO\]", out), f"{label}: Disk 3 [RO] missing/wrong in LIST:\n{out}"

        # 2) TDFDISK Microsoft MBR partitioning on blank Disk 0
        out = sess.run_cmd("TDFDISK ADD 0 1 FAT32 40 ;N")
        assert "Partition 1 added on Disk 0" in out, f"{label}: ADD 0 1 failed:\n{out}"
        out = sess.run_cmd("TDFDISK ADD 0 2 FAT16 ;N")
        assert "Partition 2 added on Disk 0" in out, f"{label}: ADD 0 2 failed:\n{out}"
        out = sess.run_cmd("TDFDISK ACTIVE 0 1 ;N")
        assert "Partition 1 marked active" in out, f"{label}: ACTIVE 0 1 failed:\n{out}"
        out = sess.run_cmd("TDFDISK ACTIVE 0 2 ;N")
        assert "Partition 2 marked active" in out, f"{label}: ACTIVE 0 2 failed:\n{out}"

        out = sess.run_cmd("TDFDISK PRINT 0")
        assert re.search(r"1\s+\s+0x0C\s+FAT32 LBA\s+2048\s+81920\s+40", out), (
            f"{label}: P1 unexpected in TDFDISK PRINT 0:\n{out}"
        )
        assert re.search(r"2\s+\*\s+0x0[46E]\s+FAT16[^\n]*\s+83968\s+63488\s+31", out), (
            f"{label}: P2 active unexpected in TDFDISK PRINT 0:\n{out}"
        )

        # 3) TDFDISK interactive menu on blank 2 MiB Disk 1 (63-sector alignment)
        sess.proc.stdin.write(b"TDFDISK 1\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"N)ew D)elete T)ype A)ctive P)rint W)rite S)elect Q)uit: ", timeout=20.0)
        sess.proc.stdin.write(b"N\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"Partition slot (1-4): ", timeout=15.0)
        sess.proc.stdin.write(b"1\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"Size in MB (0 or Enter for max): ", timeout=15.0)
        sess.proc.stdin.write(b"\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"Type (AUTO, FAT12, FAT16, FAT32, or hex) [AUTO]: ", timeout=15.0)
        sess.proc.stdin.write(b"FAT12\r")
        sess.proc.stdin.flush()
        out = sess.wait_for(b"N)ew D)elete T)ype A)ctive P)rint W)rite S)elect Q)uit: ", timeout=15.0).decode("latin1", "replace")
        assert "Slot 1: 0x01 FAT12, LBA 63" in out, f"{label}: Interactive N did not align to LBA 63:\n{out}"
        sess.proc.stdin.write(b"W\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"Write MBR to Disk 1 (y/N)? ", timeout=15.0)
        sess.proc.stdin.write(b"Y")
        sess.proc.stdin.flush()
        out = sess.wait_for(b"N)ew D)elete T)ype A)ctive P)rint W)rite S)elect Q)uit: ", timeout=15.0).decode("latin1", "replace")
        assert "MBR written to Disk 1" in out, f"{label}: Interactive W failed:\n{out}"
        sess.proc.stdin.write(b"Q\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"0A}", timeout=15.0)

        out = sess.run_cmd("TDFDISK PRINT 1")
        assert re.search(r"1\s+\s+0x01\s+FAT12\s+63\s+4033\s+", out), (
            f"{label}: LBA 63 partition missing in TDFDISK PRINT 1:\n{out}"
        )
        out = sess.run_cmd("TDFDISK DEL 1 1 ;N")
        assert "Partition 1 deleted on Disk 1" in out, f"{label}: DEL 1 1 failed:\n{out}"

        # 4) FORMAT FAT32 (B:), FAT16 (C:), and FAT12 (D: superfloppy) + immediate file I/O (NO reboot!)
        out = sess.run_cmd("FORMAT B: ;N ;Q ;L=TDOSFAT32", timeout=30.0)
        assert "Drive B: formatted as FAT32" in out, f"{label}: FORMAT B: failed:\n{out}"

        t_fmt16_0 = time.monotonic()
        out = sess.run_cmd("FORMAT C: ;N ;L=TDOSFAT16", timeout=90.0)
        t_fmt16 = time.monotonic() - t_fmt16_0
        assert "Drive C: formatted as FAT16" in out, f"{label}: FORMAT C: failed:\n{out}"
        assert "Verifying... 100%" in out, f"{label}: FORMAT C: missing verify progress output:\n{out}"
        assert t_fmt16 < 6.0, f"{label}: FORMAT C: took {t_fmt16:.2f}s (expected < 6.0s)"
        print(f"  [{label}] FORMAT C: (31 MiB FAT16 + batched verify) completed in {t_fmt16:.2f}s")

        out = sess.run_cmd("FORMAT D: ;N ;S ;FAT12 ;L=FLOPPY12", timeout=30.0)
        assert "Drive D: formatted as FAT12" in out, f"{label}: FORMAT D: failed:\n{out}"

        out = sess.run_cmd("MKDIR B:SUB")
        assert "Unable" not in out and "not found" not in out, f"{label}: MKDIR B:SUB failed:\n{out}"
        for cmd, host_out in (
            ("COPY A:SAMPLE.TXT B:/SUB/TEST32.TXT ;N", None),
            ("COPY B:/SUB/TEST32.TXT A:OUT32.TXT ;N", "OUT32.TXT"),
            ("COPY A:SAMPLE.TXT C:TEST16.TXT ;N", None),
            ("COPY C:TEST16.TXT A:OUT16.TXT ;N", "OUT16.TXT"),
            ("COPY A:SAMPLE.TXT D:TEST12.TXT ;N", None),
            ("COPY D:TEST12.TXT A:OUT12.TXT ;N", "OUT12.TXT"),
        ):
            out = sess.run_cmd(cmd, timeout=30.0)
            assert "copied to" in out, f"{label}: `{cmd}` failed:\n{out}"
            if host_out is not None:
                with open(os.path.join(drive_a, host_out), "rb") as f:
                    got = f.read()
                assert got == sample_bytes, (
                    f"{label}: {host_out} mismatch ({len(got)} vs {len(sample_bytes)})"
                )

        # Fault 1: FAT superfloppy protection on Disk 1 (D: holds FAT12 + TEST12.TXT)
        out = sess.run_cmd("TDFDISK ADD 1 1 AUTO ;N")
        assert "holds a FAT volume" in out, f"{label}: TDFDISK ADD on superfloppy not refused:\n{out}"
        out = sess.run_cmd("DIR D:")
        assert "  TEST12.TXT" in out, f"{label}: D:TEST12.TXT missing after refused ADD:\n{out}"

        sess.proc.stdin.write(b"TDFDISK INIT 1\r")
        sess.proc.stdin.flush()
        out_warn = sess.wait_for(b"(y/N)? ", timeout=15.0).decode("latin1", "replace")
        assert "holds a FAT volume" in out_warn, f"{label}: TDFDISK INIT 1 missing FAT warning:\n{out_warn}"
        sess.proc.stdin.write(b"N")
        sess.proc.stdin.flush()
        out_cancel = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "Cancelled" in out_cancel, f"{label}: TDFDISK INIT 1 N did not cancel:\n{out_cancel}"
        out = sess.run_cmd("DIR D:")
        assert "  TEST12.TXT" in out, f"{label}: D:TEST12.TXT missing after cancelled INIT:\n{out}"

        sess.proc.stdin.write(b"TDFDISK 1\r")
        sess.proc.stdin.flush()
        out_int = sess.wait_for(
            b"N)ew D)elete T)ype A)ctive P)rint W)rite S)elect Q)uit: ",
            timeout=15.0,
        ).decode("latin1", "replace")
        assert "holds a FAT volume" in out_int, f"{label}: Interactive TDFDISK 1 missing FAT warning:\n{out_int}"
        sess.proc.stdin.write(b"Q\r")
        sess.proc.stdin.flush()
        sess.wait_for(b"0A}", timeout=15.0)

        out = sess.run_cmd("FORMAT B: ;V", timeout=90.0)
        assert "Drive B: verified" in out, f"{label}: FORMAT B: ;V failed:\n{out}"
        assert "Verifying... 100%" in out, f"{label}: FORMAT B: ;V missing verify progress output:\n{out}"
        out = sess.run_cmd("DIR B:/SUB")
        assert "  TEST32.TXT" in out, f"{label}: DIR B:/SUB missing TEST32.TXT after ;V:\n{out}"

        # 5) Safety checks: GPT, hardware RO, missing disk, ;S safety, software RO, invalid FAT32 size, 2-session busy refusal
        out = sess.run_cmd("TDFDISK INIT 2 ;N")
        assert "0xEE" in out or "GPT" in out, f"{label}: TDFDISK INIT 2 did not refuse GPT:\n{out}"
        out = sess.run_cmd("FORMAT E: ;N")
        assert "GPT" in out, f"{label}: FORMAT E: did not refuse GPT:\n{out}"

        out = sess.run_cmd("TDFDISK INIT 3 ;N")
        assert "read-only" in out.lower(), f"{label}: TDFDISK INIT 3 did not refuse RO:\n{out}"
        out = sess.run_cmd("FORMAT F: ;N")
        assert "read-only" in out.lower(), f"{label}: FORMAT F: did not refuse RO:\n{out}"

        # Smaller Point 3: missing physical Disk 4 (H:)
        out = sess.run_cmd("FORMAT H: ;N ;Q")
        assert "not ready" in out.lower() and "not present" in out.lower(), (
            f"{label}: FORMAT H: missing disk did not report not ready/not present:\n{out}"
        )
        assert "read-only" not in out.lower(), f"{label}: FORMAT H: falsely reported read-only:\n{out}"

        # Smaller Point 2: ;S superfloppy safety
        out = sess.run_cmd("FORMAT B: ;N ;Q ;S")
        assert "fixed partition" in out.lower(), f"{label}: FORMAT B: ;S not refused on fixed partition:\n{out}"

        sess.proc.stdin.write(b"FORMAT G: ;S\r")
        sess.proc.stdin.flush()
        out_s_warn = sess.wait_for(b"(y/N)? ", timeout=15.0).decode("latin1", "replace")
        assert "erase the MBR" in out_s_warn and "ALL partitions" in out_s_warn, (
            f"{label}: FORMAT G: ;S missing MBR erase warning:\n{out_s_warn}"
        )
        sess.proc.stdin.write(b"N")
        sess.proc.stdin.flush()
        out_s_cancel = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "cancelled" in out_s_cancel.lower(), f"{label}: FORMAT G: ;S N did not cancel:\n{out_s_cancel}"

        out = sess.run_cmd("SET D: ;+R")
        assert "read-only" in out.lower(), f"{label}: SET D: ;+R failed:\n{out}"
        out = sess.run_cmd("FORMAT D: ;N ;Q")
        assert "read-only" in out.lower(), f"{label}: FORMAT D: on SW RO not refused:\n{out}"
        out = sess.run_cmd("SET D: ;-R")
        assert "read/write" in out.lower(), f"{label}: SET D: ;-R failed:\n{out}"

        out = sess.run_cmd("FORMAT D: ;N ;Q ;FAT32")
        assert "incompatible" in out.lower(), f"{label}: FORMAT D: ;FAT32 not refused:\n{out}"

        # 2-session busy safety
        out = sess.run_cmd("SESSION NEW")
        m_sid = re.search(r"Session (\d+) started", out)
        assert m_sid is not None, f"{label}: SESSION NEW failed:\n{out}"
        sid2 = int(m_sid.group(1))
        out = sess.run_cmd(f"SESTST PTY {sid2} B:")
        assert "PTY SENT" in out
        pty_wait(sess, sid2, "B}", label)
        out = sess.run_cmd(f"SESTST PTY {sid2} CD /SUB")
        assert "PTY SENT" in out
        pty_wait(sess, sid2, "B/SUB}", label)
        out = sess.run_cmd(f"SESTST PTY {sid2} SESTST LOCK B:TEST32.TXT 0 HOLD")
        assert "PTY SENT" in out
        pty_wait(sess, sid2, "LOCK HELD 0", label)

        out = sess.run_cmd("FORMAT B: ;N ;Q")
        assert "in use by an open file" in out, f"{label}: FORMAT B: while locked not refused:\n{out}"
        # Fault 2: overlapping drive alias G: refused while B: has open file
        out = sess.run_cmd("FORMAT G: ;N ;Q")
        assert "in use" in out, f"{label}: FORMAT G: (alias of B:) while B: open not refused:\n{out}"
        out = sess.run_cmd("TDFDISK DEL 0 1 ;N")
        assert "in use by an open file" in out, f"{label}: TDFDISK DEL 0 1 while locked not refused:\n{out}"

        out = sess.run_cmd("FORMAT C: ;N ;Q ;L=REFORM16", timeout=30.0)
        assert "Drive C: formatted as FAT16" in out, (
            f"{label}: FORMAT C: (different partition on Disk 0) failed while B: locked:\n{out}"
        )

        out = sess.run_cmd(f"SESTST PTYRAW {sid2} Q")
        assert "PTY SENT" in out
        p2 = pty_wait(sess, sid2, "LOCK RELEASED OK", label)
        if "B/SUB}" not in p2:
            pty_wait(sess, sid2, "B/SUB}", label)

        out = sess.run_cmd(f"SESSION END {sid2}")
        assert f"Session {sid2} ended" in out, f"{label}: SESSION END {sid2} failed:\n{out}"

        out = sess.run_cmd("COPY A:SAMPLE.TXT C:AFTER.TXT ;N", timeout=30.0)
        assert "copied to" in out, f"{label}: COPY to C:AFTER.TXT failed:\n{out}"
        out = sess.run_cmd("COPY C:AFTER.TXT A:OUTAFT.TXT ;N", timeout=30.0)
        assert "copied to" in out, f"{label}: readback C:AFTER.TXT failed:\n{out}"
        with open(os.path.join(drive_a, "OUTAFT.TXT"), "rb") as f:
            assert f.read() == sample_bytes, f"{label}: OUTAFT.TXT mismatch!"

        # Fault 2 (part 2): overlapping alias G: mount + cache/mount invalidation on FORMAT B:
        out = sess.run_cmd("DIR G:")
        assert "SUB" in out, f"{label}: DIR G: did not show SUB before reformat:\n{out}"
        out = sess.run_cmd("FORMAT B: ;N ;Q ;L=ALIAS32", timeout=30.0)
        assert "Drive B: formatted as FAT32" in out, f"{label}: FORMAT B: ;L=ALIAS32 failed:\n{out}"
        out = sess.run_cmd("DIR G:")
        assert "SUB" not in out, f"{label}: DIR G: still showed stale SUB after FORMAT B:\n{out}"
        out = sess.run_cmd("COPY A:SAMPLE.TXT G:NEWALIAS.TXT ;N", timeout=30.0)
        assert "copied to" in out, f"{label}: COPY to G:NEWALIAS.TXT failed:\n{out}"
        out = sess.run_cmd("DIR B:")
        assert "NEWALIAS.TXT" in out, f"{label}: DIR B: missing NEWALIAS.TXT written via G:\n{out}"

        # Fault 4: T-25 Lock/Unlock Drive & auto-unlock on SESSION END
        out = sess.run_cmd("SESSION NEW")
        m_sid = re.search(r"Session (\d+) started", out)
        assert m_sid is not None, f"{label}: SESSION NEW (LOCKDRV) failed:\n{out}"
        sid_lock = int(m_sid.group(1))
        out = sess.run_cmd(f"SESTST PTY {sid_lock} SESTST LOCKDRV B:")
        assert "PTY SENT" in out
        pty_wait(sess, sid_lock, "LOCKDRV HELD 0", label)

        out = sess.run_cmd("COPY A:SAMPLE.TXT B:BLK.TXT ;N", timeout=15.0)
        assert "copied to" not in out, f"{label}: COPY to locked B: succeeded unexpectedly:\n{out}"
        out = sess.run_cmd("COPY A:SAMPLE.TXT G:BLK.TXT ;N", timeout=15.0)
        assert "copied to" not in out, f"{label}: COPY to overlapping alias G: succeeded unexpectedly:\n{out}"
        out = sess.run_cmd("FORMAT G: ;N ;Q")
        assert ("in use" in out or "locked" in out), (
            f"{label}: FORMAT G: while B: T-25 locked not refused:\n{out}"
        )
        out = sess.run_cmd("TDFDISK DEL 0 1 ;N")
        assert "in use or locked" in out, (
            f"{label}: TDFDISK DEL 0 1 while B: T-25 locked not refused:\n{out}"
        )
        out = sess.run_cmd("DIR C:")
        assert "  AFTER.TXT" in out, f"{label}: DIR C: (non-overlapping P2) failed while B: locked:\n{out}"

        # End Session WITHOUT sending 'Q' -> auto-unlocks T-25 drive lock
        out = sess.run_cmd(f"SESSION END {sid_lock}")
        assert f"Session {sid_lock} ended" in out, f"{label}: SESSION END {sid_lock} failed:\n{out}"

        out = sess.run_cmd("COPY A:SAMPLE.TXT B:POSTLOCK.TXT ;N", timeout=30.0)
        assert "copied to" in out, f"{label}: COPY to B:POSTLOCK.TXT after auto-unlock failed:\n{out}"
        out = sess.run_cmd("DIR G:")
        assert "POSTLOCK.TXT" in out, f"{label}: DIR G: missing POSTLOCK.TXT after auto-unlock:\n{out}"

        # Fault 4 (concurrent FORMAT C:): background FORMAT C: holds T-25 lock across verify + flush
        out = sess.run_cmd("SESSION NEW")
        m_sid = re.search(r"Session (\d+) started", out)
        assert m_sid is not None, f"{label}: SESSION NEW (CONC16) failed:\n{out}"
        sid_conc = int(m_sid.group(1))
        out = sess.run_cmd(f"SESTST PTY {sid_conc} FORMAT C: ;N ;L=CONC16")
        assert "PTY SENT" in out
        p_conc = pty_wait(sess, sid_conc, "Verifying...", label, max_rounds=40, ticks=1)
        if "Drive C: formatted as FAT16" not in p_conc:
            out = sess.run_cmd("COPY A:SAMPLE.TXT C:RACE.TXT ;N", timeout=15.0)
            p_conc += pty_read_once(sess, sid_conc, ticks=1)
            if "Drive C: formatted as FAT16" not in p_conc:
                assert "copied to" not in out, (
                    f"{label}: concurrent COPY to C: succeeded while FORMAT C: held T-25 lock:\n{out}"
                )
        if "Drive C: formatted as FAT16" not in p_conc:
            pty_wait(sess, sid_conc, "Drive C: formatted as FAT16", label, max_rounds=60, ticks=5)
        out = sess.run_cmd(f"SESSION END {sid_conc}")
        assert f"Session {sid_conc} ended" in out, f"{label}: SESSION END {sid_conc} failed:\n{out}"
        out = sess.run_cmd("COPY A:SAMPLE.TXT C:FINAL16.TXT ;N", timeout=30.0)
        assert "copied to" in out, f"{label}: post-CONC16 COPY to C:FINAL16.TXT failed:\n{out}"

        # 6) Clean SHUTDOWN + host Microsoft MBR & fsck.fat verification
        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=15.0)
    finally:
        sess.close()

    verify_host_images(imgs, label)
    if label == "RV64":
        run_rv64_unpriv_check(tmp, elf, dskast, tpamb, drive_a, imgs["disk0"], qemu_bin, extra_qemu)
    print(f"{label} TDFDISK + FORMAT suite (Tests 1-6 + PR #29 review checks + Microsoft MBR + fsck.fat) PASS")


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

    with tempfile.TemporaryDirectory(prefix="tdos-fdisk-format-") as tmp:
        for a in req:
            label, arch_mod, plat_mod, elf_name, ext, is_x64, qemu_bin, extra_qemu, tpamb = arch_map[a]
            run_arch_suite(tmp, label, arch_mod, plat_mod, elf_name, ext, is_x64, qemu_bin, extra_qemu, tpamb=tpamb)

    print(f"ALL TDFDISK + FORMAT TESTS PASSED ({', '.join(a.upper() for a in req)})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
