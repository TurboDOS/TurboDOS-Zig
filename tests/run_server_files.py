#!/usr/bin/env python3
"""Files and directories by path, with long names, on a drive of `tdfsd` (its module LONGNAME), in QEMU.

E: is a directory of Linux with `long` in the settings of `tdfsd`, B: a FAT disk. FILETST, CLONG and
the commands do there what they do in `run_files.py`, and Linux must find the same names and contents.
Then what only a server has: user areas, names that differ in capitals, and a server that starts again.
At the end E: has no `long`, which is for old programs only, and with OLD_TDFSD_BIN it comes from a
`tdfsd` of before 2027, where a drive has names of 8.3 characters only.

    python3 tests/run_server_files.py [RV64] [RV32] [X64]      (all three without a name)

Needs TDFSD_BIN, as `run_fat_ro.py`.
"""

import os
import shutil
import subprocess
import sys
import tempfile
import time

from run_fat_ro import EXTRA_X64, TDFSD_BIN, QemuSession, build_fat_bundle, run_tool, rv32_bios_args, start_tdfsd
from run_files import LONG, Machine, check_writing, encoded, shown

OLD_TDFSD_BIN = os.environ.get("OLD_TDFSD_BIN")
PROGRAMS = ("FILETST", "CD", "RMDIR", "MKDIR", "DRIVE", "TYPE", "USER", "COPY", "RENAME", "SET", "SHUTDOWN", "CLONG", "DIR",
            "SHOW", "DUMP", "DELETE")


def check_linux(top: str, wanted: dict[str, bytes | None]) -> None:
    found: dict[str, bytes | None] = {}
    for where, dirs, names in os.walk(top):
        for name in dirs:
            found[os.path.relpath(os.path.join(where, name), top)] = None
        for name in names:
            with open(os.path.join(where, name), "rb") as f:
                found[os.path.relpath(os.path.join(where, name), top)] = f.read()
    assert found == wanted, (sorted(found.items()), sorted(wanted.items()))


def write(path: str, data: bytes) -> None:
    with open(path, "wb") as f:
        f.write(data)


def check_reading(m: Machine, root: str) -> None:
    assert m.run("D E:") == ["DRIVE 31"]
    got = m.entries("E:/")
    for name in (LONG, "Grüße an Ärzte.txt", "world", ".hidden file", "Dir of Linux", "n" * 255):
        assert shown(name) in got, (name, got)
    assert got["Dir%20of%20Linux"][0] == "10" and got["world"][1] == "6", got
    assert got["twin"][4] == "" and got["TWIN"][4] == "TWIN", got  # the exact 8.3 name has it
    assert got["Two%20names.txt"][4] and got["two%20NAMES.txt"][4], got
    for name, size in ((LONG, 300), ("world", 6), ("n" * 255, 1)):
        assert m.run(f"C E:/{encoded(name) if len(name) < 100 else got[shown(name)][4]}")[0].startswith(f"CRC {size} "), name
    assert m.run("C E:/WORLD")[0].startswith("CRC 6 ")
    assert m.run("C E:/Two%20names.txt")[0] == m.run("C E:/Two%20names.txt")[1]
    m.fails("C E:/TWO%20NAMES.TXT", "NotUnique")
    m.fails("U E:/TWO%20NAMES.TXT", "NotUnique")
    assert m.run("C E:/a%20link")[0].startswith("CRC 6 ")  # tdfsd follows links, as with an FCB
    assert len(m.entries("E:/Many files/".replace(" ", "%20"))) == 400
    out = m.s.run_cmd('TYPE "E:TWO NAMES.TXT"')
    assert "two files" in out, out


def check_areas(s: QemuSession, root: str) -> None:
    def do(command: str, wanted: str, prompt: bytes = b"0A}") -> str:
        out = s.run_cmd(command, expect_prompt=prompt)
        assert wanted in out, (command, wanted, out)
        return out

    do(f'COPY "E:{LONG}" "3E:For user three.txt"', "copied")
    with open(os.path.join(root, "3", "For user three.txt"), "rb") as f:
        assert f.read() == b"0123456789" * 30
    do("DIR 3E:", "For user three.txt")
    do("DIR 3E:", "user 3")
    do('TYPE "3E:for USER three.txt"', "0123456789")
    do('RENAME "3E:For user three.txt" "3E:Of user three.txt"', "renamed")
    do('DIR "3E:/Dir of Linux"', "No directories")
    do('SET "3E:Of user three.txt" ;+G', "set to")
    do('SHOW "3E:of user three.txt"', "Global")
    assert os.getxattr(os.path.join(root, "3", "Of user three.txt"), "user.turbodos.attr") != b"\0"
    # A program of user 0 runs for the others when it is Global. They have their own files, and the
    # Global ones of user 0 to read.
    s.run_cmd("3:", expect_prompt=b"3A}")
    do("DIR E:", "Of user three.txt", b"3A}")
    do('FILETST N E:By%20user%20three', "3A}", b"3A}")
    assert os.path.isfile(os.path.join(root, "3", "By user three"))
    do(f"FILETST C E:{encoded(LONG)}", "ERROR NotFound", b"3A}")
    os.setxattr(os.path.join(root, LONG), "user.turbodos.attr", b"\x10")
    do(f"FILETST C E:{encoded(LONG)}", "CRC 300", b"3A}")
    do(f"FILETST U E:{encoded(LONG)}", "ERROR", b"3A}")
    do("DELETE 0E:/world", "world", b"3A}")  # a privileged user may
    assert not os.path.exists(os.path.join(root, "world"))
    do('DELETE "E:By user three"', "3A}", b"3A}")
    assert os.listdir(os.path.join(root, "3")) == ["Of user three.txt"]
    s.run_cmd("0:", expect_prompt=b"0A}")
    os.remove(os.path.join(root, "3", "Of user three.txt"))


def shut_down(s: QemuSession) -> None:
    s.proc.stdin.write(b"SHUTDOWN\r")
    s.proc.stdin.flush()
    s.proc.wait(timeout=15.0)


def check_old_server(s: QemuSession) -> None:
    m = Machine(s)
    m.fails("D E:", "NotSupported")
    out = s.run_cmd("DIR E:")
    assert "TWIN" in out and "~" not in out, out
    out = s.run_cmd(f'COPY "B:/Out of there, and far away" E:')
    assert "only names of 8 and 3" in out, out
    out = s.run_cmd("CLONG SHORT E:")
    assert "ALL RIGHT" in out, out


def run_arch(tmp: str, label: str) -> None:
    arch, platform, elf_name, ext, qemu, tpamb = {
        "RV64": ("ARCH_RV64", "PLAT_QEMU_VIRT", "tdos-rv64.elf", "R64", ["qemu-system-riscv64", "-machine", "virt"], 16),
        "RV32": ("ARCH_RV32", "PLAT_QEMU_VIRT", "tdos-rv32.elf", "R32", ["qemu-system-riscv32", "-machine", "virt", *rv32_bios_args()], 8),
        "X64": ("ARCH_X86_64", "PLAT_PC", "tdos-x64.elf", "X64", ["qemu-system-x86_64", "-no-reboot", *EXTRA_X64], 16),
    }[label]
    elf, bin_dir = build_fat_bundle(tmp, f"{label}SRV", arch, platform, elf_name,
                                    "0x80,(0x0101), 0x00,(0x0000), 0xFF,(0x0000), 0xFF,(0x0000), 0x84,(0x0101)", tpamb=tpamb)
    drive_a = os.path.join(tmp, f"{label}_a")
    os.mkdir(drive_a)
    for name in PROGRAMS:
        shutil.copy(os.path.join(bin_dir, f"{name}.{ext}"), drive_a)
        os.setxattr(os.path.join(drive_a, f"{name}.{ext}"), "user.turbodos.attr", b"\x10")
    root = os.path.join(tmp, f"{label}_e")
    os.makedirs(os.path.join(root, "3"))
    os.mkdir(os.path.join(root, "Dir of Linux"))
    os.mkdir(os.path.join(root, "Many files"))
    for i in range(400):
        write(os.path.join(root, "Many files", f"File number {i} of many"), b"")
    for name, data in ((LONG, b"0123456789" * 30), ("Grüße an Ärzte.txt", b"x"), ("world", b"hello\n"), (".hidden file", b""),
                       ("n" * 255, b"n"), ("twin", b"small"), ("TWIN", b"LARGE"), ("Two names.txt", b"1"), ("two NAMES.txt", b"22")):
        write(os.path.join(root, name), data)
    os.symlink("world", os.path.join(root, "a link"))
    disk = os.path.join(tmp, f"{label}_b.img")
    write(disk, b"")
    os.truncate(disk, 8 << 20)
    run_tool(["mkfs.fat", "-F", "16", "-s", "1", disk])

    tdfsd, tdfsd_udp, qemu_udp = start_tdfsd(tmp, drive_a, label, f"drive E = {root} long\n")
    conf = os.path.join(tmp, f"{label}_tdfsd.conf")
    bus = "pci" if label == "X64" else "device"
    cmd = [*qemu, "-m", "128", "-nographic", "-kernel", elf]
    if label != "X64":
        cmd += ["-global", "virtio-mmio.force-legacy=false"]
    cmd += ["-netdev", f"socket,id=n0,udp=127.0.0.1:{tdfsd_udp},localaddr=127.0.0.1:{qemu_udp}",
            "-device", f"virtio-net-{bus},netdev=n0,mac=52:54:00:00:07:02",
            "-drive", f"if=none,id=d0,format=raw,file={disk}", "-device", f"virtio-blk-{bus},drive=d0"]
    s = QemuSession(cmd, tdfsd)

    def restart(binary: str) -> None:
        s.tdfsd.terminate()
        s.tdfsd.wait(timeout=5)
        s.tdfsd = subprocess.Popen([binary, "-c", conf], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        time.sleep(0.25)
        assert s.tdfsd.poll() is None, s.tdfsd.stdout.read()

    try:
        s.wait_for(b"0A}", timeout=25.0)
        m = Machine(s)
        check_reading(m, root)
        for _ in range(2):
            assert m.run("X E:")[-1] == "ALL RIGHT"
        for _ in range(2):
            out = s.run_cmd("CLONG SERVER E:")
            assert "ALL RIGHT" in out and "WRONG" not in out, out
        s.run_cmd("E:", expect_prompt=b"E}")
        out = s.run_cmd("A:CLONG SERVER E:", expect_prompt=b"E}")
        assert "ALL RIGHT" in out and "WRONG" not in out, out
        s.run_cmd("A:", expect_prompt=b"0A}")

        there = check_writing(m, "E", server=True)
        check_linux(os.path.join(root, "New here"), there)
        # Between a disk and the server.
        for command, answer in (('COPY "E:/New here/Out of there, and far away" B:', "copied"), ('DELETE "E:/New here/Out of there, and far away"', ""),
                                ('COPY "B:/Out of there, and far away" "E:/New here"', "copied")):
            out = s.run_cmd(command)
            assert answer in out and "not" not in out, out
        check_linux(os.path.join(root, "New here"), there)
        check_areas(s, root)

        # A server that starts again knows its short names, and the files of the new one have handles.
        before = m.entries("E:/")
        restart(TDFSD_BIN)
        assert m.entries("E:/") == before
        m.run("N E:/After%20the%20start")
        m.run("U E:/After%20the%20start")

        # Without `long` only old programs, with an FCB, don't find files with long names.
        with open(conf) as f:
            text = f.read()
        with open(conf, "w") as f:
            f.write(text.replace(f"{root} long", root))
        restart(TDFSD_BIN)
        assert m.entries("E:/") == before
        m.fails(f"J E:{before[shown(LONG)][4]}|X.TXT", "NotRenamed")
        assert m.run(f"C E:/{encoded(LONG)}")[0].startswith("CRC 300 ")
        if OLD_TDFSD_BIN:
            restart(OLD_TDFSD_BIN)
            m.fails("L E:/", "")  # the machine still takes it for the new one
            shut_down(s)
            s = QemuSession(cmd, s.tdfsd)
            s.wait_for(b"0A}", timeout=25.0)
            check_old_server(s)
        shut_down(s)
    finally:
        s.close()
    print(f"{label} files by path on a server PASS", flush=True)


def main() -> int:
    wanted = sys.argv[1:] or ["RV64", "RV32", "X64"]
    with tempfile.TemporaryDirectory(prefix="tdos-server-files-") as tmp:
        for label in wanted:
            run_arch(tmp, label)
    print("FILES BY PATH ON A SERVER: ALL TESTS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
