#!/usr/bin/env python3
"""Draws the 256 characters of code page 437 with a font, one bit for a pixel, for
src/platform/pc/uefiboot.zig. Needs Pillow and fontTools.

    font437.py FONT.otf WIDTH HEIGHT OUT.fnt
"""
import sys

from fontTools.ttLib import TTFont
from PIL import Image, ImageDraw, ImageFont

# What the VGA shows for 0x00 to 0x1F and 0x7F.
LOW = " ☺☻♥♦♣♠•◘○◙♂♀♪♫☼►◄↕‼¶§▬↨↑↓→←∟↔▲▼"
# Two that Spleen doesn't have are drawn here, and a third is taken from one that looks the same.
TRIANGLES = {"►": (0, 1), "◄": (1, 0)}
SAME = {"∟": "⌙"}
name, width, height, target = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
font = ImageFont.truetype(name, height)
known = TTFont(name).getBestCmap()
out = b""
for code in range(256):
    ch = LOW[code] if code < 32 else "⌂" if code == 127 else bytes([code]).decode("cp437")
    ch = ch if ord(ch) in known else SAME.get(ch, ch)
    if ord(ch) not in known and ch not in TRIANGLES:
        sys.exit(f"{code:02x} {ch} isn't in the font")
    picture = Image.new("1", (width, height))
    if ord(ch) in known:
        ImageDraw.Draw(picture).text((0, 0), ch, font=font, fill=1)
    else:
        flat, tip = (x * (width - 2) for x in TRIANGLES[ch])
        half = width // 2 - 1
        ImageDraw.Draw(picture).polygon([(flat, height // 2 - half), (tip, height // 2), (flat, height // 2 + half)], fill=1)
    out += picture.tobytes()
with open(target, "wb") as f:
    f.write(out)
