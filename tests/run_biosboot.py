#!/usr/bin/env python3
"""Tests BIOSBOOT.CMD and biosboot.py, which make a stick with files start from a BIOS.

    tests/run_biosboot.py [--no-build]

Each works on images of sticks as Windows and Linux format them. What asks the
system about disks is replaced, and so is the raw access to a disk in
BIOSBOOT.CMD: that part, and Windows itself, aren't tested. Its PowerShell needs
`pwsh`, and is left out without it. The resulting stick is started in QEMU by a
BIOS and by a UEFI. Needs mtools, dosfstools, fdisk and ovmf.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

import run_pc
from run_usb import check_fat

BIN = os.path.join(run_pc.ROOT, "zig-out", "bin")
START = 2048
PWSH = shutil.which("pwsh")

# The image is $env:IMG, and the facts about the disk come from $env:FACTS.
HARNESS = r"""
$facts = $env:FACTS | ConvertFrom-Json
Microsoft.PowerShell.Utility\Add-Type -TypeDefinition @'
using System; using System.IO;
public static class RawDisk {
    static FileStream Open(string n, FileAccess a) {
        if (n != @"\\.\PhysicalDrive7") throw new Exception("wrong disk " + n);
        return new FileStream(Environment.GetEnvironmentVariable("IMG"), FileMode.Open, a);
    }
    public static byte[] Read(string n, long at, int len) {
        if (at % 512 != 0 || len % 512 != 0) throw new Exception("not whole sectors");
        using (var f = Open(n, FileAccess.Read)) { var b = new byte[len]; f.Position = at; f.Read(b, 0, len); return b; }
    }
    public static void Write(string n, long at, byte[] d) {
        if (at % 512 != 0 || d.Length % 512 != 0) throw new Exception("not whole sectors");
        using (var f = Open(n, FileAccess.ReadWrite)) { f.Position = at; f.Write(d, 0, d.Length); }
    }
}
'@
function Add-Type { }
function Test-Path { $facts.system }
function Get-Partition { [pscustomobject]@{ DiskNumber = 7; Offset = [uint64]$facts.start * 512 } }
function Get-Disk { [pscustomobject]@{ Number = 7; BusType = $facts.bus; IsBoot = $false; IsSystem = $false; LogicalSectorSize = 512; FriendlyName = 'Test'; Size = [uint64]1e9 } }
function Get-Volume { [pscustomobject]@{ DriveType = 'Removable' } }
function Read-Host { param($ask) Write-Host $ask; $facts.answer }
$text = ([IO.File]::ReadAllText($env:CMDFILE) -split '#P[S]#')[-1]
$text = $text -replace '(?m)^\$admin = .*$', '$admin = $true'
$env:SELF = 'S:\BIOSBOOT.CMD'
Invoke-Expression $text
"""

# Instead of lsblk and findmnt, and the image instead of the disk.
TOOL = """#!/usr/bin/env python3
import json, os, sys
f = json.loads(os.environ["FACTS"])
if sys.argv[0].endswith("findmnt"):
    print("/dev/sdx1", os.environ["ROOT"])
elif sys.argv[-1] == "/dev/sdx1":
    print(json.dumps({"blockdevices": [{"type": "part", "pkname": os.environ["IMG"], "start": f["start"]}]}))
else:
    print(json.dumps({"blockdevices": [{"name": os.environ["IMG"], "tran": f["bus"].lower(), "rm": True, "log-sec": 512, "size": 10**9, "model": "Test"}]}))
"""


def sh(*args, text=None):
    return subprocess.run(args, check=True, capture_output=True, text=True, input=text).stdout


def make_stick(path, label="dos", kind="c", start=START):
    with open(path, "wb") as f:
        f.truncate(300 << 20)
    sectors = (250 << 20) // 512
    if label:
        sh("sfdisk", "-q", path, text=f"label: {label}\nstart={start},size={sectors},type={kind}\n")
    sh("mkfs.fat", "-F", "32", "-s", "1", "--offset", str(start), path, str(sectors // 2))
    part = f"{path}@@{start * 512}"
    sh("mmd", "-i", part, "::EFI", "::EFI/BOOT")
    sh("mcopy", "-i", part, os.path.join(BIN, "BOOTX64.EFI"), "::EFI/BOOT/")
    sh("mcopy", "-i", part, os.path.join(BIN, "OSMASTER.SYS"), "::")


def run(tool, img, work, **facts):
    facts = {"bus": "USB", "start": START, "answer": "y", "system": True} | facts
    root = os.path.join(work, "my stick")
    os.makedirs(root, exist_ok=True)
    name = os.path.join(root, "OSMASTER.SYS")
    if facts["system"]:
        open(name, "w").close()
    elif os.path.exists(name):
        os.remove(name)
    env = os.environ | {"IMG": img, "FACTS": json.dumps(facts), "ROOT": root.replace(" ", "\\x20"), "CMDFILE": os.path.join(BIN, "BIOSBOOT.CMD"),
                        "PATH": work + ":" + os.environ["PATH"], "POWERSHELL_TELEMETRY_OPTOUT": "1"}
    if tool == "windows":
        cmd = [PWSH, "-NoProfile", "-File", os.path.join(work, "harness.ps1")]
    else:
        cmd = [sys.executable, os.path.join(BIN, "biosboot.py"), root]
    r = subprocess.run(cmd, env=env, input=facts["answer"] + "\n", capture_output=True, text=True)
    return r.returncode, r.stdout + r.stderr


def read(path):
    with open(path, "rb") as f:
        return f.read()


def check(tool, work):
    img = os.path.join(work, tool + ".img")

    def refused(why, **facts):
        before = read(img)
        code, out = run(tool, img, work, **facts)
        assert code != 0 and why in out, (why, code, out)
        assert read(img) == before, f"{why}: the stick has changed"

    make_stick(img, "gpt", "uefi")
    refused("GPT")
    make_stick(img, None, start=0)
    refused("no partition table", start=0)
    make_stick(img, kind="7")
    refused("FAT32")
    make_stick(img, start=8)
    refused("no room", start=8)
    make_stick(img)
    refused("main partitions", start=4096)
    refused("not a USB stick", bus="SATA")
    refused("Copy OSMASTER.SYS", system=False)
    before = read(img)
    code, out = run(tool, img, work, answer="n")
    assert code == 0 and "Nothing was changed" in out and read(img) == before, out

    with open(img, "r+b") as f:  # what another loader left
        f.seek(512)
        f.write(b"\x11" * 512 * 20)
    before = read(img)
    code, out = run(tool, img, work)
    assert code == 0 and "Done." in out and "Another loader" in out, out
    after = read(img)
    want = read(os.path.join(BIN, "tdos-pc.img"))[:16 * 512]
    assert after[:440] == want[:440] and after[512:16 * 512] == want[512:], "not the loader"
    assert after[440:446] == before[440:446] and after[447:512] == before[447:512], "the partition table has changed"
    assert after[446] == 0x80, "not active"
    assert after[16 * 512:] == before[16 * 512:], "more than the loader has changed"
    code, out = run(tool, img, work)
    assert code == 0 and "already" in out and read(img) == after, out
    check_fat(img, START, work)
    return img


def start(name, img, tmp):
    """Starts the stick in QEMU as far as the prompt."""
    key = name + "-biosboot"
    run_pc.MACHINES[key] = run_pc.MACHINES[name]
    work = os.path.join(tmp, key)
    os.makedirs(work)
    m = run_pc.Machine(key, work, img)
    try:
        m.wait("0A}", 60)
    finally:
        m.close()


def main():
    if "--no-build" not in sys.argv:
        subprocess.run([run_pc.ZIG, "build", "install", "stick", "-Dgen=sys/PCSLV.GEN"], cwd=run_pc.ROOT, check=True)
    with tempfile.TemporaryDirectory(prefix="tdos-biosboot-") as tmp:
        with open(os.path.join(tmp, "harness.ps1"), "w") as f:
            f.write(HARNESS)
        for name in ("lsblk", "findmnt"):
            path = os.path.join(tmp, name)
            with open(path, "w") as f:
                f.write(TOOL)
            os.chmod(path, 0o755)
        for tool in ("linux", "windows"):
            if tool == "windows" and not PWSH:
                print("  [windows] left out: there is no pwsh")
                continue
            img = check(tool, tmp)
            print(f"  [{tool}] sticks that can't have it, no answer, the loader in its place and nothing else PASS", flush=True)
        for name in ("xhci", "uefi"):
            start(name, img, tmp)
            print(f"  [{name}] the stick starts PASS", flush=True)
    print("=== BIOSBOOT: all checks passed")


if __name__ == "__main__":
    main()
