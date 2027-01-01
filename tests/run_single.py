#!/usr/bin/env python3
"""The single-user system (STDSINGL) in QEMU: a FAT disk is drive A, and there is no network.

It also checks that `zig build` refuses STDSINGL together with network modules or
remote drives. Nothing but QEMU, mtools and mkfs.fat is needed, no tdfsd.

    python3 tests/run_single.py [RV64] [RV32] [X64]      (all three without a name)
"""

import os
import subprocess
import sys
import tempfile

from run_fat_ro import EXTRA_X64, ROOT, ZIG, QemuSession, run_tool, rv32_bios_args

GEN = "{arch}\n{plat}\nSTDSINGL\nCONUART\nDISK_VIRTIO\nVFS_FAT32\nSVCMGR\n"
PAR = "AUTUSR = 0x80\nCOMPAT = 0x80\nSRHDRV = 0xFF\nNMBCKT = 0\nDSKAST = 0,(0)\nTPAMB = 16\n"
COMMANDS = "DIR", "TYPE", "COPY", "DATE", "VER", "HELLO"
TARGETS = {
    "RV64": ("ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf", ["qemu-system-riscv64", "-machine", "virt", "-global", "virtio-mmio.force-legacy=false"]),
    "RV32": ("ARCH_RV32", "PLAT_QEMU_VIRT", "tdos-rv32.elf", ["qemu-system-riscv32", "-machine", "virt", "-global", "virtio-mmio.force-legacy=false", *rv32_bios_args()]),
    "X64": ("ARCH_X86_64", "PLAT_PC", "tdos-x64.elf", ["qemu-system-x86_64", "-no-reboot", *EXTRA_X64]),
}


def build(tmp: str, label: str, gen: str, par: str) -> subprocess.CompletedProcess:
    for ext, text in ("GEN", gen), ("PAR", par):
        with open(os.path.join(tmp, f"{label}.{ext}"), "w") as f:
            f.write(text)
    return subprocess.run([ZIG, "build", f"-Dgen={tmp}/{label}.GEN", "-p", f"{tmp}/{label}"], cwd=ROOT, capture_output=True, text=True)


def check(text: str, *wanted: str) -> None:
    for w in wanted:
        if w not in text:
            raise RuntimeError(f"'{w}' is missing in:\n{text}")


def run_arch(tmp: str, label: str) -> None:
    arch, plat, elf, cmd = TARGETS[label]
    gen = GEN.format(arch=arch, plat=plat)
    for name, g, p, why in (
        ("NET", gen + "CKTVIO\n", PAR, "STDSINGL has no network"),
        ("DISK", gen.replace("VFS_FAT32\n", ""), PAR, "STDSINGL needs a local disk"),
        ("REMOTE", gen, PAR.replace("0,(0)", "0x80,(0x0101)"), "a remote drive"),
        ("CKT", gen, PAR.replace("NMBCKT = 0\n", "NMBCKT = 1\n"), "NMBCKT"),
    ):
        r = build(tmp, name, g, p)
        if r.returncode == 0:
            raise RuntimeError(f"{label}: {name} was built")
        check(r.stderr, why)
    r = build(tmp, label, gen, PAR)
    if r.returncode != 0:
        raise RuntimeError(r.stderr)

    img = os.path.join(tmp, label + ".img")
    with open(img, "wb") as f:
        f.truncate(16 << 20)
    run_tool(["mkfs.fat", "-F", "16", img])
    bin_dir = os.path.join(tmp, label, "bin")
    run_tool(["mcopy", "-i", img, *[f"{bin_dir}/{c}.{label.replace('V', '')}" for c in COMMANDS], "::"])
    run_tool(["mcopy", "-i", img, "-", "::NOTE.TXT"], b"on the disk\r\n\x1a")
    run_tool(["mcopy", "-i", img, "-", "::COLDSTRT.AUT"], b"TYPE NOTE.TXT\x00")

    bus = "pci" if label == "X64" else "device"
    s = QemuSession([*cmd, "-m", "128M", "-nographic", "-nic", "none", "-kernel", f"{bin_dir}/{elf}",
                     "-drive", f"if=none,id=d0,format=raw,file={img}", "-device", f"virtio-blk-{bus},drive=d0"],
                    subprocess.Popen(["true"]))   # in place of a tdfsd
    try:
        check(s.wait_for(b"\nA}").decode(errors="replace"), "Single-user system")

        def run(line: str, *wanted: str, prompt: bytes = b"\nA}") -> None:
            check(s.run_cmd(line, prompt), *wanted)

        run("DIR", "NOTE", "COPY")
        run("TYPE NOTE.TXT", "on the disk")
        run("HELLO", "HELLO from U-mode")
        run("COPY NOTE.TXT NEW.TXT ;N")
        run("TYPE NEW.TXT", "on the disk")
        run("DATE", "01 Jan 80")
        run("DATE SET", prompt=b"Date: ")
        run("1/2/27", prompt=b"Time: ")
        run("10:30")
        run("DATE", "02 Jan 27", "10:30:")
        run("VER", "node=0x0000")
        run("B:", "Invalid drive")
        run("NONE", "Command not found")
    finally:
        s.close()
    run_tool(["fsck.fat", "-n", img])
    print(f"{label}: PASS")


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="tdos-single-") as tmp:
        for label in sys.argv[1:] or TARGETS:
            run_arch(tmp, label)
    return 0


if __name__ == "__main__":
    sys.exit(main())
