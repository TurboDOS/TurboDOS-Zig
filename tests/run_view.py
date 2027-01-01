#!/usr/bin/env python3
"""The command VIEW, in QEMU on RV64, RV32 and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_view.py [rv64] [rv32] [x64]

This script is the terminal: it answers VIEW's questions, and compares each pixel that
comes with the picture that it has put into the file.
"""

import base64
import concurrent.futures
import os
import random
import re
import struct
import sys
import tempfile
import time
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_services  # noqa: E402
from run_services import ARCHS, Machine, expect  # noqa: E402

run_services.PROGRAMS += ["VIEW", "MKDIR"]
NO_PICTURES = b"\x1b[?1;2c"
PICTURES = b"\x1b_Gi=31;OK\x1b\\\x1b[6;%d;%dt\x1b[4;480;640t\x1b[?62;c"
PASSES = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]
CHANNELS = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}


def chunk(kind: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    return a if pa <= pb and pa <= pc else b if pb <= pc else c


def rows(samples: list[list[list[int]]], depth: int) -> bytes:
    """One pass of a picture, with each filter in turn."""
    out = bytearray()
    above = None
    for y, line in enumerate(samples):
        bits = "".join(f"{v:0{depth}b}" for px in line for v in px)
        bits += "0" * (-len(bits) % 8)
        raw = bytes(int(bits[i:i + 8], 2) for i in range(0, len(bits), 8))
        above = above or bytes(len(raw))
        n = max(1, len(line[0]) * depth // 8)
        filt = (y + 4) % 5
        out.append(filt)
        for i, v in enumerate(raw):
            a = raw[i - n] if i >= n else 0
            c = above[i - n] if i >= n else 0
            out.append((v - (0, a, above[i], (a + above[i]) // 2, paeth(a, above[i], c))[filt]) & 255)
        above = raw
    return bytes(out)


def png(w: int, h: int, color: int, depth: int, interlaced: bool = False, clear: bool = False) -> tuple[bytes, bytes, int]:
    """A file, its pixels and how many bytes each of them has."""
    rnd = random.Random(w * 1000 + h * 100 + color * 10 + depth)
    top = (1 << depth) - 1
    px = [[[rnd.randint(0, top) for _ in range(CHANNELS[color])] for _ in range(w)] for _ in range(h)]
    extra = b""
    palette = [[rnd.randint(0, 255) for _ in range(3)] + [255] for _ in range(top + 1)]
    key = px[h // 2][w // 2]
    if color == 3:
        extra = chunk(b"PLTE", bytes(v for c in palette for v in c[:3]))
        if clear:
            for c in palette[:2]:
                c[3] = rnd.randint(0, 255)
            extra += chunk(b"tRNS", bytes(c[3] for c in palette[:2]))
    elif clear:
        extra = chunk(b"tRNS", b"".join(struct.pack(">H", v) for v in key))

    def rgba(p: list[int]) -> list[int]:
        if color == 3:
            return palette[p[0]]
        v = [x >> 8 for x in p] if depth == 16 else [x * 255 // top for x in p]
        if color in (0, 2):
            return (v * 3)[:3] + [0 if clear and p == key else 255]
        return [v[0]] * 3 + [v[1]] if color == 4 else v

    if interlaced:
        raw = b"".join(rows([line[x0::dx] for line in px[y0::dy]], depth)
                       for x0, y0, dx, dy in PASSES if x0 < w and y0 < h)
    else:
        raw = rows(px, depth)
    data = zlib.compress(raw)
    cut = len(data) // 3
    parts = [data[:cut], b"", data[cut:]]
    file = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, depth, color, 0, 0, interlaced))
    file += chunk(b"tEXt", b"Comment\0" + b"x" * 300) + extra + b"".join(chunk(b"IDAT", p) for p in parts) + chunk(b"IEND", b"")
    n = 4 if clear or color in (4, 6) else 3
    return file, bytes(v for line in px for p in line for v in rgba(p)[:n]), n


def received(out: bytes) -> tuple[int, int, int, bytes, bytes]:
    """Width, height, bytes per pixel, the pixels, and the text around them."""
    codes = re.findall(rb"\x1b_G([^;\x1b]*);([^\x1b]*)\x1b\\", out)
    first = dict(k.split(b"=") for k in codes[0][0].split(b","))
    assert first[b"a"] == b"T" and first[b"q"] == b"2", codes[0]
    w, h, n = int(first[b"s"]), int(first[b"v"]), int(first[b"f"]) // 8
    for i, (keys, data) in enumerate(codes):
        assert len(data) <= 4096 and len(data) % 4 == 0, len(data)
        assert keys.endswith(b"m=0" if i == len(codes) - 1 else b"m=1"), (i, keys)
        assert i == 0 or keys[:-1] == b"m=", keys
    return w, h, n, b"".join(base64.b64decode(d) for _, d in codes), re.sub(rb"\x1b_G.*?\x1b\\", b"", out, flags=re.S)


def view(sess, name: str, answer: bytes) -> bytes:
    sess.proc.stdin.write(f"VIEW {name}\r".encode())
    sess.wait_for(b"\x1b[c")
    sess.proc.stdin.write(answer)
    return sess.wait_for(b"0A}", 40)


def run_arch(arch: str, tmp: str) -> None:
    m = Machine(arch, tmp)
    sess = m.start({"SERVICES.SYS": ""})

    def put(name: str, data: bytes) -> None:
        with open(os.path.join(m.drive, name), "wb") as f:
            f.write(data)

    try:
        sess.wait_for(b"0A}")
        answer = PICTURES % (16, 8)
        count = 0
        for color, depths in {0: (1, 2, 4, 8, 16), 2: (8, 16), 3: (1, 2, 4, 8), 4: (8, 16), 6: (8, 16)}.items():
            for depth in depths:
                for interlaced, clear in ((False, False), (True, color < 4)):
                    file, want, n = png(37, 23, color, depth, interlaced, clear)
                    put("P.PNG", file)
                    got = received(view(sess, "P.PNG", answer))
                    assert got[:4] == (37, 23, n, want), (color, depth, interlaced, got[:3])
                    count += 1
        for w, h in ((1, 1), (3, 2), (1, 9), (1024, 1)):  # passes without a pixel, and exactly one piece
            file, want, n = png(w, h, 2, 8, w < 1024)
            put("P.PNG", file)
            assert received(view(sess, "P.PNG", PICTURES % (16, 16)))[:4] == (w, h, n, want), (w, h)
        print(f"{arch}: {count} kinds of PNG: PASS", flush=True)

        # Larger than the terminal with its 80 x 24 characters: made smaller.
        file, full, _ = png(240, 184, 2, 8)
        put("BIG.PNG", file)
        w, h, n, got, text = received(view(sess, "BIG.PNG", PICTURES % (4, 2)))
        assert (w, h, n) == (120, 92, 3), (w, h, n)
        for y in range(h):
            for x in range(w):
                for c in range(3):
                    four = [full[((y * 2 + j) * 240 + x * 2 + i) * 3 + c] for j in (0, 1) for i in (0, 1)]
                    assert abs(got[(y * w + x) * 3 + c] - sum(four) / 4) <= 0.5, (x, y, c)
        assert text == b"\r\n\r\n0A}" or text.endswith(b"\r\n0A}"), text
        # A second terminal on the same session, whose answers come later.
        for a in (answer + answer, NO_PICTURES + answer, answer + NO_PICTURES):
            out = view(sess, "P.PNG", a)
            assert received(out)[:2] == (1024, 1) or received(out)[0] == 640, out[:200]
            sess.proc.stdin.write(b"\r")  # nothing is left of the answers
            assert sess.wait_for(b"0A}") == b"\r\n0A}"
        print(f"{arch}: sizes and terminals: PASS", flush=True)

        expect(view(sess, "P.PNG", NO_PICTURES).decode(), "This terminal can't show pictures\r\n")
        start = time.monotonic()
        expect(view(sess, "P.PNG", b"").decode(), "This terminal can't show pictures\r\n")
        assert time.monotonic() - start < 5
        os.mkdir(os.path.join(m.drive, "sub"))
        put("sub/Q.PNG", file)
        assert received(view(sess, "A:/SUB/Q.PNG", answer))[:2] == (240, 184)
        assert b"0A}" in sess.run_cmd("VER").encode()  # still in the root
        for cmd, text in (("VIEW", "Usage: VIEW"), ("VIEW A B", "Usage: VIEW"), ("VIEW NONE.PNG", "File not found"),
                          ("VIEW *.PNG", "Invalid filename"), ("VIEW X:Y", "Invalid drive"), ("VIEW NO/P.PNG", "Directory not found")):
            expect(sess.run_cmd(cmd), text)
        for data, text in ((b"GIF89a" * 9, "Not a PNG"), (b"", "Not a PNG"), (file[:20], "damaged"), (file[:400], "damaged"),
                           (file.replace(b"\x08\x02", b"\x07\x02", 1), "damaged"),
                           (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 40000, 2, 8, 2, 0, 0, 0)), "too large"),
                           (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 9000, 9000, 8, 2, 0, 0, 1))
                            + chunk(b"IDAT", b""), "Not enough memory")):
            put("BAD.PNG", data)
            sess.proc.stdin.write(b"VIEW BAD.PNG\r")
            out = b""
            if data == file[:400]:
                out = sess.wait_for(b"\x1b[c")
                sess.proc.stdin.write(answer)
            expect((out + sess.wait_for(b"0A}")).decode("latin1"), text)
        # Damaged in the middle: the terminal still gets a whole picture, and then the message.
        for data in (file[:60000], file[:60000] + b"\0\0\0" + file[60003:]):
            put("BAD.PNG", data)
            w, h, n, got, text = received(view(sess, "BAD.PNG", answer))
            assert len(got) == w * h * n and got[:9000] == full[:9000], (w, h, n, len(got))
            expect(text.decode(), "The picture is damaged")
        print(f"{arch}: messages and damaged files: PASS", flush=True)
        big, _, _ = png(640, 368, 2, 8)
        put("BIG.PNG", big)
        start = time.monotonic()
        assert received(view(sess, "BIG.PNG", answer))[:2] == (640, 368)
        print(f"{arch}: 640 x 368 pixels in {time.monotonic() - start:.1f} s", flush=True)
    finally:
        sess.close()


def main() -> int:
    archs = [a.lower() for a in sys.argv[1:]] or list(ARCHS)
    with tempfile.TemporaryDirectory(prefix="tdos-view-") as tmp:
        with concurrent.futures.ThreadPoolExecutor() as pool:
            list(pool.map(lambda a: run_arch(a, tmp), archs))
    print(f"ALL VIEW TESTS PASSED ({', '.join(archs)})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
