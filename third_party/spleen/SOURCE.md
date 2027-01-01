# Spleen

- From: <https://github.com/fcambus/spleen>, version 2.0.2, through Debian's package
  `fonts-spleen` 2.0.2-1
- Copied: 2027-01-01, two sizes as bitmaps and `LICENSE`
- Licence: BSD-2-Clause

The characters of the PC's screen when a UEFI has started it, which has no characters of
its own. `src/platform/pc/uefiboot.zig` has them in it.

## Our changes

`cp437-8x16.fnt` and `cp437-16x32.fnt` are the 256 characters of code page 437, one after
the other, one bit for a pixel. `tools/font437.py` made them from `spleen-8x16.otf` and
`spleen-16x32.otf`. Spleen has no `►` and `◄`, so the script draws them, and it uses `⌙` for `∟`.
