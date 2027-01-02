#!/usr/bin/env python3
"""Phase 2 Step 1 (FAT Read-Only) end-to-end QEMU test across RV64, RV32, and x86-64.

Tests:
1. Building RV64, RV32, and x86-64 kernels with `DISK_VIRTIO` + `VFS_FAT32`
   and external Zig utilities (`DIR`, `TYPE`, `CD`, `DRIVE`, `DUMP`, `COPY`,
   `DELETE`, `MKDIR`, `SHOW`, `VER`, `USER`, `SHUTDOWN`, `HELLO`, `FPCHECK`).
2. Creating real host-built FAT images via `sfdisk`, `mkfs.fat`, and `mtools`:
   - `B:` (`vd0`): MBR-partitioned FAT32 (36 MiB, partition 1 at LBA 2048)
   - `C:` (`vd1`): FAT16 superfloppy (4 MiB)
   - `D:` (`vd2`): FAT12 superfloppy (1.44 MiB)
3. Booting RV64, RV32, and x86-64 in QEMU against a private `tdfsd` on `A:`
   and verifying:
   - `B:` prompt (`B}` without user number via `DH=0xFA`), `CD SUB` -> `B/SUB}`,
     `CD DEEP` -> `B/SUB/DEEP}`, `TYPE NESTED.TXT`, `CD /` -> `B}`, `A:` -> `0A}`.
   - `DIR B:`, `DIR B: ;D` (`<DIR>`, `SUB.OLD`, sizes, 4-digit timestamps, `K free`),
     `DIR B:/SUB`, `DIR C:` (FAT16), `DIR D:` (FAT12).
   - `TYPE B:README.TXT`, `TYPE B:/SUB/DEEP/NESTED.TXT`, `TYPE C:FAT16.TXT`,
     `TYPE D:FAT12.TXT`, `DUMP B:EXACT.BIN`, `DRIVE B:`.
   - `COPY B:BIG.BIN A: ;N` (multi-cluster exact binary verified byte-for-byte on host).
   - Running compiled executables directly from local FAT32/FAT16/FAT12 drives:
     `B:LOCALRUN`, `B:FPCHECK`, `C:HELLO`, `D:HELLO`.
   - Strict Global (`ATTR_SYSTEM = 0x04` / `mattrib +s`) enforcement under `USER 3`:
     * `B:GLOBRUN` (`+s`) runs and prints `HELLO_PASS`.
     * `B:LOCALRUN` (unmarked) prints `Command not found`.
     * `TYPE B:PUBLIC.TXT` (`+s`) prints contents.
     * `TYPE B:SECRET.TXT` (unmarked) prints `File not found`.
     * `B:` displays `B}` while preserving `USRSAV = 3` (`A:` restores `3A}`).
   - Strict read-only refusal (`DELETE`, `MKDIR`, `COPY` onto `B:`) and identical
     SHA-256 hashes of all three FAT disk images before and after QEMU exits.
4. Booting RV64 with **`A:` itself as a local FAT32 drive** (`0x00,(0x0000)`):
   - Verifies `A}` prompt, `DIR`, `CD SUB` -> `A/SUB}`, `TYPE NOTE.TXT`, `VER`
     (SRHDRV root fallback from `A/SUB}`), and `3:` -> `VER` (`+s` runs) vs
     `HELLO` (unmarked -> `Command not found`).
"""

import hashlib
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


def run_tool(cmd: list[str], input_bytes: bytes | None = None) -> None:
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


def mtools_spec(img_path: str, offset: int = 0) -> str:
    return f"{img_path}@@{offset}" if offset else img_path


def mcopy_in(img_spec: str, host_path: str, fat_path: str) -> None:
    run_tool(["mcopy", "-o", "-i", img_spec, host_path, f"::{fat_path}"])


def mmd_in(img_spec: str, fat_dir: str) -> None:
    run_tool(["mmd", "-i", img_spec, f"::{fat_dir}"])


def mattrib_in(img_spec: str, flags: str, fat_path: str) -> None:
    run_tool(["mattrib", flags, "-i", img_spec, f"::{fat_path}"])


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
    modules: str = "",
    par: str = "",
) -> tuple[str, str]:
    gen_path = os.path.join(tmp, f"{name}.GEN")
    par_path = os.path.join(tmp, f"{name}.PAR")
    prefix = os.path.join(tmp, f"out_{name}")
    with open(gen_path, "w") as f:
        f.write(
            f"{arch_mod}\n{plat_mod}\nSTDSLAVE\nCONUART\nCKTVIO\nDISK_VIRTIO\nVFS_FAT32\n{modules}\n"
        )
    with open(par_path, "w") as f:
        f.write(make_par(dskast_lines, tpamb=tpamb) + par)
    subprocess.run(
        [ZIG, "build", f"-Dgen={gen_path}", "-p", prefix],
        cwd=ROOT,
        check=True,
    )
    bin_dir = os.path.join(prefix, "bin")
    return os.path.join(bin_dir, elf_name), bin_dir


def create_fat_images(tmp: str, tag: str, bin_dir: str, ext: str) -> dict[str, object]:
    """Creates MBR-partitioned FAT32 (B:), FAT16 (C:), and FAT12 (D:) images."""
    stage = os.path.join(tmp, f"stage_{tag}")
    os.makedirs(stage, exist_ok=True)

    readme_bytes = b"Hello from local FAT32 drive B!\r\nSecond line of README.\r\n"
    nested_bytes = b"Deeply nested file on local FAT32.\r\n"
    subold_bytes = b"Directory with extension SUB.OLD works!\r\n"
    public_bytes = b"GLOBAL_FAT32_PUBLIC_CONTENT\r\n"
    secret_bytes = b"USER0_ONLY_SECRET_CONTENT\r\n"
    # Non-128-multiple exact binary containing 0x1A (^Z) bytes.
    exact_bytes = bytes([0xDE, 0xAD, 0x1A, 0xBE, 0xEF, 0x1A, 0x00, 0x55, 0xAA]) * 19 + b"END"
    # Multi-cluster (>16 KiB) deterministic binary with 0x1A bytes throughout.
    big_bytes = bytes(((i * 73 + (i >> 5) + 0x1A) & 0xFF) for i in range(18777))
    fat16_bytes = b"Hello from local FAT16 drive C!\r\n"
    fat12_bytes = b"Hello from local FAT12 drive D!\r\n"
    run_do_bytes = b"TYPE B:README.TXT\r\nB:LOCALRUN\r\nVER\r\n"

    def write_stage(fname: str, data: bytes) -> str:
        p = os.path.join(stage, fname)
        with open(p, "wb") as f:
            f.write(data)
        return p

    p_readme = write_stage("README.TXT", readme_bytes)
    p_nested = write_stage("NESTED.TXT", nested_bytes)
    p_subold = write_stage("INFO.TXT", subold_bytes)
    p_public = write_stage("PUBLIC.TXT", public_bytes)
    p_secret = write_stage("SECRET.TXT", secret_bytes)
    p_exact = write_stage("EXACT.BIN", exact_bytes)
    p_big = write_stage("BIG.BIN", big_bytes)
    p_fat16 = write_stage("FAT16.TXT", fat16_bytes)
    p_fat12 = write_stage("FAT12.TXT", fat12_bytes)
    p_run_do = write_stage("RUN.DO", run_do_bytes)

    hello_prog = os.path.join(bin_dir, f"HELLO.{ext}")
    fpcheck_prog = os.path.join(bin_dir, f"FPCHECK.{ext}")

    # 1) B: MBR-partitioned FAT32 (36 MiB, partition 1 starts at LBA 2048 = 1 MiB)
    fat32_img = os.path.join(tmp, f"{tag}_fat32.img")
    part_lba = 2048
    part_off = part_lba * 512
    total_mb = 36
    with open(fat32_img, "wb") as f:
        f.truncate(total_mb * 1024 * 1024)
    run_tool(
        ["sfdisk", fat32_img],
        input_bytes=f"label: dos\n{part_lba},,c\n".encode("ascii"),
    )
    part_img = os.path.join(tmp, f"{tag}_fat32_part.img")
    part_size = total_mb * 1024 * 1024 - part_off
    with open(part_img, "wb") as f:
        f.truncate(part_size)
    run_tool(["mkfs.fat", "-F", "32", "-n", "TDOSFAT32", part_img])

    spec32 = mtools_spec(part_img)
    mcopy_in(spec32, p_readme, "README.TXT")
    mcopy_in(spec32, p_exact, "EXACT.BIN")
    mcopy_in(spec32, p_run_do, "RUN.DO")
    mcopy_in(spec32, p_big, "BIG.BIN")
    mcopy_in(spec32, p_public, "PUBLIC.TXT")
    mattrib_in(spec32, "+s", "PUBLIC.TXT")
    mcopy_in(spec32, p_secret, "SECRET.TXT")
    mcopy_in(spec32, hello_prog, f"GLOBRUN.{ext}")
    mattrib_in(spec32, "+s", f"GLOBRUN.{ext}")
    mcopy_in(spec32, hello_prog, f"LOCALRUN.{ext}")
    mcopy_in(spec32, fpcheck_prog, f"FPCHECK.{ext}")
    mmd_in(spec32, "SUB")
    mmd_in(spec32, "SUB/DEEP")
    mcopy_in(spec32, p_nested, "SUB/DEEP/NESTED.TXT")
    mmd_in(spec32, "SUB.OLD")
    mcopy_in(spec32, p_subold, "SUB.OLD/INFO.TXT")

    # Copy formatted partition image into MBR image at offset 1 MiB.
    with open(part_img, "rb") as src, open(fat32_img, "r+b") as dst:
        dst.seek(part_off)
        shutil.copyfileobj(src, dst)
    os.unlink(part_img)

    # 2) C: FAT16 superfloppy (8 MiB, -s 2 -> ~8100 clusters >= 4085)
    fat16_img = os.path.join(tmp, f"{tag}_fat16.img")
    with open(fat16_img, "wb") as f:
        f.truncate(8 * 1024 * 1024)
    run_tool(["mkfs.fat", "-F", "16", "-s", "2", "-n", "TDOSFAT16", fat16_img])
    spec16 = mtools_spec(fat16_img)
    mcopy_in(spec16, p_fat16, "FAT16.TXT")
    mcopy_in(spec16, hello_prog, f"HELLO.{ext}")

    # 3) D: FAT12 superfloppy (1.44 MiB)
    fat12_img = os.path.join(tmp, f"{tag}_fat12.img")
    with open(fat12_img, "wb") as f:
        f.truncate(1440 * 1024)
    run_tool(["mkfs.fat", "-F", "12", "-n", "TDOSFAT12", fat12_img])
    spec12 = mtools_spec(fat12_img)
    mcopy_in(spec12, p_fat12, "FAT12.TXT")
    mcopy_in(spec12, hello_prog, f"HELLO.{ext}")

    return {
        "fat32": fat32_img,
        "fat16": fat16_img,
        "fat12": fat12_img,
        "big_bytes": big_bytes,
    }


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

    def wait_for(self, needle: bytes, timeout: float = 20.0) -> bytes:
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

    def run_cmd(self, cmd: str, expect_prompt: bytes = b"0A}", timeout: float = 20.0) -> str:
        self.proc.stdin.write(cmd.encode("latin1") + b"\r")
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
    proc = subprocess.Popen(
        [TDFSD_BIN, "-c", conf_path],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    time.sleep(0.25)
    if proc.poll() is not None:
        out = proc.stdout.read().decode("latin1", "replace")
        raise RuntimeError(f"tdfsd failed to start:\n{out}")
    return proc, tdfsd_udp, qemu_udp


def populate_remote_a(drive_a: str, bin_dir: str, ext: str) -> None:
    os.makedirs(drive_a, exist_ok=True)
    cmds = [
        "DIR", "TYPE", "CD", "DRIVE", "DUMP", "COPY", "DELETE",
        "MKDIR", "SHOW", "VER", "USER", "DO", "SHUTDOWN",
    ]
    global_cmds = {"VER", "USER", "TYPE", "DIR", "CD", "SHUTDOWN"}
    for name in cmds:
        src = os.path.join(bin_dir, f"{name}.{ext}")
        dst = os.path.join(drive_a, f"{name}.{ext}")
        shutil.copy(src, dst)
        if name in global_cmds:
            os.setxattr(dst, "user.turbodos.attr", b"\x10")
    with open(os.path.join(drive_a, "ONE.TXT"), "wb") as f:
        f.write(b"Remote file on A:\r\n")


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
        "0x80,(0x0101), "
        "0x00,(0x0000), "
        "0x01,(0x0000), "
        "0x02,(0x0000)"
    )
    elf, bin_dir = build_fat_bundle(tmp, f"{label}FAT", arch_mod, plat_mod, elf_name, dskast, tpamb=tpamb)

    drive_a = os.path.join(tmp, f"{label}_driveA")
    populate_remote_a(drive_a, bin_dir, ext)
    imgs = create_fat_images(tmp, label, bin_dir, ext)

    hashes_before = {
        k: sha256_file(imgs[k]) for k in ("fat32", "fat16", "fat12")
    }

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, label)
    net_dev = "virtio-net-pci" if is_x64 else "virtio-net-device"
    blk_dev = "virtio-blk-pci" if is_x64 else "virtio-blk-device"
    mac = "52:54:00:00:06:01" if label == "RV64" else ("52:54:00:00:06:02" if label == "RV32" else "52:54:00:00:06:03")

    if is_x64:
        qemu_cmd = [
            qemu_bin,
            "-no-reboot",
            *EXTRA_X64,
            "-m", "128",
            "-nographic",
            "-kernel", elf,
        ]
    else:
        qemu_cmd = [
            qemu_bin,
            "-machine", "virt",
            "-m", "128",
            "-nographic",
            *extra_qemu,
            "-global", "virtio-mmio.force-legacy=false",
            "-kernel", elf,
        ]
    qemu_cmd += [
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", f"{net_dev},netdev=n0,mac={mac}",
        "-drive", f"if=none,id=d0,format=raw,file={imgs['fat32']},readonly=on",
        "-device", f"{blk_dev},drive=d0",
        "-drive", f"if=none,id=d1,format=raw,file={imgs['fat16']},readonly=on",
        "-device", f"{blk_dev},drive=d1",
        "-drive", f"if=none,id=d2,format=raw,file={imgs['fat12']},readonly=on",
        "-device", f"{blk_dev},drive=d2",
    ]

    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)

        # 1) Prompt & subdirectory navigation on MBR-partitioned FAT32 (B:)
        sess.run_cmd("B:", expect_prompt=b"B}")
        sess.run_cmd("CD SUB", expect_prompt=b"B/SUB}")
        sess.run_cmd("CD DEEP", expect_prompt=b"B/SUB/DEEP}")
        out = sess.run_cmd("TYPE NESTED.TXT", expect_prompt=b"B/SUB/DEEP}")
        assert "Deeply nested file on local FAT32." in out, f"{label}: TYPE NESTED.TXT failed:\n{out}"
        sess.run_cmd("CD /", expect_prompt=b"B}")

        # 2) DIR & DIR ;D on B: (FAT32), C: (FAT16), D: (FAT12) — including +s Global files!
        out = sess.run_cmd("DIR", expect_prompt=b"B}")
        assert "  README.TXT" in out and "<DIR>          SUB\r" in out and "<DIR>          SUB.OLD" in out, f"{label}: DIR B: failed:\n{out}"
        assert "  PUBLIC.TXT" in out and f"  GLOBRUN.{ext}" in out, f"{label}: DIR B: missing +s Global files:\n{out}"
        assert "K free" in out, f"{label}: DIR B: missing free KB:\n{out}"
        out = sess.run_cmd("DIR B:PUBLIC.TXT", expect_prompt=b"B}")
        assert "  PUBLIC.TXT" in out and "No file" not in out, f"{label}: DIR B:PUBLIC.TXT failed:\n{out}"
        out = sess.run_cmd("SHOW B:PUBLIC.TXT", expect_prompt=b"B}")
        assert "PUBLIC.TXT has" in out and "Global" in out, f"{label}: SHOW B:PUBLIC.TXT failed:\n{out}"
        out = sess.run_cmd("DIR ;D", expect_prompt=b"B}")
        assert all(x in out for x in ("SUB.OLD", "README.TXT", "PUBLIC.TXT", "<DIR>")), f"{label}: DIR B: ;D failed:\n{out}"
        out = sess.run_cmd("DIR SUB/DEEP", expect_prompt=b"B}")
        assert "  NESTED.TXT" in out, f"{label}: DIR SUB/DEEP failed:\n{out}"

        out = sess.run_cmd("DIR C:", expect_prompt=b"B}")
        assert "  FAT16.TXT" in out and f"  HELLO.{ext}" in out, f"{label}: DIR C: failed:\n{out}"
        out = sess.run_cmd("DIR D:", expect_prompt=b"B}")
        assert "  FAT12.TXT" in out and f"  HELLO.{ext}" in out, f"{label}: DIR D: failed:\n{out}"

        # 3) TYPE, DUMP, DRIVE across FAT32/FAT16/FAT12
        out = sess.run_cmd("TYPE B:README.TXT", expect_prompt=b"B}")
        assert "Hello from local FAT32 drive B!" in out and "Second line of README." in out, f"{label}: TYPE B:README failed:\n{out}"
        out = sess.run_cmd("TYPE B:/SUB.OLD/INFO.TXT", expect_prompt=b"B}")
        assert "Directory with extension SUB.OLD works!" in out, f"{label}: TYPE SUB.OLD/INFO failed:\n{out}"
        out = sess.run_cmd("TYPE C:FAT16.TXT", expect_prompt=b"B}")
        assert "Hello from local FAT16 drive C!" in out, f"{label}: TYPE C:FAT16 failed:\n{out}"
        out = sess.run_cmd("TYPE D:FAT12.TXT", expect_prompt=b"B}")
        assert "Hello from local FAT12 drive D!" in out, f"{label}: TYPE D:FAT12 failed:\n{out}"

        out = sess.run_cmd("DUMP B:EXACT.BIN", expect_prompt=b"B}")
        assert "DE AD 1A BE EF 1A 00 55" in out, f"{label}: DUMP EXACT.BIN failed:\n{out}"
        out = sess.run_cmd("DRIVE B:", expect_prompt=b"B}")
        assert "Drive B:" in out and "(FAT)" in out, f"{label}: DRIVE B: failed:\n{out}"

        # 4) Multi-cluster COPY from local FAT32 -> remote A:, verify byte-exact on host
        sess.run_cmd("A:", expect_prompt=b"0A}")
        out = sess.run_cmd("COPY B:BIG.BIN A: ;N", expect_prompt=b"0A}")
        assert "copied to" in out, f"{label}: COPY B:BIG.BIN A: failed:\n{out}"
        copied_big = os.path.join(drive_a, "BIG.BIN")
        with open(copied_big, "rb") as f:
            got_big = f.read()
        assert got_big == imgs["big_bytes"], f"{label}: BIG.BIN mismatch (got {len(got_big)} vs {len(imgs['big_bytes'])})"

        # 5) Run compiled executables from local FAT32 (B:), FAT16 (C:), and FAT12 (D:)
        out = sess.run_cmd("B:LOCALRUN", expect_prompt=b"0A}")
        assert "HELLO from U-mode" in out, f"{label}: B:LOCALRUN failed:\n{out}"
        out = sess.run_cmd("B:FPCHECK", expect_prompt=b"0A}")
        assert "FP_INIT_OK" in out, f"{label}: B:FPCHECK failed:\n{out}"
        out = sess.run_cmd("C:HELLO", expect_prompt=b"0A}")
        assert "HELLO from U-mode" in out, f"{label}: C:HELLO failed:\n{out}"
        out = sess.run_cmd("D:HELLO", expect_prompt=b"0A}")
        assert "HELLO from U-mode" in out, f"{label}: D:HELLO failed:\n{out}"

        # 5b) Run a .DO file stored on local FAT32 (proves DOMGR kernel handle survives child program exits!)
        sess.proc.stdin.write(b"DO B:RUN\r")
        sess.proc.stdin.flush()
        out = sess.wait_for(b"TurboDOS-Zig", timeout=20.0).decode("latin1", "replace")
        out += sess.wait_for(b"0A}", timeout=10.0).decode("latin1", "replace")
        out += sess.wait_for(b"0A}", timeout=10.0).decode("latin1", "replace")
        assert "Hello from local FAT32 drive B!" in out and "HELLO from U-mode" in out, f"{label}: DO B:RUN failed:\n{out}"

        # 6) Strict Global (+s / ATTR_SYSTEM=0x04) rule under USER 3
        sess.run_cmd("3:", expect_prompt=b"3A}")
        out = sess.run_cmd("B:GLOBRUN", expect_prompt=b"3A}")
        assert "HELLO from U-mode" in out, f"{label}: USER 3 B:GLOBRUN (+s) failed:\n{out}"
        out = sess.run_cmd("B:LOCALRUN", expect_prompt=b"3A}")
        assert "Command not found" in out, f"{label}: USER 3 B:LOCALRUN (non-Global) unexpectedly ran:\n{out}"
        out = sess.run_cmd("TYPE B:PUBLIC.TXT", expect_prompt=b"3A}")
        assert "GLOBAL_FAT32_PUBLIC_CONTENT" in out, f"{label}: USER 3 TYPE B:PUBLIC.TXT (+s) failed:\n{out}"
        out = sess.run_cmd("TYPE B:SECRET.TXT", expect_prompt=b"3A}")
        assert "File not found" in out, f"{label}: USER 3 TYPE B:SECRET.TXT unexpectedly succeeded:\n{out}"

        # Switching to FAT drive B: from user 3 displays B} and preserves USRSAV=3
        sess.run_cmd("B:", expect_prompt=b"B}")
        sess.run_cmd("A:", expect_prompt=b"3A}")
        sess.run_cmd("0:", expect_prompt=b"0A}")

        # 7) Strict read-only refusal on B:
        out = sess.run_cmd("DELETE B:README.TXT", expect_prompt=b"0A}")
        assert "deleted" not in out.lower() or "not deleted" in out.lower() or "read" in out.lower(), f"{label}: DELETE on R/O FAT unexpectedly deleted:\n{out}"
        out = sess.run_cmd("MKDIR B:NEWDIR", expect_prompt=b"0A}")
        assert "Cannot" in out or "denied" in out.lower() or "read" in out.lower() or "Unable" in out or "error" in out.lower(), f"{label}: MKDIR on R/O FAT unexpected:\n{out}"
        out = sess.run_cmd("COPY A:ONE.TXT B: ;N", expect_prompt=b"0A}")
        assert "read-only" in out.lower() or "Unable" in out, f"{label}: COPY to R/O FAT unexpected:\n{out}"

        # Clean shutdown
        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    # 8) Verify all three FAT disk images are bit-for-bit unchanged
    for k in ("fat32", "fat16", "fat12"):
        after = sha256_file(imgs[k])
        if after != hashes_before[k]:
            raise RuntimeError(f"{label}: {k} image was modified during read-only test!")

    print(f"{label} local FAT32/FAT16/FAT12 read-only + Global test PASS")


def run_local_drive_a_rv64(tmp: str) -> None:
    """Boots RV64 with A: itself mapped to local FAT32 (0x00,(0x0000))."""
    dskast = "0x00,(0x0000)"
    elf, bin_dir = build_fat_bundle(tmp, "RV64LOCA", "ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf", dskast)

    # Create a 36 MiB FAT32 superfloppy image for A: with system utilities marked +s (Global).
    img_a = os.path.join(tmp, "rv64_local_a.img")
    with open(img_a, "wb") as f:
        f.truncate(36 * 1024 * 1024)
    run_tool(["mkfs.fat", "-F", "32", "-n", "LOCALA", img_a])
    spec = mtools_spec(img_a)

    for cmd in ("DIR", "TYPE", "CD", "VER", "SHUTDOWN"):
        mcopy_in(spec, os.path.join(bin_dir, f"{cmd}.R64"), f"{cmd}.R64")
        mattrib_in(spec, "+s", f"{cmd}.R64")
    # HELLO.R64 intentionally NOT marked +s (Global)
    mcopy_in(spec, os.path.join(bin_dir, "HELLO.R64"), "HELLO.R64")

    note_path = os.path.join(tmp, "NOTE.TXT")
    with open(note_path, "wb") as f:
        f.write(b"Booted straight from local FAT32 drive A!\r\n")
    mmd_in(spec, "SUB")
    mcopy_in(spec, note_path, "SUB/NOTE.TXT")

    hash_before = sha256_file(img_a)

    # Private tdfsd only provides link/clock; A: is 100% local FAT32.
    empty_dir = os.path.join(tmp, "empty_a")
    os.makedirs(empty_dir, exist_ok=True)
    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, empty_dir, "LOCALA")

    qemu_cmd = [
        "qemu-system-riscv64",
        "-machine", "virt",
        "-m", "128",
        "-nographic",
        "-global", "virtio-mmio.force-legacy=false",
        "-kernel", elf,
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:06:09",
        "-drive", f"if=none,id=d0,format=raw,file={img_a},readonly=on",
        "-device", "virtio-blk-device,drive=d0",
    ]

    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"A}", timeout=25.0)
        out = sess.run_cmd("DIR", expect_prompt=b"A}")
        assert "<DIR>          SUB\r" in out and "  HELLO.R64" in out and "  VER.R64" in out, f"Local A: DIR failed:\n{out}"
        sess.run_cmd("CD SUB", expect_prompt=b"A/SUB}")
        out = sess.run_cmd("TYPE NOTE.TXT", expect_prompt=b"A/SUB}")
        assert "Booted straight from local FAT32 drive A!" in out, f"Local A: TYPE NOTE.TXT failed:\n{out}"
        # SRHDRV root fallback on local FAT32 A: while inside A/SUB}
        out = sess.run_cmd("VER", expect_prompt=b"A/SUB}")
        assert "TurboDOS-Zig" in out, f"Local A: SRHDRV VER from A/SUB failed:\n{out}"
        sess.run_cmd("CD /", expect_prompt=b"A}")
        out = sess.run_cmd("HELLO", expect_prompt=b"A}")
        assert "HELLO from U-mode" in out, f"Local A: USER 0 HELLO failed:\n{out}"
        # Switch to user 3: Global VER (+s) runs, unmarked HELLO does not.
        sess.run_cmd("3:", expect_prompt=b"A}")
        out = sess.run_cmd("VER", expect_prompt=b"A}")
        assert "TurboDOS-Zig" in out, f"Local A: USER 3 Global VER failed:\n{out}"
        out = sess.run_cmd("HELLO", expect_prompt=b"A}")
        assert "Command not found" in out, f"Local A: USER 3 non-Global HELLO unexpectedly ran:\n{out}"
        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    if sha256_file(img_a) != hash_before:
        raise RuntimeError("Local A: FAT32 image was modified during read-only test!")

    print("RV64 local FAT32 drive A: boot + SRHDRV + Global test PASS")


def run_disk_error_rv64(tmp: str) -> None:
    """Injects real sector read errors via QEMU blkdebug and tests missing/unformatted C:."""
    dskast = (
        "0x80,(0x0101), "
        "0x00,(0x0000), "
        "0x01,(0x0000)"
    )
    elf, bin_dir = build_fat_bundle(tmp, "RV64DERR", "ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf", dskast)
    drive_a = os.path.join(tmp, "derr_driveA")
    populate_remote_a(drive_a, bin_dir, "R64")

    # B: small FAT16 superfloppy with two files whose exact LBAs we locate for blkdebug.
    img_b = os.path.join(tmp, "derr_fat16.img")
    with open(img_b, "wb") as f:
        f.truncate(8 * 1024 * 1024)
    run_tool(["mkfs.fat", "-F", "16", "-s", "2", "-n", "DERRFAT", img_b])

    retry_marker = b"BLKDEBUG_RETRY_FILE_OK_12345\r\n"
    abort_marker = b"BLKDEBUG_ABORT_FILE_NEVER_PRINT\r\n"
    p_retry = os.path.join(tmp, "RETRY.TXT")
    p_abort = os.path.join(tmp, "ABORT.TXT")
    with open(p_retry, "wb") as f:
        f.write(retry_marker)
    with open(p_abort, "wb") as f:
        f.write(abort_marker)
    mcopy_in(img_b, p_retry, "RETRY.TXT")
    mcopy_in(img_b, p_abort, "ABORT.TXT")

    with open(img_b, "rb") as f:
        raw_b = f.read()
    retry_lba = raw_b.index(retry_marker) // 512
    abort_lba = raw_b.index(abort_marker) // 512

    # C: blank/unformatted 1 MiB disk -> Not Ready Error, Drive C [Retry, Abort]
    img_c = os.path.join(tmp, "derr_blank.img")
    with open(img_c, "wb") as f:
        f.truncate(1024 * 1024)

    blkdbg_cfg = os.path.join(tmp, "blkdebug.conf")
    with open(blkdbg_cfg, "w") as f:
        f.write(
            "[inject-error]\n"
            'event = "read_aio"\n'
            'errno = "5"\n'
            f'sector = "{retry_lba}"\n'
            'once = "on"\n\n'
            "[inject-error]\n"
            'event = "read_aio"\n'
            'errno = "5"\n'
            f'sector = "{abort_lba}"\n'
        )

    tdfsd_proc, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, "DERR")
    qemu_cmd = [
        "qemu-system-riscv64",
        "-machine", "virt",
        "-m", "128",
        "-nographic",
        "-global", "virtio-mmio.force-legacy=false",
        "-kernel", elf,
        "-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:06:0A",
        "-drive", f"if=none,id=d0,format=raw,file=blkdebug:{blkdbg_cfg}:{img_b}",
        "-device", "virtio-blk-device,drive=d0",
        "-drive", f"if=none,id=d1,format=raw,file={img_c}",
        "-device", "virtio-blk-device,drive=d1",
    ]

    sess = QemuSession(qemu_cmd, tdfsd_proc)
    try:
        sess.wait_for(b"0A}", timeout=25.0)

        # 1) Transient read error on B:RETRY.TXT -> prompt -> 'R' Retry -> full file prints!
        sess.proc.stdin.write(b"TYPE B:RETRY.TXT\r")
        sess.proc.stdin.flush()
        p_out = sess.wait_for(b"[Retry, Ignore, Abort] ", timeout=15.0).decode("latin1", "replace")
        assert "Read Error, Drive B," in p_out, f"Missing Read Error prompt:\n{p_out}"
        sess.proc.stdin.write(b"R")
        sess.proc.stdin.flush()
        r_out = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "BLKDEBUG_RETRY_FILE_OK_12345" in r_out, f"Retry did not deliver file:\n{r_out}"

        # 2) Persistent read error on B:ABORT.TXT -> prompt -> 'A' Abort -> clean return to 0A}!
        sess.proc.stdin.write(b"TYPE B:ABORT.TXT\r")
        sess.proc.stdin.flush()
        p_out = sess.wait_for(b"[Retry, Ignore, Abort] ", timeout=15.0).decode("latin1", "replace")
        assert "Read Error, Drive B," in p_out, f"Missing Read Error prompt:\n{p_out}"
        sess.proc.stdin.write(b"A")
        sess.proc.stdin.flush()
        a_out = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
        assert "BLKDEBUG_ABORT_FILE_NEVER_PRINT" not in a_out, f"Aborted read leaked data:\n{a_out}"

        # 3) Unformatted C: -> DIR C: and DRIVE C: report Not Ready Error (not "No file"/"Invalid drive")!
        for cmd in ("DIR C:", "DRIVE C:"):
            sess.proc.stdin.write((cmd + "\r").encode("ascii"))
            sess.proc.stdin.flush()
            nr_out = sess.wait_for(b"[Retry, Abort] ", timeout=15.0).decode("latin1", "replace")
            assert "Not Ready Error, Drive C" in nr_out, f"{cmd}: missing Not Ready Error:\n{nr_out}"
            sess.proc.stdin.write(b"A")
            sess.proc.stdin.flush()
            after = sess.wait_for(b"0A}", timeout=15.0).decode("latin1", "replace")
            assert "No file" not in after and "Invalid drive" not in after, f"{cmd}: bad post-abort output:\n{after}"

        sess.proc.stdin.write(b"SHUTDOWN\r")
        sess.proc.stdin.flush()
        sess.proc.wait(timeout=10.0)
    finally:
        sess.close()

    print("RV64 local disk error (blkdebug Read Error R/A + Not Ready Error C:) test PASS")


def main() -> int:
    if not os.path.exists(TDFSD_BIN):
        raise RuntimeError(f"tdfsd binary not found at {TDFSD_BIN} (set TDFSD_BIN)")
    with tempfile.TemporaryDirectory(prefix="tdos-fat-ro-") as tmp:
        run_arch_suite(tmp, "RV64", "ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf", "R64", False, "qemu-system-riscv64", [], tpamb=16)
        run_arch_suite(tmp, "RV32", "ARCH_RV32", "PLAT_QEMU_VIRT", "tdos-rv32.elf", "R32", False, "qemu-system-riscv32", rv32_bios_args(), tpamb=8)
        run_arch_suite(tmp, "X64", "ARCH_X86_64", "PLAT_PC", "tdos-x64.elf", "X64", True, "qemu-system-x86_64", [], tpamb=16)
        run_local_drive_a_rv64(tmp)
        run_disk_error_rv64(tmp)

    print("ALL PHASE 2 STEP 1 (FAT READ-ONLY) TESTS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
