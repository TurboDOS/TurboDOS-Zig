#!/usr/bin/env python3
"""Phase 2a VirtIO block driver test across RV64, RV32, and x86-64.

Tests:
1. Building RV64, RV32, and x86-64 `-Dtest_blk=true` kernels with `DISK_VIRTIO`
   (and `CKTVIO` active simultaneously).
2. Booting each architecture in QEMU with two VirtIO block devices (1 MiB RW
   and 64 KiB RO) plus a VirtIO net device, verifying `BLK_TEST_PASS` and
   verifying host-side disk image bytes after QEMU exits.
3. Legacy VirtIO-MMIO v1 rejection for `virtio-blk-device` on RV64.
"""

import os
import shlex
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ZIG = os.path.join(ROOT, ".tools", "zig")
EXTRA_X64 = shlex.split(os.environ.get("QEMU_X64_ARGS", ""))

RW_SECTORS = 2048  # 1 MiB
RO_SECTORS = 128   # 64 KiB

PAR_TEMPLATE = """AUTUSR = 0x80
COMPAT = 0x80
SRHDRV = 0xFF
ATNCHR = 0x13
DEFDID = (0x0101)
NMBCKT = 1
CKTAST = (0x0100),(CKTDRA)
DSKAST = 0x80,(0x0101)
PTRAST = 0x80,(0x0101)
QUEAST = 0x80,(0x0101)
TPAMB = 16
"""


def expected_host_byte(disk_id: int, lba: int, off: int) -> int:
    return (((lba * 131) + off + (disk_id * 73)) ^ (lba >> 8)) & 0xFF


def write_pattern_byte(lba: int, off: int) -> int:
    return ((((lba * 197) + off + 0x5A) ^ (lba >> 4)) ^ 0xA5) & 0xFF


def make_disk_image(path: str, disk_id: int, sectors: int) -> bytes:
    buf = bytearray(sectors * 512)
    for lba in range(sectors):
        base = lba * 512
        for off in range(512):
            buf[base + off] = expected_host_byte(disk_id, lba, off)
    data = bytes(buf)
    with open(path, "wb") as f:
        f.write(data)
    return data


def verify_host_images(rw_path: str, ro_path: str, orig_ro: bytes, label: str) -> None:
    with open(rw_path, "rb") as f:
        rw_data = f.read()
    if len(rw_data) != RW_SECTORS * 512:
        raise RuntimeError(f"{label}: RW image size changed: {len(rw_data)}")

    modified_lbas = set(range(2, 12)) | {100}
    for lba in range(RW_SECTORS):
        base = lba * 512
        for off in range(512):
            exp = write_pattern_byte(lba, off) if lba in modified_lbas else expected_host_byte(0, lba, off)
            got = rw_data[base + off]
            if got != exp:
                raise RuntimeError(
                    f"{label}: RW host image mismatch at lba={lba} off={off}: got=0x{got:02x} exp=0x{exp:02x}"
                )

    with open(ro_path, "rb") as f:
        ro_data = f.read()
    if ro_data != orig_ro:
        raise RuntimeError(f"{label}: RO host image was modified!")


def rv32_bios_args() -> list[str]:
    if not os.path.exists("/usr/share/qemu/opensbi-riscv32-generic-fw_dynamic.bin"):
        deb_fw = "/usr/lib/riscv32-linux-gnu/opensbi/generic/fw_dynamic.bin"
        if os.path.exists(deb_fw):
            return ["-bios", deb_fw]
    return []


def build_blk_kernel(tmp: str, name: str, arch_mod: str, plat_mod: str, elf_name: str) -> str:
    gen_path = os.path.join(tmp, f"{name}.GEN")
    par_path = os.path.join(tmp, f"{name}.PAR")
    prefix = os.path.join(tmp, f"out_{name}")
    with open(gen_path, "w") as f:
        f.write(f"{arch_mod}\n{plat_mod}\nSTDSLAVE\nCONUART\nCKTVIO\nDISK_VIRTIO\n")
    with open(par_path, "w") as f:
        f.write(PAR_TEMPLATE)
    cmd = [ZIG, "build", f"-Dgen={gen_path}", "-Dtest_blk=true", "-p", prefix]
    subprocess.run(cmd, cwd=ROOT, check=True)
    return os.path.join(prefix, "bin", elf_name)


def run_riscv_test(tmp: str, arch_label: str, qemu_bin: str, elf: str, extra_args: list[str]) -> None:
    rw_img = os.path.join(tmp, f"{arch_label}_rw.img")
    ro_img = os.path.join(tmp, f"{arch_label}_ro.img")
    make_disk_image(rw_img, 0, RW_SECTORS)
    orig_ro = make_disk_image(ro_img, 1, RO_SECTORS)

    # Pass RW before RO so RW appears as blk device 0 and RO as blk device 1.
    cmd = [
        qemu_bin,
        "-machine", "virt",
        "-m", "128",
        "-nographic",
        *extra_args,
        "-global", "virtio-mmio.force-legacy=false",
        "-kernel", elf,
        "-netdev", "user,id=n0",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:05:01",
        "-drive", f"if=none,id=d_rw,format=raw,file={rw_img}",
        "-device", "virtio-blk-device,drive=d_rw",
        "-drive", f"if=none,id=d_ro,format=raw,file={ro_img},readonly=on",
        "-device", "virtio-blk-device,drive=d_ro",
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=20.0)
    if res.returncode != 0 or "BLK_TEST_PASS" not in res.stdout:
        raise RuntimeError(
            f"{arch_label} blk_test failed (rc={res.returncode}):\n{res.stdout}\n{res.stderr}"
        )
    verify_host_images(rw_img, ro_img, orig_ro, arch_label)
    print(f"{arch_label} virtio-blk test PASS")


def run_x64_test(tmp: str, elf: str) -> None:
    rw_img = os.path.join(tmp, "x64_rw.img")
    ro_img = os.path.join(tmp, "x64_ro.img")
    make_disk_image(rw_img, 0, RW_SECTORS)
    orig_ro = make_disk_image(ro_img, 1, RO_SECTORS)

    cmd = [
        "qemu-system-x86_64",
        "-no-reboot",
        *EXTRA_X64,
        "-m", "128",
        "-nographic",
        "-kernel", elf,
        "-netdev", "user,id=n0",
        "-device", "virtio-net-pci,netdev=n0,mac=52:54:00:00:05:02",
        "-drive", f"if=none,id=d_rw,format=raw,file={rw_img}",
        "-device", "virtio-blk-pci,drive=d_rw",
        "-drive", f"if=none,id=d_ro,format=raw,file={ro_img},readonly=on",
        "-device", "virtio-blk-pci,drive=d_ro",
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=20.0)
    if res.returncode != 0 or "BLK_TEST_PASS" not in res.stdout:
        raise RuntimeError(
            f"X64 blk_test failed (rc={res.returncode}):\n{res.stdout}\n{res.stderr}"
        )
    verify_host_images(rw_img, ro_img, orig_ro, "X64")
    print("X64 virtio-blk test PASS")


def run_legacy_v1_rejection(tmp: str, rv64_elf: str) -> None:
    img = os.path.join(tmp, "legacy.img")
    make_disk_image(img, 0, 64)
    cmd = [
        "qemu-system-riscv64",
        "-machine", "virt",
        "-m", "128",
        "-nographic",
        "-kernel", rv64_elf,
        "-drive", f"if=none,id=d0,format=raw,file={img}",
        "-device", "virtio-blk-device,drive=d0",
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=10.0)
    if "-global virtio-mmio.force-legacy=false" not in res.stdout:
        raise RuntimeError(
            f"Expected legacy virtio-mmio v1 rejection message, got:\n{res.stdout}\n{res.stderr}"
        )
    print("RV64 legacy VirtIO-MMIO v1 virtio-blk rejection PASS")


def run_4k_block_size_rejection(tmp: str, rv64_elf: str, x64_elf: str) -> None:
    # RV64 MMIO: place a 4096-byte logical_block_size disk before RW + RO 512-byte disks.
    rv64_4k = os.path.join(tmp, "rv64_4k.img")
    rv64_rw = os.path.join(tmp, "rv64_4k_rw.img")
    rv64_ro = os.path.join(tmp, "rv64_4k_ro.img")
    orig_4k = make_disk_image(rv64_4k, 2, 128)
    make_disk_image(rv64_rw, 0, RW_SECTORS)
    orig_ro = make_disk_image(rv64_ro, 1, RO_SECTORS)

    rv64_cmd = [
        "qemu-system-riscv64",
        "-machine", "virt",
        "-m", "128",
        "-nographic",
        "-global", "virtio-mmio.force-legacy=false",
        "-kernel", rv64_elf,
        "-netdev", "user,id=n0",
        "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:05:03",
        "-drive", f"if=none,id=d_4k,format=raw,file={rv64_4k}",
        "-device", "virtio-blk-device,drive=d_4k,logical_block_size=4096,physical_block_size=4096",
        "-drive", f"if=none,id=d_rw,format=raw,file={rv64_rw}",
        "-device", "virtio-blk-device,drive=d_rw",
        "-drive", f"if=none,id=d_ro,format=raw,file={rv64_ro},readonly=on",
        "-device", "virtio-blk-device,drive=d_ro",
    ]
    res = subprocess.run(rv64_cmd, capture_output=True, text=True, timeout=20.0)
    if res.returncode != 0 or "BLK_TEST_PASS" not in res.stdout:
        raise RuntimeError(
            f"RV64 4k rejection test failed (rc={res.returncode}):\n{res.stdout}\n{res.stderr}"
        )
    if "unsupported block size 4096 (expected 512)" not in res.stdout:
        raise RuntimeError(
            f"RV64 4k rejection missing refusal log message:\n{res.stdout}\n{res.stderr}"
        )
    verify_host_images(rv64_rw, rv64_ro, orig_ro, "RV64-4K")
    with open(rv64_4k, "rb") as f:
        if f.read() != orig_4k:
            raise RuntimeError("RV64-4K: rejected 4096-byte image was modified!")
    print("RV64 4096-byte logical_block_size rejection PASS")

    # X64 PCI: place a 4096-byte logical_block_size disk before RW + RO 512-byte disks.
    x64_4k = os.path.join(tmp, "x64_4k.img")
    x64_rw = os.path.join(tmp, "x64_4k_rw.img")
    x64_ro = os.path.join(tmp, "x64_4k_ro.img")
    orig_x64_4k = make_disk_image(x64_4k, 2, 128)
    make_disk_image(x64_rw, 0, RW_SECTORS)
    orig_x64_ro = make_disk_image(x64_ro, 1, RO_SECTORS)

    x64_cmd = [
        "qemu-system-x86_64",
        "-no-reboot",
        *EXTRA_X64,
        "-m", "128",
        "-nographic",
        "-kernel", x64_elf,
        "-netdev", "user,id=n0",
        "-device", "virtio-net-pci,netdev=n0,mac=52:54:00:00:05:04",
        "-drive", f"if=none,id=d_4k,format=raw,file={x64_4k}",
        "-device", "virtio-blk-pci,drive=d_4k,logical_block_size=4096,physical_block_size=4096",
        "-drive", f"if=none,id=d_rw,format=raw,file={x64_rw}",
        "-device", "virtio-blk-pci,drive=d_rw",
        "-drive", f"if=none,id=d_ro,format=raw,file={x64_ro},readonly=on",
        "-device", "virtio-blk-pci,drive=d_ro",
    ]
    res_x64 = subprocess.run(x64_cmd, capture_output=True, text=True, timeout=20.0)
    if res_x64.returncode != 0 or "BLK_TEST_PASS" not in res_x64.stdout:
        raise RuntimeError(
            f"X64 4k rejection test failed (rc={res_x64.returncode}):\n{res_x64.stdout}\n{res_x64.stderr}"
        )
    if "unsupported block size 4096 (expected 512)" not in res_x64.stdout:
        raise RuntimeError(
            f"X64 4k rejection missing refusal log message:\n{res_x64.stdout}\n{res_x64.stderr}"
        )
    verify_host_images(x64_rw, x64_ro, orig_x64_ro, "X64-4K")
    with open(x64_4k, "rb") as f:
        if f.read() != orig_x64_4k:
            raise RuntimeError("X64-4K: rejected 4096-byte image was modified!")
    print("X64 PCI 4096-byte logical_block_size rejection PASS")


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="tdos-blk-") as tmp:
        rv64_elf = build_blk_kernel(tmp, "RV64BLK", "ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf")
        rv32_elf = build_blk_kernel(tmp, "RV32BLK", "ARCH_RV32", "PLAT_QEMU_VIRT", "tdos-rv32.elf")
        x64_elf = build_blk_kernel(tmp, "X64BLK", "ARCH_X86_64", "PLAT_PC", "tdos-x64.elf")

        run_riscv_test(tmp, "RV64", "qemu-system-riscv64", rv64_elf, [])
        run_riscv_test(tmp, "RV32", "qemu-system-riscv32", rv32_elf, rv32_bios_args())
        run_x64_test(tmp, x64_elf)
        run_legacy_v1_rejection(tmp, rv64_elf)
        run_4k_block_size_rejection(tmp, rv64_elf, x64_elf)

    print("ALL VIRTIO-BLK TESTS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
