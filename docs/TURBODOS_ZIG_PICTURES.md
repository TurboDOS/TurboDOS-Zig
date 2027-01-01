# Pictures on the screen of a PC (`CONPIC`)

Programs can show pictures on the screen of a PC that a UEFI has started, beside the
text, with [kitty's graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/).
`VIEW` does so for PNG files. The same program works on a terminal such as kitty or
Ghostty over Telnet: the codes are the same.

| Machine | Pictures |
|---|---|
| PC started by a UEFI, with `CONVGA` and `CONPIC` in its `.GEN` file (`sys/PCSLV.GEN`) | yes |
| PC started by a BIOS | no: its screen is in the VGA's text mode, which has no pixels |
| Pano | no: the FPGA draws the characters |
| Telnet, `tdattach`, a serial line | as the terminal at the other end can |

A system without `CONPIC` doesn't grow. With it, the PC's system is about 22 KB larger.

## What a program can do

A code is `ESC _ G`, keys with their values, `;`, data, `ESC \`. Ask first, as `VIEW`
does: `ESC _ G i=31,s=1,v=1,a=q,f=24;AAAA ESC \`, then `ESC [ c`. A terminal without
pictures answers only the second one.

| Action | Keys |
|---|---|
| Send a picture: `a=t`, or `a=T` to show it at once | `f=24` (red, green, blue) or `f=32` (and how much it covers), `s` and `v` width and height (1 to 10000), the pixels as base64. `m=1`: more follows, in codes with only `m` and the data. A piece has up to 4096 characters, a multiple of 4 |
| Show one that was sent: `a=p` | `i` its id, or `I` its number |
| Where and how (`a=T`, `a=p`) | at the cursor; `X`, `Y` pixels into the first character; `x`, `y`, `w`, `h` only this part of the picture; `c`, `r` scaled to columns and rows (with one of them the other follows); `z` above the text, or below it if negative; `p` a name for the place; `C=1` leaves the cursor where it is |
| Delete: `a=d` | `d=a` all, `i` by id, `n` by number, `r` ids from `x` to `y`, `c` at the cursor, `p` and `q` at a cell, `x` a column, `y` a row, `z` by order. As a capital letter it also frees the memory |
| Ask: `a=q` | as `a=t`, but nothing is kept |

- There is an answer, `ESC _ G i=...;OK ESC \` or an error (`EINVAL`, `ENOENT`, `ENOSPC`),
  only to a code with `i` or `I`. `q=1` leaves out the OK, `q=2` the errors too.
- `ESC [ 14 t`, `ESC [ 16 t` and `ESC [ 18 t` ask for the size of the screen in pixels, of a
  character in pixels, and of the screen in characters.
- After a picture the cursor is right of its last row. The text scrolls if that is
  below the screen.
- Pictures scroll with the text. In a scrolling region only those do that are
  completely in it. `ESC [ 2 J` and `ESC c` take them away; the codes that erase a part of
  the screen don't.
- A picture stays when its program ends. Without an id, its memory is free as soon as it
  is nowhere on the screen.

Not there, and answered with `EINVAL`: PNG or compressed data in a code (`f=100`, `o=z`),
pictures by file name (`t=f`), animation, places that follow characters (`U=1`) or other
pictures (`P`, `Q`). Scaling doesn't blend (as `k=2`).

## Sessions, and the serial port

Each session has its own pictures on its own screen. One that isn't in front goes on
receiving them, and Alt-F1 to Alt-F4 show the screen with its pictures.

A code that is broken off by Ctrl-S or a disk error takes its picture with it: see
"Attention Keys for Sessions" in `TURBODOS_ZIG_SESSIONS.md`.

COM1 shows the same text as the screen, but no `ESC _` codes, if the screen can show
pictures: one that fills the screen would take about 6 minutes there.

## Memory

`PICMB` in the `.PAR` file is the most that the pictures of one session may take, in MB: 32
if it isn't there, at most 255, and 0 for no pictures. A picture takes 4 bytes for a pixel,
so one of 1280 x 768 takes 3.75 MB. Nothing is taken before a picture arrives. When the
limit is reached or the PC has no more memory, the oldest pictures go that aren't on the
screen. If that isn't enough, the program gets `ENOSPC`. A session has up to 64 pictures
and 128 places.

## How it works

`src/drivers/vt100.zig` gives the codes to `src/drivers/conpic.zig` and tells it when the text
scrolls. That keeps the pixels in pages of 4 KB. `src/drivers/framebuffer.zig` draws a
character cell line by line: the background, the pictures below the text, the character, the
pictures above it. Cells without a picture are drawn as before. Of those with one, 40 are
drawn a thousand times a second, so that the devices, which such a PC looks at as often,
don't have to wait: a full screen of pictures takes about 50 ms.

Tests: `zig build test`, and `tests/run_pc.py uefi usbnet`, which compares the screen of a PC
in QEMU pixel by pixel.
