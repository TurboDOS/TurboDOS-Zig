#!/usr/bin/env python3
"""End-to-end QEMU regression test for Issue #21 across RV64, RV32, and x86-64.

Reproduces both conditions from Issue #21 with a real tdfsd (route = 1):
1. Drive K: routed to a live mock TurboDOS 1.4x Z80 master (node 0x0108 over
   link-v3 TCP) that serves CP/M FCB calls + T-19, and replies AL=0 with an
   untouched FCB to T-44/T-45/T-48/T-49 (and SVDISP-style unchanged AL on a
   second drive M:). Verifies TYPE, COPY read, COPY write, DUMP, and DIR.
2. Drive L: routed to an offline node (0x0109), so tdfsd returns no_service
   (AL=0xFF). Verifies DIR L:, DIR L:SUB, and DRIVE L: print "Network error"
   (not "No file"), and unassigned drive P: prints "Invalid drive".
"""

import os
import select
import shlex
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ZIG = os.path.join(ROOT, ".tools", "zig")
TDFSD = os.environ.get("TDFSD_BIN", os.path.join(ROOT, "..", "tdfsd", "tdfsd"))
EXTRA_X64 = shlex.split(os.environ.get("QEMU_X64_ARGS", ""))

LK_FLAG = 0x7E
LK_ESC = 0x7D
FT_DATA = 0x01
FT_ACK = 0x02
FT_HELLO = 0x03
FT_PING = 0x04
FT_PONG = 0x05

LK_PIGGY = 0x80
LK_PIGGY_SEQ = 0x40

M_LEN = 0x00
M_DID = 0x01
M_PID = 0x03
M_SID = 0x04
M_OID = 0x06
M_OPR = 0x08
M_LVL = 0x09
M_FCD = 0x0A
M_AL = 0x0B
M_CL = 0x0C
M_CH = 0x0D
M_DL = 0x0E
M_DH = 0x0F
M_BL = 0x10
M_BH = 0x11
M_USR = 0x12
M_FCB = 0x13
M_REC = 0x38

FCD_CONT = 0x04
FCD_RPFCB = 0x20
FCD_RPREC = 0x40
FCD_REPLY = 0x80

TEST_TXT = b"Line 1 from Z80 TurboDOS 1.4x master without T-44/T-45 extensions!\n"
assert len(TEST_TXT) == 67

README_TXT = b"Hello from tdfsd B:README.TXT copied onto legacy TurboDOS 1.4x master!\r\n"


def crc16(data: bytes) -> int:
    crc = 0xFFFF
    for b in data:
        crc ^= b << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if (crc & 0x8000) else (crc << 1) & 0xFFFF
    return crc


def encode_frame(ftype: int, seq: int, payload: bytes) -> bytes:
    raw = bytes([ftype, seq]) + payload
    c = crc16(raw)
    raw += bytes([c >> 8, c & 0xFF])
    out = bytearray([LK_FLAG])
    for b in raw:
        if b in (LK_FLAG, LK_ESC):
            out.append(LK_ESC)
            out.append(b ^ 0x20)
        else:
            out.append(b)
    out.append(LK_FLAG)
    return bytes(out)


def fcb_name11(fcb: bytes) -> bytes:
    return bytes(b & 0x7F for b in fcb[1:12])


def match_name11(name11: bytes, pat11: bytes) -> bool:
    for a, b in zip(name11, pat11):
        if b != ord("?") and a != b:
            return False
    return True


class MockLegacyMaster(threading.Thread):
    """Simulates a classic Z80 TurboDOS 1.4x master (without T-44/T-45/T-48/T-49)."""

    def __init__(self, port: int, node: int, svdisp_skip: bool = False):
        super().__init__(daemon=True)
        self.port = port
        self.node = node
        self.svdisp_skip = svdisp_skip
        self.stop_ev = threading.Event()
        self.ready_ev = threading.Event()
        self.error = None
        self.files: dict[bytes, bytearray] = {
            b"TEST    TXT": bytearray(TEST_TXT),
        }
        self.t44_seen = 0
        self.t45_seen = 0
        self.search_results: list[bytes] = []
        self.search_pos = 0
        self.txseq = 0
        self.last_rx_seq = -1

    def _send_frame(self, sock: socket.socket, ftype: int, seq: int, payload: bytes = b"") -> None:
        sock.sendall(encode_frame(ftype, seq, payload))

    def _handle_tdos_msg(self, q: bytearray) -> bytes:
        r = bytearray(q)
        # Swap DID and SID
        r[M_DID : M_DID + 2] = q[M_SID : M_SID + 2]
        r[M_SID : M_SID + 2] = q[M_DID : M_DID + 2]
        r[M_FCD] = (q[M_FCD] & ~FCD_CONT) | FCD_REPLY

        is_t = (q[M_USR] & 0x20) != 0
        fn = q[M_CL]
        fcd = r[M_FCD]

        # Reply length from FCD reply bits (NETSVC SETLEN)
        rlen = 0x13
        if fcd & FCD_RPFCB:
            rlen += 0x25
        if fcd & FCD_RPREC:
            rlen += 0x80
        if len(r) < rlen:
            r.extend(b"\x00" * (rlen - len(r)))
        else:
            del r[rlen:]
        r[M_LEN] = rlen

        if is_t:
            if fn == 0:
                r[M_AL] = 0
                return bytes(r)
            if fn == 19:  # T-19 Alloc Info: 2K blocks, 512 total, 256 free
                r[M_AL] = 0x84
                r[M_CL] = 8
                r[M_BL] = 0x00
                r[M_BH] = 0x02
                r[M_DL] = 0x00
                r[M_DH] = 0x01
                return bytes(r)
            if fn in (44, 45, 48, 49):
                if fn == 44:
                    self.t44_seen += 1
                elif fn == 45:
                    self.t45_seen += 1
                # Classic TurboDOS 1.4x master without T-44..49:
                # - OSNTRY DECODE path zeroes AL=0 and leaves FCB untouched
                # - NETSVC SVDISP skip path leaves AL untouched and FCB untouched
                if not self.svdisp_skip:
                    r[M_AL] = 0
                return bytes(r)
            if fn == 41:  # No FATDIR on classic Z80 master
                r[M_AL] = 0xFF
                return bytes(r)
            r[M_AL] = 0
            return bytes(r)

        # C-functions
        fcb = r[M_FCB : M_FCB + 36]
        name = fcb_name11(fcb)

        if fn == 15:  # C-15 Open
            if name in self.files:
                r[M_FCB + 13] = 0
                r[M_FCB + 16] = 0x5A
                r[M_FCB + 17] = 0x38
                r[M_AL] = 0
            else:
                r[M_AL] = 0xFF
        elif fn == 16:  # C-16 Close
            r[M_AL] = 0 if name in self.files else 0xFF
        elif fn == 17:  # C-17 Search First
            self.search_results = [k for k in sorted(self.files.keys()) if match_name11(k, name)]
            self.search_pos = 0
            if self.search_pos < len(self.search_results):
                hit = self.search_results[self.search_pos]
                self.search_pos += 1
                r[M_REC : M_REC + 128] = b"\x00" * 128
                r[M_REC] = 0
                r[M_REC + 1 : M_REC + 12] = hit
                r[M_AL] = 0
            else:
                r[M_AL] = 0xFF
        elif fn == 18:  # C-18 Search Next
            if self.search_pos < len(self.search_results):
                hit = self.search_results[self.search_pos]
                self.search_pos += 1
                r[M_REC : M_REC + 128] = b"\x00" * 128
                r[M_REC] = 0
                r[M_REC + 1 : M_REC + 12] = hit
                r[M_AL] = 0
            else:
                r[M_AL] = 0xFF
        elif fn == 19:  # C-19 Delete
            if name in self.files:
                del self.files[name]
                r[M_AL] = 0
            else:
                r[M_AL] = 0xFF
        elif fn == 20:  # C-20 Read Sequential
            data = self.files.get(name)
            if data is None:
                r[M_AL] = 0xFF
            else:
                ext = ((fcb[14] & 0x3F) << 5) | (fcb[12] & 0x1F)
                rec = ext * 128 + (fcb[32] & 0x7F)
                off = rec * 128
                if off >= len(data):
                    r[M_AL] = 1  # EOF
                else:
                    chunk = data[off : off + 128]
                    padded = bytes(chunk) + b"\x1a" * (128 - len(chunk))
                    r[M_REC : M_REC + 128] = padded
                    next_rec = rec + 1
                    r[M_FCB + 32] = next_rec & 0x7F
                    next_ext = next_rec >> 7
                    r[M_FCB + 12] = next_ext & 0x1F
                    r[M_FCB + 14] = (next_ext >> 5) & 0x3F
                    r[M_AL] = 0
        elif fn == 21:  # C-21 Write Sequential
            data = self.files.get(name)
            if data is None:
                r[M_AL] = 0xFF
            else:
                ext = ((fcb[14] & 0x3F) << 5) | (fcb[12] & 0x1F)
                rec = ext * 128 + (fcb[32] & 0x7F)
                off = rec * 128
                req_rec = q[M_REC : M_REC + 128]
                if len(data) < off + 128:
                    data.extend(b"\x00" * (off + 128 - len(data)))
                data[off : off + 128] = req_rec
                next_rec = rec + 1
                r[M_FCB + 32] = next_rec & 0x7F
                next_ext = next_rec >> 7
                r[M_FCB + 12] = next_ext & 0x1F
                r[M_FCB + 14] = (next_ext >> 5) & 0x3F
                r[M_AL] = 0
        elif fn == 22:  # C-22 Make
            if name in self.files:
                r[M_AL] = 0xFF
            else:
                self.files[name] = bytearray()
                r[M_FCB + 12] = 0
                r[M_FCB + 13] = 0
                r[M_FCB + 14] = 0
                r[M_FCB + 32] = 0
                r[M_FCB + 16] = 0x5A
                r[M_FCB + 17] = 0x38
                r[M_AL] = 0
        else:
            r[M_AL] = 0xFF

        return bytes(r)

    def run(self) -> None:
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            for _ in range(50):
                try:
                    sock.connect(("127.0.0.1", self.port))
                    break
                except OSError:
                    time.sleep(0.05)
            else:
                self.error = "MockLegacyMaster: could not connect to tdfsd"
                self.ready_ev.set()
                return

            sock.setblocking(False)
            boot_id = (os.getpid() ^ (self.node << 8)) & 0xFFFFFFFF
            hello_payload = struct.pack("<BBHIH", 3, 0, self.node, boot_id, 0)
            self._send_frame(sock, FT_HELLO, 0, hello_payload)

            in_frame = False
            esc = False
            fbuf = bytearray()

            while not self.stop_ev.is_set():
                rlist, _, _ = select.select([sock], [], [], 0.05)
                if not rlist:
                    continue
                chunk = sock.recv(4096)
                if not chunk:
                    break
                for b in chunk:
                    if b == LK_FLAG:
                        if in_frame and len(fbuf) >= 4:
                            if crc16(bytes(fbuf[:-2])) == ((fbuf[-2] << 8) | fbuf[-1]):
                                ftype = fbuf[0]
                                seq = fbuf[1]
                                payload = bytes(fbuf[2:-2])
                                if ftype == FT_HELLO:
                                    if seq == 0:
                                        self._send_frame(sock, FT_HELLO, 1, hello_payload)
                                    self.ready_ev.set()
                                elif ftype == FT_PING:
                                    self._send_frame(sock, FT_PONG, seq)
                                elif ftype == FT_DATA:
                                    dseq = seq & 1
                                    self._send_frame(sock, FT_ACK, dseq)
                                    if dseq != self.last_rx_seq:
                                        self.last_rx_seq = dseq
                                        reply = self._handle_tdos_msg(bytearray(payload))
                                        self._send_frame(sock, FT_DATA, self.txseq, reply)
                                        self.txseq ^= 1
                        fbuf.clear()
                        in_frame = True
                        esc = False
                    elif in_frame:
                        if esc:
                            fbuf.append(b ^ 0x20)
                            esc = False
                        elif b == LK_ESC:
                            esc = True
                        else:
                            fbuf.append(b)
        except Exception as exc:
            self.error = str(exc)
            self.ready_ev.set()
        finally:
            sock.close()


def alloc_free_port(kind: int) -> int:
    with socket.socket(socket.AF_INET, kind) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def rv32_bios_args() -> list[str]:
    if not os.path.exists("/usr/share/qemu/opensbi-riscv32-generic-fw_dynamic.bin"):
        deb_fw = "/usr/lib/riscv32-linux-gnu/opensbi/generic/fw_dynamic.bin"
        if os.path.exists(deb_fw):
            return ["-bios", deb_fw]
    return []


def build_arch(tmp: str, label: str, gen_rel: str, elf_name: str, ext: str) -> tuple[str, str]:
    prefix = os.path.join(tmp, f"out_{label}")
    gen_path = os.path.join(tmp, f"{label}.GEN")
    par_path = os.path.join(tmp, f"{label}.PAR")
    shutil.copy2(os.path.join(ROOT, gen_rel), gen_path)
    with open(par_path, "w") as f:
        f.write(
            "AUTUSR = 0x80\n"
            "COMPAT = 0x80\n"
            "SRHDRV = 0xFF\n"
            "ATNCHR = 0x13\n"
            "DEFDID = (0x0101)\n"
            "NMBCKT = 1\n"
            "CKTAST = (0x0100),(CKTDRA)\n"
            "DSKAST = 0x80,(0x0101)\n"
            "         0x81,(0x0101)\n"
            "         0xFF,(0x0000)\n"
            "         0xFF,(0x0000)\n"
            "         0xFF,(0x0000)\n"
            "         0xFF,(0x0000)\n"
            "         0xFF,(0x0000)\n"
            "         0xFF,(0x0000)\n"
            "         0xFF,(0x0000)\n"
            "         0xFF,(0x0000)\n"
            "         0x80,(0x0108)\n"  # K: online legacy Z80 master (OSNTRY DECODE AL=0 no-op)
            "         0x80,(0x0109)\n"  # L: offline routed node -> tdfsd no_service AL=0xFF
            "         0x80,(0x0107)\n"  # M: online legacy Z80 master (NETSVC SVDISP skip)
            "PTRAST = 0x80,(0x0101)\n"
            "QUEAST = 0x80,(0x0101)\n"
            "TPAMB = 16\n"
        )
    subprocess.run([ZIG, "build", f"-Dgen={gen_path}", "-p", prefix], cwd=ROOT, check=True)
    elf = os.path.join(prefix, "bin", elf_name)
    return elf, os.path.join(prefix, "bin")


def wait_for_since(proc, buf: bytearray, start_idx: int, needle: bytes, timeout_s: float, label: str) -> None:
    t0 = time.monotonic()
    while time.monotonic() - t0 < timeout_s:
        try:
            chunk = os.read(proc.stdout.fileno(), 4096)
            if chunk:
                buf.extend(chunk)
        except BlockingIOError:
            pass
        if needle in buf[start_idx:]:
            return
        if proc.poll() is not None:
            raise RuntimeError(f"{label}: QEMU exited early ({proc.returncode}):\n{buf.decode(errors='replace')}")
        time.sleep(0.02)
    raise RuntimeError(f"{label}: timed out waiting for {needle!r}:\n{buf[start_idx:].decode(errors='replace')}")


def send_cmd(proc, buf: bytearray, cmd: str, prompt: bytes, label: str, timeout_s: float = 10.0) -> str:
    start = len(buf)
    proc.stdin.write((cmd + "\r").encode("ascii"))
    proc.stdin.flush()
    wait_for_since(proc, buf, start, prompt, timeout_s, f"{label} `{cmd}`")
    return buf[start:].decode("latin1", errors="replace")


def run_arch(tmp: str, label: str, gen_rel: str, elf_name: str, ext: str, qemu_cmd_fn) -> None:
    elf, bin_dir = build_arch(tmp, label, gen_rel, elf_name, ext)
    drv_a = os.path.join(tmp, f"drv_a_{label}")
    drv_b = os.path.join(tmp, f"drv_b_{label}")
    os.makedirs(drv_a, exist_ok=True)
    os.makedirs(drv_b, exist_ok=True)

    for cmd in ("DIR", "DRIVE", "TYPE", "COPY", "DUMP"):
        src = os.path.join(bin_dir, f"{cmd}.{ext}")
        shutil.copy2(src, os.path.join(drv_a, f"{cmd}.{ext}"))
    with open(os.path.join(drv_b, "README.TXT"), "wb") as f:
        f.write(README_TXT)

    tdfsd_udp = alloc_free_port(socket.SOCK_DGRAM)
    qemu_udp = alloc_free_port(socket.SOCK_DGRAM)
    tdfsd_tcp = alloc_free_port(socket.SOCK_STREAM)

    sys_dir = os.path.join(tmp, f"sys_{label}")
    os.makedirs(sys_dir, exist_ok=True)
    conf_path = os.path.join(tmp, f"tdfsd_{label}.conf")
    with open(conf_path, "w") as f:
        f.write(
            f"node = 0x0101\n"
            f"route = allow\n"
            f"assign = 0x0120-0x01FE\n"
            f"listen = 127.0.0.1:{tdfsd_tcp}\n"
            f"ether = udp:127.0.0.1:{tdfsd_udp}\n"
            f"mac = 02:00:54:44:46:53\n"
            f"sysdir = {sys_dir}\n"
            f"drive A = {drv_a}\n"
            f"drive B = {drv_b}\n"
        )

    tdfsd_log = open(os.path.join(tmp, f"tdfsd_{label}.log"), "wb")
    tdfsd_proc = subprocess.Popen([TDFSD, "-c", conf_path, "-v"], stdout=tdfsd_log, stderr=subprocess.STDOUT)
    master_decode = MockLegacyMaster(tdfsd_tcp, 0x0108, svdisp_skip=False)
    master_svdisp = MockLegacyMaster(tdfsd_tcp, 0x0107, svdisp_skip=True)
    qemu_proc = None

    try:
        master_decode.start()
        master_svdisp.start()
        if not master_decode.ready_ev.wait(timeout=5.0) or master_decode.error:
            raise RuntimeError(f"{label}: master_decode failed: {master_decode.error}")
        if not master_svdisp.ready_ev.wait(timeout=5.0) or master_svdisp.error:
            raise RuntimeError(f"{label}: master_svdisp failed: {master_svdisp.error}")

        qemu_cmd = qemu_cmd_fn(elf, qemu_udp, tdfsd_udp)
        qemu_proc = subprocess.Popen(qemu_cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        os.set_blocking(qemu_proc.stdout.fileno(), False)
        buf = bytearray()

        wait_for_since(qemu_proc, buf, 0, b"0A}", 15.0, f"{label} boot")

        # 1. TYPE K:TEST.TXT on legacy Z80 master (OSNTRY DECODE AL=0 no-op):
        out = send_cmd(qemu_proc, buf, "TYPE K:TEST.TXT", b"0A}", label)
        if TEST_TXT.decode("ascii").strip() not in out:
            raise RuntimeError(f"{label}: TYPE K:TEST.TXT truncated!\n{out}")

        # 2. COPY K:TEST.TXT B:BACK.TXT ;N (read from legacy master -> tdfsd):
        out = send_cmd(qemu_proc, buf, "COPY K:TEST.TXT B:BACK.TXT ;N", b"0A}", label)
        if "copied to" not in out:
            raise RuntimeError(f"{label}: COPY K:TEST.TXT B:BACK.TXT failed!\n{out}")
        with open(os.path.join(drv_b, "BACK.TXT"), "rb") as f:
            back = f.read()
        if len(back) < 67 or back[:67] != TEST_TXT:
            raise RuntimeError(f"{label}: B:BACK.TXT truncated/corrupted: len={len(back)} data={back!r}")

        # 3. COPY B:README.TXT K:WRITTEN.TXT ;N (write from tdfsd -> legacy master):
        out = send_cmd(qemu_proc, buf, "COPY B:README.TXT K:WRITTEN.TXT ;N", b"0A}", label)
        if "copied to" not in out or "Unable to" in out:
            raise RuntimeError(f"{label}: COPY B:README.TXT K:WRITTEN.TXT failed!\n{out}")
        written = master_decode.files.get(b"WRITTEN TXT")
        if written is None or bytes(written[: len(README_TXT)]) != README_TXT:
            raise RuntimeError(f"{label}: K:WRITTEN.TXT missing/corrupted on master: {written!r}")

        # 4. Also verify M: (NETSVC SVDISP skip path) TYPE + COPY write:
        out = send_cmd(qemu_proc, buf, "TYPE M:TEST.TXT", b"0A}", label)
        if TEST_TXT.decode("ascii").strip() not in out:
            raise RuntimeError(f"{label}: TYPE M:TEST.TXT truncated!\n{out}")
        out = send_cmd(qemu_proc, buf, "COPY B:README.TXT M:SVWRIT.TXT ;N", b"0A}", label)
        if "copied to" not in out or "Unable to" in out:
            raise RuntimeError(f"{label}: COPY B:README.TXT M:SVWRIT.TXT failed!\n{out}")
        svwrit = master_svdisp.files.get(b"SVWRIT  TXT")
        if svwrit is None or bytes(svwrit[: len(README_TXT)]) != README_TXT:
            raise RuntimeError(f"{label}: M:SVWRIT.TXT missing/corrupted on master: {svwrit!r}")

        # 5. DIR K: lists both TEST.TXT and WRITTEN.TXT:
        out = send_cmd(qemu_proc, buf, "DIR K:", b"0A}", label)
        if "TEST" not in out or "WRITTEN" not in out:
            raise RuntimeError(f"{label}: DIR K: missing expected files:\n{out}")

        # 6. Offline routed node L: -> DIR L:, DIR L:SUB, DRIVE L: must say "Network error" (not "No file")!
        for cmd in ("DIR L:", "DIR L:SUB", "DRIVE L:"):
            out = send_cmd(qemu_proc, buf, cmd, b"0A}", label)
            if "Network error" not in out or "No file" in out:
                raise RuntimeError(f"{label}: `{cmd}` did not print 'Network error':\n{out}")

        # 7. Unassigned drive P: -> DIR P: must say "Invalid drive":
        out = send_cmd(qemu_proc, buf, "DIR P:", b"0A}", label)
        if "Invalid drive" not in out:
            raise RuntimeError(f"{label}: `DIR P:` did not print 'Invalid drive':\n{out}")

        # Sanity: confirm the mocks actually saw T-44 and T-45 frames over the wire!
        if master_decode.t44_seen < 2 or master_decode.t45_seen < 1:
            raise RuntimeError(f"{label}: master_decode did not receive T-44/T-45 ({master_decode.t44_seen}/{master_decode.t45_seen})")
        if master_svdisp.t44_seen < 1 or master_svdisp.t45_seen < 1:
            raise RuntimeError(f"{label}: master_svdisp did not receive T-44/T-45 ({master_svdisp.t44_seen}/{master_svdisp.t45_seen})")

        print(f"{label} Issue #21 live QEMU test PASS (T-44/45 DECODE+SVDISP fallback + offline Network error)")
    finally:
        master_decode.stop_ev.set()
        master_svdisp.stop_ev.set()
        if qemu_proc and qemu_proc.poll() is None:
            qemu_proc.kill()
            qemu_proc.wait()
        if tdfsd_proc.poll() is None:
            tdfsd_proc.terminate()
            try:
                tdfsd_proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                tdfsd_proc.kill()
        tdfsd_log.close()


def main() -> int:
    if not os.path.exists(TDFSD):
        print(f"ERROR: tdfsd binary not found at {TDFSD}", file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory(prefix="tdos_issue21_") as tmp:
        run_arch(
            tmp,
            "RV64",
            "sys/RV64SLV.GEN",
            "tdos-rv64.elf",
            "R64",
            lambda elf, qport, tport: [
                "qemu-system-riscv64",
                "-machine", "virt",
                "-m", "128",
                "-nographic",
                "-global", "virtio-mmio.force-legacy=false",
                "-kernel", elf,
                "-netdev", f"dgram,id=n0,local.type=inet,local.host=127.0.0.1,local.port={qport},remote.type=inet,remote.host=127.0.0.1,remote.port={tport}",
                "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:21:64",
            ],
        )
        run_arch(
            tmp,
            "RV32",
            "sys/RV32SLV.GEN",
            "tdos-rv32.elf",
            "R32",
            lambda elf, qport, tport: [
                "qemu-system-riscv32",
                "-machine", "virt",
                "-m", "128",
                "-nographic",
                *rv32_bios_args(),
                "-global", "virtio-mmio.force-legacy=false",
                "-kernel", elf,
                "-netdev", f"dgram,id=n0,local.type=inet,local.host=127.0.0.1,local.port={qport},remote.type=inet,remote.host=127.0.0.1,remote.port={tport}",
                "-device", "virtio-net-device,netdev=n0,mac=52:54:00:00:21:32",
            ],
        )
        run_arch(
            tmp,
            "X64",
            "sys/X64SLV.GEN",
            "tdos-x64.elf",
            "X64",
            lambda elf, qport, tport: [
                "qemu-system-x86_64",
                "-no-reboot",
                *EXTRA_X64,
                "-m", "128",
                "-nographic",
                "-kernel", elf,
                "-netdev", f"dgram,id=n0,local.type=inet,local.host=127.0.0.1,local.port={qport},remote.type=inet,remote.host=127.0.0.1,remote.port={tport}",
                "-device", "virtio-net-pci,netdev=n0,mac=52:54:00:00:21:86",
            ],
        )

    print("ALL ISSUE #21 TESTS PASSED (RV64, RV32, X64)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
