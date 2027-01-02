# Commands in C

`DIR` and `MOUNT` have one source for TurboDOS-Zig, the Z80 and the 8086. `dir.c`, `mount.c` and
`tdos.h` are **copies**. The master is [`cmds/` of TurboDOS86](https://github.com/TurboDOS/TurboDOS86/tree/main/cmds):
change them there, and copy them with its `cmds/copies.sh --copy`.

`sys.h` and `crt.c` belong to this system: the types, the start and the system calls. `build.zig`
compiles them with `zig cc`, without the C library of `libtdos`.

`DIR` is compiled with `LONGDIR` here. `longdir.h` has the list with one line per file, and `longdir.zig`
takes long names from FAT drives, with `Folder` of `libtdos`.

`ready()` can't use T-function 21, which programs don't have here. It only says whether the machine
that has the drive answers.
