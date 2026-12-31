#!/usr/bin/env python3
"""Random numbers (RNDMGR, function 267) in QEMU on RV64, RV32 and x86-64.

    TDFSD_BIN=/path/to/tdfsd python3 tests/run_random.py [rv64] [rv32] [x64]

With the entropy device virtio-rng, without it, and on x86-64 also with a CPU that
has RDRAND.
"""

import concurrent.futures
import os
import re
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_services  # noqa: E402
from run_services import ARCHS, expect  # noqa: E402

run_services.PROGRAMS += ["RNDTST"]
for arch, (modules, *rest) in ARCHS.items():
    ARCHS[arch] = (modules + "\nRNDMGR", *rest)


class Machine(run_services.Machine):
    extra: list[str] = []

    def devices(self) -> list[str]:
        return self.extra


def numbers(m: Machine, *extra: str) -> tuple[str, set[str]]:
    m.extra = list(extra)
    sess = m.start({"SERVICES.SYS": ""})
    try:
        sess.wait_for(b"0A}", 30)
        out = sess.run_cmd("RNDTST", timeout=60)
        assert "TAKEN" not in out, out
        return out, set(re.findall(r"RANDOM ([0-9a-f]{64})\b", out))
    finally:
        sess.close()


def good(out: str, found: set[str]) -> set[str]:
    assert len(found) == 2, out
    ones = int(re.search(r"ONES (\d+)", out)[1])
    assert abs(ones - 4_000_000) < 10_000, out  # 7 times the usual deviation
    return found


def test_random(m: Machine) -> None:
    rng = "virtio-rng-pci" if m.arch == "x64" else "virtio-rng-device"
    seen = good(*numbers(m, "-device", rng)) | good(*numbers(m, "-device", rng))
    assert len(seen) == 4, seen  # others after each start
    out, found = numbers(m)
    if m.arch == "x64":
        expect(out, "NONE: NoRandomNumbers")
        assert not found, out
        seen |= good(*numbers(m, "-cpu", "max"))
    else:  # from the seed in the device tree
        seen |= good(out, found)
    assert len(seen) == 6, seen


def run_arch(arch: str, tmp: str) -> bool:
    start = time.monotonic()
    try:
        test_random(Machine(arch, tmp))
    except Exception as e:  # noqa: BLE001
        print(f"[{arch}] FAIL: {e!r}\n{e}", flush=True)
        return False
    print(f"[{arch}] PASS in {time.monotonic() - start:.0f} s", flush=True)
    return True


def main() -> int:
    archs = [a.lower() for a in sys.argv[1:]] or list(ARCHS)
    for arch in archs:
        if arch not in ARCHS:
            raise SystemExit(f"Unknown architecture {arch!r} (rv64, rv32 or x64)")
    with tempfile.TemporaryDirectory(prefix="tdos-random-") as tmp:
        with concurrent.futures.ThreadPoolExecutor() as pool:
            ok = all(list(pool.map(lambda a: run_arch(a, tmp), archs)))
    print("ALL RANDOM NUMBER TESTS PASSED" if ok else "FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
