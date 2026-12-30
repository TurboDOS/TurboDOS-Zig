#!/usr/bin/env python3
"""Phase 2 Step 2 (FAT12/16/32 Writing) end-to-end QEMU test across RV64, RV32, and x86-64.

Runs Linux `fsck.fat -n -v` on the affected FAT disk image(s) after EVERY test step
(while QEMU is idle at the shell prompt after command flush, and again after SHUTDOWN):
1. MKDIR (FAT32 MBR partition, FAT16, FAT12, nested dirs, dotted dir name) -> fsck.fat
2. COPY onto FAT32/FAT16/FAT12 (0-byte, non-128-multiple with 0x1A, multi-cluster >20 KiB,
   overwrite ;N) + byte-exact readback to A: -> fsck.fat
3. RENAME (same-dir file, LFN-backed file, cross-dir file move, cross-dir dir move) -> fsck.fat
4. SET (;+G/;-G verified with USER 3, ;+R/;-R verified with DELETE, SET B: ;+R software R/O) -> fsck.fat
5. DELETE (LFN-backed file, wildcard *.TMP ;N, large multi-cluster file + FSInfo check) -> fsck.fat
6. RMDIR (refuses non-empty, refuses CWD, removes empty dirs) -> fsck.fat
7. DO with parameters on local FAT32 (creates/runs/deletes .DO$ on B:) -> fsck.fat
8. RV64 edge cases: FAT12 disk-full graceful failure -> fsck.fat, and QEMU blkdebug
   write_aio error injection (Write Error Retry + Abort) -> fsck.fat.
"""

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

FAT32_PART_LBA = 2048
FAT32_PART_OFF = FAT32_PART_LBA * 512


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


def build_fat_bundle(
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


def create_rw_images(tmp: str, tag: str) -> dict[str, str]:
    stage = os.path.join(tmp, f"rw_stage_{tag}")
    os.makedirs(stage, exist_ok=True)

    p_lfn1 = os.path.join(stage, "LongFileNameRename.txt")
    p_lfn2 = os.path.join(stage, "AnotherLongNameDelete.txt")
    p_param_do = os.path.join(stage, "PARAM.DO")
    p_globro = os.path.join(stage, "GLOBRO.TXT")
    with open(p_lfn1, "wb") as f:
        f.write(b"LFN file to be renamed via 8.3!\r\n")
    with open(p_lfn2, "wb") as f:
        f.write(b"LFN file to be deleted via 8.3!\r\n")
    with open(p_param_do, "wb") as f:
        f.write(b"TYPE B:EXACT2.BIN\r\nVER\r\n")
    with open(p_globro, "wb") as f:
        f.write(b"ORIG_GLOBAL")

    # B: MBR-partitioned FAT32 (36 MiB)
    fat32_img = os.path.join(tmp, f"{tag}_rw_fat32.img")
    total_mb = 36
    with open(fat32_img, "wb") as f:
        f.truncate(total_mb * 1024 * 1024)
    run_tool(["sfdisk", fat32_img], input_bytes=f"label: dos\n{FAT32_PART_LBA},,c\n".encode("ascii"))
    part_img = os.path.join(tmp, f"{tag}_rw_fat32_part.img")
    with open(part_img, "wb") as f:
        f.truncate(total_mb * 1024 * 1024 - FAT32_PART_OFF)
    run_tool(["mkfs.fat", "-F", "32", "-n", "TDOSRW32", part_img])
    # Add two Linux/mtools VFAT LFN files + PARAM.DO + Global (+s) GLOBRO.TXT for FATTEST.
    run_tool(["mcopy", "-o", "-i", part_img, p_lfn1, "::LongFileNameRename.txt"])
    run_tool(["mcopy", "-o", "-i", part_img, p_lfn2, "::AnotherLongNameDelete.txt"])
    run_tool(["mcopy", "-o", "-i", part_img, p_param_do, "::PARAM.DO"])
    run_tool(["mcopy", "-o", "-i", part_img, p_globro, "::GLOBRO.TXT"])
    run_tool(["mattrib", "+s", "-i", part_img, "::GLOBRO.TXT"])
    with open(part_img, "rb") as src, open(fat32_img, "r+b") as dst:
        dst.seek(FAT32_PART_OFF)
        shutil.copyfileobj(src, dst)
    os.unlink(part_img)

    # C: FAT16 superfloppy (8 MiB, -s 2)
    fat16_img = os.path.join(tmp, f"{tag}_rw_fat16.img")
    with open(fat16_img, "wb") as f:
        f.truncate(8 * 1024 * 1024)
    run_tool(["mkfs.fat", "-F", "16", "-s", "2", "-n", "TDOSRW16", fat16_img])

    # D: FAT12 superfloppy (1.44 MiB)
    fat12_img = os.path.join(tmp, f"{tag}_rw_fat12.img")
    with open(fat12_img, "wb") as f:
        f.truncate(1440 * 1024)
    run_tool(["mkfs.fat", "-F", "12", "-n", "TDOSRW12", fat12_img])

    # Sanity baseline fsck before boot
    fsck_fat(fat32_img, tag, "baseline B: FAT32", FAT32_PART_OFF)
    fsck_fat(fat16_img, tag, "baseline C: FAT16")
    fsck_fat(fat12_img, tag, "baseline D: FAT12")

    return {"fat32": fat32_img, "fat16": fat16_img, "fat12": fat12_img}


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


def populate_remote_a(drive_a: str, bin_dir: str, ext: str) -> dict[str, bytes]:
    os.makedirs(drive_a, exist_ok=True)
    cmds = [
        "DIR", "TYPE", "CD", "DRIVE", "DUMP", "COPY", "DELETE",
        "RENAME", "MKDIR", "RMDIR", "SET", "SHOW", "VER", "USER", "DO", "SHUTDOWN",
        "FATTEST",
    ]
    global_cmds = {"VER", "USER", "TYPE", "DIR", "CD", "DELETE", "SHUTDOWN"}
    for name in cmds:
        src = os.path.join(bin_dir, f"{name}.{ext}")
        dst = os.path.join(drive_a, f"{name}.{ext}")
        shutil.copy(src, dst)
        if name in global_cmds:
            os.setxattr(dst, "user.turbodos.attr", b"\x10")

    zero_bytes = b""
    exact_bytes = b"EXACT_BIN_WITH_EOF_" + bytes([0x1A, 0x00, 0x55, 0xAA, 0x1A]) + b"_TAIL_END!\r\n"
    big_bytes = bytes(((i * 97 + (i >> 4) + 0x1A) & 0xFF) for i in range(23456))
    tmp_bytes = b"Temporary file payload\r\n"

    for fname, data in (
        ("ZERO.BIN", zero_bytes),
        ("EXACT.BIN", exact_bytes),
        ("BIG.BIN", big_bytes),
        ("T1.TMP", tmp_bytes),
        ("T2.TMP", tmp_bytes),
        ("T3.TMP", tmp_bytes),
    ):
        with open(os.path.join(drive_a, fname), "wb") as f:
            f.write(data)
    return {"zero": zero_bytes, "exact": exact_bytes, "big": big_bytes}


def run_arch_rw_suite(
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
        "0x80,(0x0101), "
        "0x00,(0x0000), "
        "0x01,(0x0000), "
        "0x02,(0x0000)"
    )
    elf, bin_dir = build_fat_bundle(tmp, f"{label}FATRW", arch_mod, plat_mod, elf_name, dskast, tpamb=tpamb)
    drive_a = os.path.join(tmp, f"{label}_rw_driveA")
    payloads = populate_remote_a(drive_a, bin_dir, ext)
    imgs = create_rw_images(tmp, label)

    def check_all(step: str) -> None:
        fsck_fat(imgs["fat32"], label, f"{step} (B: FAT32)", FAT32_PART_OFF)
        fsck_fat(imgs["fat16"], label, f"{step} (C: FAT16)")
        fsck_fat(imgs["fat12"], label, f"{step} (D: FAT12)")

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, f"{label}_rw")
    net_dev = "virtio-net-pci" if is_x64 else "virtio-net-device"
    blk_dev = "virtio-blk-pci" if is_x64 else "virtio-blk-device"
    mac = "52:54:00:00:07:01" if label == "RV64" else ("52:54:00:00:07:02" if label == "RV32" else "52:54:00:00:07:03")

    if is_x64:
        qemu_cmd = [qemu_bin, "-no-reboot", *EXTRA_X64, "-m", "128", "-nographic", "-kernel", elf]
    else:
        qemu_cmd = [
            qemu_bin, "-machine", "virt", "-m", "128", "-nographic",
            *extra_qemu, "-global", "virtio-mmio.force-legacy=false", "-kernel", elf,
        ]
    qemu_cmd += [
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", f"{net_dev},netdev=n0,mac={mac}",
        "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file={imgs['fat32']}",
        "-device", f"{blk_dev},drive=d0",
        "-drive", f"if=none,id=d1,format=raw,cache=writethrough,file={imgs['fat16']}",
        "-device", f"{blk_dev},drive=d1",
        "-drive", f"if=none,id=d2,format=raw,cache=writethrough,file={imgs['fat12']}",
        "-device", f"{blk_dev},drive=d2",
    ]

    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)

        # 1) MKDIR across FAT32, FAT16, FAT12 (single, nested, dotted) -> fsck.fat!
        for cmd in ("MKDIR B:WORK", "MKDIR B:WORK/DEEP", "MKDIR B:DIR.OLD", "MKDIR C:CDIR", "MKDIR D:DDIR"):
            out = sess.run_cmd(cmd)
            assert "Unable" not in out and "not found" not in out and "not supported" not in out, f"{label}: `{cmd}` failed:\n{out}"
        check_all("after MKDIR")

        # 2) COPY onto FAT32, FAT16, FAT12 + overwrite + byte-exact readback -> fsck.fat!
        for cmd in (
            "COPY A:ZERO.BIN B: ;N",
            "COPY A:EXACT.BIN B: ;N",
            "COPY A:EXACT.BIN B: ;N",  # overwrite existing
            "COPY A:EXACT.BIN B:WORK/DEEP/ ;N",
            "COPY A:BIG.BIN B: ;N",
            "COPY A:EXACT.BIN C: ;N",
            "COPY A:BIG.BIN C: ;N",
            "COPY A:EXACT.BIN D: ;N",
            "COPY A:BIG.BIN D: ;N",
        ):
            out = sess.run_cmd(cmd)
            assert "copied to" in out, f"{label}: `{cmd}` failed:\n{out}"
        check_all("after COPY to B:/C:/D:")

        # Verify local FAT32 write stamped real master date/time (not 1980-01-01 00:00).
        out = sess.run_cmd("DIR B:EXACT.BIN ;D")
        valid_dates = {
            time.strftime("%Y-%m-%d", time.localtime()),
            time.strftime("%Y-%m-%d", time.gmtime()),
        }
        m_dt = re.search(r"EXACT\s*\.BIN\s+\d+\s+(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2})", out)
        assert m_dt is not None, f"{label}: DIR B:EXACT.BIN ;D missing timestamp:\n{out}"
        assert m_dt.group(1) != "1980-01-01" and m_dt.group(1) in valid_dates, (
            f"{label}: DIR B:EXACT.BIN ;D wrong date {m_dt.group(1)} (expected one of {valid_dates}):\n{out}"
        )

        for cmd, host_f, expected in (
            ("COPY B:ZERO.BIN A:ZERO_B.BIN ;N", "ZERO_B.BIN", payloads["zero"]),
            ("COPY B:EXACT.BIN A:EXACT_B.BIN ;N", "EXACT_B.BIN", payloads["exact"]),
            ("COPY B:BIG.BIN A:BIG_B.BIN ;N", "BIG_B.BIN", payloads["big"]),
            ("COPY C:BIG.BIN A:BIG_C.BIN ;N", "BIG_C.BIN", payloads["big"]),
            ("COPY D:BIG.BIN A:BIG_D.BIN ;N", "BIG_D.BIN", payloads["big"]),
        ):
            out = sess.run_cmd(cmd)
            assert "copied to" in out, f"{label}: `{cmd}` failed:\n{out}"
            with open(os.path.join(drive_a, host_f), "rb") as f:
                got = f.read()
            assert got == expected, f"{label}: {host_f} mismatch ({len(got)} vs {len(expected)})"

        # 3) RENAME (same-dir file, LFN-backed file, cross-dir file, cross-dir dir) -> fsck.fat!
        for cmd in (
            "RENAME B:EXACT.BIN B:EXACT2.BIN ;N",
            "RENAME B:LONGFI~1.TXT B:SHORT1.TXT ;N",
            "RENAME B:WORK/DEEP/EXACT.BIN B:DIR.OLD/MOVED.BIN ;N",
            "RENAME B:WORK/DEEP B:DEEP2 ;N",
            "RENAME C:EXACT.BIN C:CEXACT.BIN ;N",
            "RENAME D:EXACT.BIN D:DEXACT.BIN ;N",
        ):
            out = sess.run_cmd(cmd)
            assert "renamed " in out, f"{label}: `{cmd}` failed:\n{out}"
        out = sess.run_cmd("TYPE B:SHORT1.TXT")
        assert "LFN file to be renamed via 8.3!" in out, f"{label}: TYPE B:SHORT1.TXT failed:\n{out}"
        check_all("after RENAME (incl LFN + cross-dir dir move)")

        # 4) SET attributes (;+G/;-G, ;+R/;-R, software drive R/O SET B: ;+R/;-R) -> fsck.fat!
        out = sess.run_cmd("SET B:EXACT2.BIN ;+G")
        assert "G" in out, f"{label}: SET +G failed:\n{out}"
        sess.run_cmd("3:", expect_prompt=b"3A}")
        out = sess.run_cmd("TYPE B:EXACT2.BIN", expect_prompt=b"3A}")
        assert "EXACT_BIN_WITH_EOF_" in out, f"{label}: USER 3 TYPE +G file failed:\n{out}"
        sess.run_cmd("0:", expect_prompt=b"0A}")
        sess.run_cmd("SET B:EXACT2.BIN ;-G")
        sess.run_cmd("3:", expect_prompt=b"3A}")
        out = sess.run_cmd("TYPE B:EXACT2.BIN", expect_prompt=b"3A}")
        assert "File not found" in out, f"{label}: USER 3 saw non-Global after ;-G:\n{out}"
        sess.run_cmd("0:", expect_prompt=b"0A}")

        sess.run_cmd("SET B:EXACT2.BIN ;+R")
        out = sess.run_cmd("DELETE B:EXACT2.BIN")
        assert "read-only" in out.lower(), f"{label}: DELETE R/O file not refused:\n{out}"
        sess.run_cmd("SET B:EXACT2.BIN ;-R")

        out = sess.run_cmd("SET B: ;+R")
        assert "read-only" in out.lower(), f"{label}: SET B: ;+R failed:\n{out}"
        out = sess.run_cmd("MKDIR B:NODIR")
        assert "Unable" in out, f"{label}: MKDIR on software R/O B: not refused:\n{out}"
        out = sess.run_cmd("COPY A:EXACT.BIN B:NOPE.BIN ;N")
        assert "read-only" in out.lower(), f"{label}: COPY on software R/O B: not refused:\n{out}"
        sess.run_cmd("SET B: ;-R")
        fsck_fat(imgs["fat32"], label, "after SET", FAT32_PART_OFF)

        # 5) DELETE (LFN-backed file, wildcard *.TMP ;N, multi-cluster BIG.BIN) -> fsck.fat!
        out = sess.run_cmd("COPY A:*.TMP B: ;N")
        assert "T1.TMP" in out and "T3.TMP" in out, f"{label}: COPY *.TMP B: failed:\n{out}"
        for cmd in (
            "DELETE B:ANOTHE~1.TXT",
            "DELETE B:*.TMP ;N",
            "DELETE B:BIG.BIN",
            "DELETE C:BIG.BIN",
            "DELETE D:BIG.BIN",
        ):
            out = sess.run_cmd(cmd)
            assert "not deleted" not in out.lower() and "File not found" not in out, f"{label}: `{cmd}` failed:\n{out}"
        check_all("after DELETE (incl LFN + wildcard + multi-cluster)")

        # 6) RMDIR (refuses non-empty, refuses CWD, removes empty dirs) -> fsck.fat!
        out = sess.run_cmd("RMDIR B:DIR.OLD")
        assert "Unable" in out, f"{label}: RMDIR non-empty B:DIR.OLD not refused:\n{out}"
        sess.run_cmd("B:", expect_prompt=b"B}")
        sess.run_cmd("CD WORK", expect_prompt=b"B/WORK}")
        out = sess.run_cmd("RMDIR B:/WORK", expect_prompt=b"B/WORK}")
        assert "Unable" in out, f"{label}: RMDIR CWD B:/WORK not refused:\n{out}"
        sess.run_cmd("CD /", expect_prompt=b"B}")
        sess.run_cmd("A:", expect_prompt=b"0A}")

        sess.run_cmd("DELETE B:DIR.OLD/MOVED.BIN")
        for cmd in ("RMDIR B:DIR.OLD", "RMDIR B:WORK", "RMDIR B:DEEP2", "RMDIR C:CDIR", "RMDIR D:DDIR"):
            out = sess.run_cmd(cmd)
            assert "Unable" not in out and "not found" not in out, f"{label}: `{cmd}` failed:\n{out}"
        check_all("after RMDIR")

        # 7) DO with parameters on local FAT32 B: (creates/runs/deletes PARAM.DO$ on B:) -> fsck.fat!
        sess.proc.stdin.write(b"DO B:PARAM ARG1\r")
        sess.proc.stdin.flush()
        out = sess.wait_for(b"TurboDOS-Zig", timeout=20.0).decode("latin1", "replace")
        out += sess.wait_for(b"DELETE 0B:PARAM.DO$", timeout=15.0).decode("latin1", "replace")
        out += sess.wait_for(b"\nPARAM.DO$", timeout=15.0).decode("latin1", "replace")
        out += sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        out += sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "EXACT_BIN_WITH_EOF_" in out, f"{label}: DO B:PARAM did not run:\n{out}"
        out = sess.run_cmd("DIR B:PARAM.DO$")
        assert "No file" in out, f"{label}: PARAM.DO$ was not deleted:\n{out}"
        fsck_fat(imgs["fat32"], label, "after DO B:PARAM", FAT32_PART_OFF)

        # 8) FATTEST B: (double-open + T-48 truncate isolation, C-16 f5 partial close,
        #    non-zero user Global (+s) write/setLen refusal) -> fsck.fat!
        out = sess.run_cmd("FATTEST B:", timeout=25.0)
        assert "FATTEST_PASS" in out and "FATTEST_FAIL" not in out, f"{label}: FATTEST B: failed:\n{out}"
        fsck_fat(imgs["fat32"], label, "after FATTEST B:", FAT32_PART_OFF)

        # Clean shutdown + final fsck
        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    check_all("final after SHUTDOWN")
    print(f"{label} FAT32/FAT16/FAT12 write suite + fsck.fat after every step PASS")


def run_edge_cases_rv64(tmp: str) -> None:
    """Tests FAT12 disk-full graceful refusal and QEMU blkdebug write_aio error handling."""
    dskast = "0x80,(0x0101), 0x00,(0x0000), 0x01,(0x0000)"
    elf, bin_dir = build_fat_bundle(tmp, "RV64EDGE", "ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf", dskast)
    drive_a = os.path.join(tmp, "edge_driveA")
    payloads = populate_remote_a(drive_a, bin_dir, "R64")

    # Large 450 KiB file to overflow a 360 KiB FAT12 floppy on C:
    over_bytes = bytes((i & 0xFF) for i in range(450 * 1024))
    with open(os.path.join(drive_a, "OVER.BIN"), "wb") as f:
        f.write(over_bytes)

    # B: FAT16 superfloppy with blkdebug write_aio injection
    img_b = os.path.join(tmp, "edge_fat16.img")
    with open(img_b, "wb") as f:
        f.truncate(8 * 1024 * 1024)
    run_tool(["mkfs.fat", "-F", "16", "-s", "2", "-n", "EDGEFAT", img_b])

    # C: 360 KiB FAT12 superfloppy for disk-full test
    img_c = os.path.join(tmp, "edge_fat12_360k.img")
    with open(img_c, "wb") as f:
        f.truncate(360 * 1024)
    run_tool(["mkfs.fat", "-F", "12", "-n", "TINY12", img_c])

    # Inject a single transient write_aio error on ANY sector of B: (triggers on first write,
    # then 'R' Retry succeeds and completes cleanly!).
    blkdbg_cfg = os.path.join(tmp, "edge_werr.conf")
    with open(blkdbg_cfg, "w") as f:
        f.write(
            "[inject-error]\n"
            'event = "write_aio"\n'
            'errno = "5"\n'
            'once = "on"\n'
        )

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "EDGE")
    qemu_cmd = [
        "qemu-system-riscv64",
        "-machine", "virt",
        "-m", "128",
        "-nographic",
        "-global", "virtio-mmio.force-legacy=false",
        "-kernel", elf,
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:07:09",
        "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file=blkdebug:{blkdbg_cfg}:{img_b}",
        "-device", "virtio-blk-device,drive=d0",
        "-drive", f"if=none,id=d1,format=raw,cache=writethrough,file={img_c}",
        "-device", "virtio-blk-device,drive=d1",
    ]

    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)

        # 1) Write error on B: -> Write Error prompt -> 'R' Retry -> copy succeeds byte-exact!
        sess.proc.stdin.write(b"COPY A:EXACT.BIN B:WRETRY.BIN ;N\r")
        sess.proc.stdin.flush()
        p_out = sess.wait_for(b"[Retry, Ignore, Abort] ", timeout=15.0).decode("latin1", "replace")
        assert "Write Error, Drive B," in p_out, f"Missing Write Error prompt:\n{p_out}"
        sess.proc.stdin.write(b"R")
        sess.proc.stdin.flush()
        r_out = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "copied to" in r_out, f"COPY after Write Error retry failed:\n{r_out}"
        out = sess.run_cmd("COPY B:WRETRY.BIN A:WBACK.BIN ;N")
        assert "copied to" in out
        with open(os.path.join(drive_a, "WBACK.BIN"), "rb") as f:
            assert f.read() == payloads["exact"], "WBACK.BIN mismatch after Write Error retry!"
        fsck_fat(img_b, "RV64EDGE", "after blkdebug Write Error Retry")

        # 2) Disk-full on 360 KiB FAT12 C: -> fails gracefully without corrupting disk!
        out = sess.run_cmd("COPY A:OVER.BIN C:OVER.BIN ;N", timeout=35.0)
        assert "Unable to write destination file" in out, f"Expected disk-full error:\n{out}"
        fsck_fat(img_c, "RV64EDGE", "after FAT12 disk-full")

        # Delete the partial file on C: -> restores full free space & passes fsck.fat!
        sess.run_cmd("DELETE C:OVER.BIN")
        fsck_fat(img_c, "RV64EDGE", "after DELETE partial disk-full file")

        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    fsck_fat(img_b, "RV64EDGE", "final B: after SHUTDOWN")
    fsck_fat(img_c, "RV64EDGE", "final C: after SHUTDOWN")
    print("RV64 edge cases (blkdebug Write Error Retry + FAT12 disk-full) + fsck.fat PASS")

    # 3) Live blkdebug Review #1a: backup FAT fallback (C:, 0 prompts) + all-FAT-copies 'I' Ignore (B:, write refused, O0.BIN intact)
    o0_bytes = payloads["big"][:4096]
    o0_src = os.path.join(tmp, "O0.BIN")
    with open(o0_src, "wb") as f:
        f.write(o0_bytes)

    img_fat_all = os.path.join(tmp, "edge_ign_fat_all.img")
    img_fat_bk = os.path.join(tmp, "edge_ign_fat_bk.img")
    with open(img_fat_all, "wb") as f:
        f.truncate(36 * 1024 * 1024)
    run_tool(["mkfs.fat", "-F", "32", "-n", "IGNFAT32", img_fat_all])
    run_tool(["mcopy", "-o", "-i", img_fat_all, o0_src, "::O0.BIN"])
    shutil.copyfile(img_fat_all, img_fat_bk)

    with open(img_fat_all, "rb") as f:
        bpb32 = f.read(512)
    rsvd32 = struct.unpack_from("<H", bpb32, 14)[0]
    fat32_sz = struct.unpack_from("<I", bpb32, 36)[0]
    fat0_lba = rsvd32
    fat1_lba = rsvd32 + fat32_sz

    cfg_fat_all = os.path.join(tmp, "edge_ign_fat_all.conf")
    with open(cfg_fat_all, "w") as f:
        f.write(
            "[inject-error]\n"
            'event = "read_aio"\n'
            'errno = "5"\n'
            f'sector = "{fat0_lba}"\n\n'
            "[inject-error]\n"
            'event = "read_aio"\n'
            'errno = "5"\n'
            f'sector = "{fat1_lba}"\n'
        )
    cfg_fat_bk = os.path.join(tmp, "edge_ign_fat_bk.conf")
    with open(cfg_fat_bk, "w") as f:
        f.write(
            "[inject-error]\n"
            'event = "read_aio"\n'
            'errno = "5"\n'
            f'sector = "{fat0_lba}"\n'
        )

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "IGNFAT")
    qemu_cmd = [
        "qemu-system-riscv64", "-machine", "virt", "-m", "128", "-nographic",
        "-global", "virtio-mmio.force-legacy=false", "-kernel", elf,
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:07:0A",
        "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file=blkdebug:{cfg_fat_all}:{img_fat_all}",
        "-device", "virtio-blk-device,drive=d0",
        "-drive", f"if=none,id=d1,format=raw,cache=writethrough,file=blkdebug:{cfg_fat_bk}:{img_fat_bk}",
        "-device", "virtio-blk-device,drive=d1",
    ]
    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)
        # C: has only FAT copy 0 failing -> backup FAT copy 1 serves O0.BIN with ZERO prompts!
        out = sess.run_cmd("COPY C:O0.BIN A:O0_BKFAT.BIN ;N")
        assert "copied to" in out and "Read Error" not in out, f"Backup FAT fallback failed:\n{out}"
        with open(os.path.join(drive_a, "O0_BKFAT.BIN"), "rb") as f:
            assert f.read() == o0_bytes, "O0_BKFAT.BIN mismatch via backup FAT!"

        # B: has BOTH FAT copies failing -> 'I' Ignore -> write refuses to allocate from ignored FAT!
        sess.proc.stdin.write(b"COPY A:EXACT.BIN B:NEW.BIN ;N\r")
        sess.proc.stdin.flush()
        p_out = sess.wait_for(b"[Retry, Ignore, Abort] ", timeout=15.0).decode("latin1", "replace")
        assert "Read Error, Drive B," in p_out, f"Expected Read Error on B: FAT:\n{p_out}"
        sess.proc.stdin.write(b"I")
        sess.proc.stdin.flush()
        after = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "copied to" not in after, f"COPY unexpectedly succeeded on ignored FAT:\n{after}"

        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    fsck_fat(img_fat_all, "RV64IGNFAT", "B: after ignored FAT write refusal")
    fsck_fat(img_fat_bk, "RV64IGNFAT", "C: after backup FAT read")
    got_o0 = run_tool(["mtype", "-i", img_fat_all, "::O0.BIN"]).stdout
    assert got_o0 == o0_bytes, f"B:O0.BIN corrupted after ignored FAT write ({len(got_o0)} vs {len(o0_bytes)})!"

    # 4) Live blkdebug Review #1b: root directory read error + 'I' Ignore -> write refused, O0.BIN intact!
    img_root_ign = os.path.join(tmp, "edge_ign_root.img")
    with open(img_root_ign, "wb") as f:
        f.truncate(8 * 1024 * 1024)
    run_tool(["mkfs.fat", "-F", "16", "-s", "2", "-n", "IGNROOT", img_root_ign])
    run_tool(["mcopy", "-o", "-i", img_root_ign, o0_src, "::O0.BIN"])
    with open(img_root_ign, "rb") as f:
        bpb16 = f.read(512)
    rsvd16 = struct.unpack_from("<H", bpb16, 14)[0]
    nfats16 = bpb16[16]
    fatsz16 = struct.unpack_from("<H", bpb16, 22)[0]
    root16_lba = rsvd16 + nfats16 * fatsz16

    cfg_root_ign = os.path.join(tmp, "edge_ign_root.conf")
    with open(cfg_root_ign, "w") as f:
        f.write(
            "[inject-error]\n"
            'event = "read_aio"\n'
            'errno = "5"\n'
            f'sector = "{root16_lba}"\n'
        )

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "IGNROOT")
    qemu_cmd = [
        "qemu-system-riscv64", "-machine", "virt", "-m", "128", "-nographic",
        "-global", "virtio-mmio.force-legacy=false", "-kernel", elf,
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:07:0B",
        "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file=blkdebug:{cfg_root_ign}:{img_root_ign}",
        "-device", "virtio-blk-device,drive=d0",
        "-drive", f"if=none,id=d1,format=raw,cache=writethrough,file={img_c}",
        "-device", "virtio-blk-device,drive=d1",
    ]
    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)
        sess.proc.stdin.write(b"COPY A:EXACT.BIN B:NEW.BIN ;N\r")
        sess.proc.stdin.flush()
        p_out = sess.wait_for(b"[Retry, Ignore, Abort] ", timeout=15.0).decode("latin1", "replace")
        assert "Read Error, Drive B," in p_out, f"Expected Read Error on B: root dir:\n{p_out}"
        sess.proc.stdin.write(b"I")
        sess.proc.stdin.flush()
        after = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "copied to" not in after, f"COPY unexpectedly succeeded on ignored root dir:\n{after}"

        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    fsck_fat(img_root_ign, "RV64IGNROOT", "B: after ignored root dir write refusal")
    got_o0 = run_tool(["mtype", "-i", img_root_ign, "::O0.BIN"]).stdout
    assert got_o0 == o0_bytes, f"B:O0.BIN corrupted after ignored root dir write ({len(got_o0)} vs {len(o0_bytes)})!"

    # 5) Live blkdebug Review #2: persistent write_aio error + 'A' Abort on B: ->
    #    ZERO follow-up prompts on VER, DIR C:, COPY to healthy C:, and SHUTDOWN!
    img_wabt_b = os.path.join(tmp, "edge_wabt_b.img")
    img_wabt_c = os.path.join(tmp, "edge_wabt_c.img")
    for p, vol_name in ((img_wabt_b, "WABTB"), (img_wabt_c, "WABTC")):
        with open(p, "wb") as f:
            f.truncate(8 * 1024 * 1024)
        run_tool(["mkfs.fat", "-F", "16", "-s", "2", "-n", vol_name, p])
    keep_src = os.path.join(tmp, "KEEP.TXT")
    with open(keep_src, "wb") as f:
        f.write(b"Healthy drive C marker\r\n")
    run_tool(["mcopy", "-o", "-i", img_wabt_c, keep_src, "::KEEP.TXT"])

    cfg_wabt = os.path.join(tmp, "edge_wabt.conf")
    with open(cfg_wabt, "w") as f:
        f.write(
            "[inject-error]\n"
            'event = "write_aio"\n'
            'errno = "5"\n'
        )

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "WABT")
    qemu_cmd = [
        "qemu-system-riscv64", "-machine", "virt", "-m", "128", "-nographic",
        "-global", "virtio-mmio.force-legacy=false", "-kernel", elf,
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:07:0C",
        "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file=blkdebug:{cfg_wabt}:{img_wabt_b}",
        "-device", "virtio-blk-device,drive=d0",
        "-drive", f"if=none,id=d1,format=raw,cache=writethrough,file={img_wabt_c}",
        "-device", "virtio-blk-device,drive=d1",
    ]
    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)
        sess.proc.stdin.write(b"COPY A:EXACT.BIN B:WABORT.BIN ;N\r")
        sess.proc.stdin.flush()
        p_out = sess.wait_for(b"[Retry, Ignore, Abort] ", timeout=15.0).decode("latin1", "replace")
        assert "Write Error, Drive B," in p_out, f"Expected Write Error on B::\n{p_out}"
        sess.proc.stdin.write(b"A")
        sess.proc.stdin.flush()
        after = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "Write Error" not in after, f"Unexpected re-prompt after Abort:\n{after}"

        out = sess.run_cmd("VER")
        assert "TurboDOS-Zig" in out and "Write Error" not in out, f"VER after Write Abort failed:\n{out}"
        out = sess.run_cmd("DIR C:")
        assert "KEEP" in out and "Write Error" not in out, f"DIR C: after Write Abort failed:\n{out}"
        out = sess.run_cmd("COPY A:EXACT.BIN C:HEALTHY.BIN ;N")
        assert "copied to" in out and "Write Error" not in out, f"COPY to C: after B: Write Abort failed:\n{out}"
        out = sess.run_cmd("COPY C:HEALTHY.BIN A:HBACK.BIN ;N")
        assert "copied to" in out and "Write Error" not in out
        with open(os.path.join(drive_a, "HBACK.BIN"), "rb") as f:
            assert f.read() == payloads["exact"], "C:HEALTHY.BIN mismatch after B: Write Abort!"

        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    fsck_fat(img_wabt_c, "RV64WABT", "healthy C: after B: Write Abort")
    print("RV64 blkdebug review cases (backup FAT, ignored FAT/root write refusal, write-abort isolation) + fsck.fat PASS")

    # 6) Live blkdebug write-order tests (FAT16 with 512B clusters, 600-byte file):
    #    6a: Permanent write_aio error on FAT0 during COPY -> 'A' Abort -> dir entry NOT updated
    #        to point at unallocated clusters; reboot without fault -> COPY Z.BIN -> fsck.fat clean (no shared clusters!).
    #    6b: Permanent write_aio error on FAT0 during DELETE Z.BIN -> 'A' Abort -> dir entry already
    #        removed BEFORE FAT write failed (worst case harmless lost clusters, never live file -> free cluster).
    f600_bytes = bytes(((i * 37 + 11) & 0xFF) for i in range(600))
    with open(os.path.join(drive_a, "F600.BIN"), "wb") as f:
        f.write(f600_bytes)

    img_ord = os.path.join(tmp, "edge_order_fat16.img")
    with open(img_ord, "wb") as f:
        f.truncate(8 * 1024 * 1024)
    run_tool(["mkfs.fat", "-F", "16", "-s", "1", "-n", "ORD16", img_ord])
    with open(img_ord, "rb") as f:
        bpb_ord = f.read(512)
    ord_fat0_lba = struct.unpack_from("<H", bpb_ord, 14)[0]

    cfg_ord_fat = os.path.join(tmp, "edge_order_fat0.conf")
    with open(cfg_ord_fat, "w") as f:
        f.write(
            "[inject-error]\n"
            'event = "none"\n'
            'iotype = "write"\n'
            'errno = "5"\n'
            f'sector = "{ord_fat0_lba}"\n'
        )

    # 6a-1: COPY N.BIN hits FAT0 write error -> 'A' Abort
    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "ORD6A1")
    qemu_cmd = [
        "qemu-system-riscv64", "-machine", "virt", "-m", "128", "-nographic",
        "-global", "virtio-mmio.force-legacy=false", "-kernel", elf,
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:07:0D",
        "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file=blkdebug:{cfg_ord_fat}:{img_ord}",
        "-device", "virtio-blk-device,drive=d0",
        "-drive", f"if=none,id=d1,format=raw,cache=writethrough,file={img_c}",
        "-device", "virtio-blk-device,drive=d1",
    ]
    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)
        sess.proc.stdin.write(b"COPY A:F600.BIN B:N.BIN ;N\r")
        sess.proc.stdin.flush()
        p_out = sess.wait_for(b"[Retry, Ignore, Abort] ", timeout=15.0).decode("latin1", "replace")
        assert "Write Error, Drive B," in p_out, f"Expected Write Error on FAT0:\n{p_out}"
        sess.proc.stdin.write(b"A")
        sess.proc.stdin.flush()
        after = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "Write Error" not in after, f"Unexpected re-prompt after FAT0 abort:\n{after}"
        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    fsck_fat(img_ord, "RV64ORDER", "6a-1 after FAT0 write abort during COPY N.BIN")

    # 6a-2: Reboot clean without blkdebug -> COPY Z.BIN -> zero shared clusters, byte-exact!
    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "ORD6A2")
    qemu_cmd = [
        "qemu-system-riscv64", "-machine", "virt", "-m", "128", "-nographic",
        "-global", "virtio-mmio.force-legacy=false", "-kernel", elf,
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:07:0E",
        "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file={img_ord}",
        "-device", "virtio-blk-device,drive=d0",
        "-drive", f"if=none,id=d1,format=raw,cache=writethrough,file={img_c}",
        "-device", "virtio-blk-device,drive=d1",
    ]
    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)
        out = sess.run_cmd("COPY A:F600.BIN B:Z.BIN ;N")
        assert "copied to" in out, f"COPY Z.BIN after FAT0 abort failed:\n{out}"
        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    fsck_fat(img_ord, "RV64ORDER", "6a-2 after clean COPY Z.BIN (zero shared clusters)")
    got_z = run_tool(["mtype", "-i", img_ord, "::Z.BIN"]).stdout
    assert got_z == f600_bytes, f"Z.BIN mismatch ({len(got_z)} vs {len(f600_bytes)})!"

    # 6b: Reboot with FAT0 write error -> DELETE B:Z.BIN -> dir reaches disk BEFORE FAT fails!
    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "ORD6B")
    qemu_cmd = [
        "qemu-system-riscv64", "-machine", "virt", "-m", "128", "-nographic",
        "-global", "virtio-mmio.force-legacy=false", "-kernel", elf,
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:07:0F",
        "-drive", f"if=none,id=d0,format=raw,cache=writethrough,file=blkdebug:{cfg_ord_fat}:{img_ord}",
        "-device", "virtio-blk-device,drive=d0",
        "-drive", f"if=none,id=d1,format=raw,cache=writethrough,file={img_c}",
        "-device", "virtio-blk-device,drive=d1",
    ]
    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)
        sess.proc.stdin.write(b"DELETE B:Z.BIN\r")
        sess.proc.stdin.flush()
        p_out = sess.wait_for(b"[Retry, Ignore, Abort] ", timeout=15.0).decode("latin1", "replace")
        assert "Write Error, Drive B," in p_out, f"Expected Write Error on FAT0 during DELETE:\n{p_out}"
        sess.proc.stdin.write(b"A")
        sess.proc.stdin.flush()
        after = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "Write Error" not in after, f"Unexpected re-prompt after DELETE FAT0 abort:\n{after}"
        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    mdir_out = run_tool(["mdir", "-i", img_ord, "::"]).stdout.decode("latin1", "replace")
    assert "Z        BIN" not in mdir_out and "Z.BIN" not in mdir_out, (
        f"Z.BIN still present in directory after FAT0 write abort (dir did not flush before FAT!):\n{mdir_out}"
    )
    res_fsck = subprocess.run(
        ["fsck.fat", "-n", "-v", img_ord],
        env=ENV_WITH_SBIN, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    fsck_out = res_fsck.stdout.decode("latin1", "replace") + res_fsck.stderr.decode("latin1", "replace")
    assert "share clusters" not in fsck_out and "Truncating file" not in fsck_out, (
        f"Unexpected corruption after DELETE FAT0 abort:\n{fsck_out}"
    )
    print("RV64 blkdebug write-order tests (FAT-before-dir COPY + dir-before-FAT DELETE) PASS")


def main() -> int:
    if not os.path.exists(TDFSD_BIN):
        raise RuntimeError(f"tdfsd binary not found at {TDFSD_BIN} (set TDFSD_BIN)")
    with tempfile.TemporaryDirectory(prefix="tdos-fat-rw-") as tmp:
        run_arch_rw_suite(tmp, "RV64", "ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf", "R64", False, "qemu-system-riscv64", [], tpamb=16)
        run_arch_rw_suite(tmp, "RV32", "ARCH_RV32", "PLAT_QEMU_VIRT", "tdos-rv32.elf", "R32", False, "qemu-system-riscv32", rv32_bios_args(), tpamb=8)
        run_arch_rw_suite(tmp, "X64", "ARCH_X86_64", "PLAT_PC", "tdos-x64.elf", "X64", True, "qemu-system-x86_64", [], tpamb=16)
        run_edge_cases_rv64(tmp)

    print("ALL PHASE 2 STEP 2 (FAT WRITING + FSCK.FAT) TESTS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
