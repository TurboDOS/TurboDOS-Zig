@echo off
rem Makes the USB stick that this file lies on start TurboDOS on a PC with a BIOS.
rem Double-click it in the Explorer. It asks before it writes, and changes nothing
rem but the stick's start-up code: no file, and no partition.
set "SELF=%~f0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Expression ([IO.File]::ReadAllText($env:SELF) -split '#P[S]#')[-1]"
exit /b %ERRORLEVEL%
#PS#
# PowerShell from here (5.1, as Windows has it). tools/mkstick.zig fills in LOADER,
# which is the first 16 sectors of tdos-pc.img without the zeros at the end.
$ErrorActionPreference = 'Stop'
$LOADER = '@LOADER@'
$SECTORS = 16
$FAT = 0x04, 0x06, 0x0B, 0x0C, 0x0E

# Raw sectors. .NET's own files refuse a disk.
$code = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class RawDisk {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint how, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFilePointerEx(SafeFileHandle h, long to, IntPtr now, uint from);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(SafeFileHandle h, byte[] data, uint len, out uint done, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WriteFile(SafeFileHandle h, byte[] data, uint len, out uint done, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool FlushFileBuffers(SafeFileHandle h);

    static SafeFileHandle Open(string name, uint access, long at) {
        SafeFileHandle h = CreateFileW(name, access, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h.IsInvalid) throw new Win32Exception();
        if (!SetFilePointerEx(h, at, IntPtr.Zero, 0)) throw new Win32Exception();
        return h;
    }
    public static byte[] Read(string name, long at, int len) {
        byte[] data = new byte[len];
        uint done;
        using (SafeFileHandle h = Open(name, 0x80000000, at)) {
            if (!ReadFile(h, data, (uint)len, out done, IntPtr.Zero)) throw new Win32Exception();
        }
        if (done != len) throw new Exception("only " + done + " bytes came from the disk");
        return data;
    }
    public static void Write(string name, long at, byte[] data) {
        uint done;
        using (SafeFileHandle h = Open(name, 0xC0000000, at)) {
            if (!WriteFile(h, data, (uint)data.Length, out done, IntPtr.Zero)) throw new Win32Exception();
            if (done != data.Length) throw new Exception("only " + done + " bytes went to the disk");
            FlushFileBuffers(h);
        }
    }
}
'@

function Test-Same($a, $b) { [BitConverter]::ToString($a) -eq [BitConverter]::ToString($b) }

# The new first sectors, from the old ones. Throws if this stick can't have them.
function New-Start([byte[]] $old, [long] $volumeAt) {
    $raw = [Convert]::FromBase64String($LOADER)
    $new = New-Object byte[] ($SECTORS * 512)
    [Array]::Copy($raw, $new, $raw.Length)
    # The number of the disk and the partition table stay.
    [Array]::Copy($old, 440, $new, 440, 72)
    if ($old[510] -ne 0x55 -or $old[511] -ne 0xAA -or -not ($old[450] -bor $old[466] -bor $old[482] -bor $old[498])) { throw 'The stick has no partition table. Delete its partition in Disk Management and make a new one.' }
    $mine = -1
    $active = -1
    foreach ($i in 0..3) {
        $e = 446 + 16 * $i
        $type = $old[$e + 4]
        if ($type -eq 0) { continue }
        if ($type -eq 0xEE) { throw 'The stick has a GPT partition table, which is where the loader goes. Convert it to MBR: this needs an empty stick.' }
        $first = [BitConverter]::ToUInt32($old, $e + 8)
        if (($old[$e] -band 0x7F) -ne 0 -or $first -eq 0) { throw 'The stick has no partition table. Delete its partition in Disk Management and make a new one.' }
        if ($first -lt $SECTORS) { throw "A partition starts at sector $first, so there is no room for the loader." }
        if ($old[$e] -eq 0x80) { $active = $i }
        if ([long]$first * 512 -eq $volumeAt) {
            if ($FAT -notcontains $type) { throw 'The stick has to be formatted with FAT32.' }
            $mine = $i
        }
    }
    if ($mine -lt 0) { throw "The drive isn't one of the stick's four main partitions." }
    if ($active -ge 0 -and $active -ne $mine) { throw 'Another partition of the stick is the active one.' }
    $new[446 + 16 * $mine] = 0x80
    return , $new
}

function Start-Work([string] $self) {
    $letter = $self.Substring(0, 1)
    if ($self.Substring(1, 1) -ne ':') { throw 'Put this file on the stick, and start it there.' }
    $partition = Get-Partition -DriveLetter $letter
    $disk = Get-Disk -Number $partition.DiskNumber
    if ($disk.BusType -ne 'USB' -or $disk.IsBoot -or $disk.IsSystem -or (Get-Volume -DriveLetter $letter).DriveType -ne 'Removable') {
        throw "$($letter): is not a USB stick. Put this file on the stick, and start it there."
    }
    if ($disk.LogicalSectorSize -ne 512) { throw 'The stick has sectors of another size than 512 bytes.' }
    if (-not (Test-Path "$($letter):\OSMASTER.SYS")) { throw 'Copy OSMASTER.SYS to the root of the stick first.' }

    $path = "\\.\PhysicalDrive$($disk.Number)"
    $old = [RawDisk]::Read($path, 0, $SECTORS * 512)
    $new = New-Start $old $partition.Offset
    if (Test-Same $old $new) { return 'This stick has the start-up code already. Nothing was changed.' }

    Write-Host ''
    Write-Host "Stick:  drive $($letter):, $($disk.FriendlyName), $([Math]::Round($disk.Size / 1e9, 1)) GB (disk $($disk.Number))"
    Write-Host 'This writes the start-up code for a BIOS in front of the partition.'
    Write-Host 'The files on the stick stay.'
    if (@($old[512..($old.Length - 1)] | Where-Object { $_ -ne 0 }).Count -gt 0) {
        Write-Host 'Another loader may be there now. It will not start any more.'
    }
    if ((Read-Host 'Write it (y/n)?') -ne 'y') { return 'Nothing was changed.' }

    # The first sector last: until then the stick is as it was.
    [RawDisk]::Write($path, 512, [byte[]]$new[512..($new.Length - 1)])
    [RawDisk]::Write($path, 0, [byte[]]$new[0..511])
    if (-not (Test-Same ([RawDisk]::Read($path, 0, $SECTORS * 512)) $new)) { throw 'The stick has not kept what was written.' }
    return 'Done. Eject the stick before you pull it out. It starts a PC with a BIOS now.'
}

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
try {
    if (-not $admin) {
        # Windows asks for permission, and the rest happens in a new window.
        Start-Process -FilePath $env:SELF -Verb RunAs
        exit 0
    }
    Add-Type -TypeDefinition $code
    Write-Host (Start-Work $env:SELF)
    $result = 0
} catch {
    Write-Host ''
    Write-Host "Nothing more was done: $($_.Exception.Message)"
    $result = 1
}
[void](Read-Host 'Press Enter to close')
exit $result
