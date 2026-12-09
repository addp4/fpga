"""Run firmware/bench.asm on the board and report IPC per kernel from the PMU.

Builds BENCH.COM with nasm, types it into FreeDOS DEBUG over the debug UART
(the UART keyboard), runs it, and reads the PMU telemetry while it runs.
BENCH.COM writes "@B name" / "@E name" markers to port 402h, which come
back in the debug log in stream order with the telemetry frames; each
kernel's figures come from the frames strictly between its two markers, so
the markers' own I/O and the screen output are left out.

The board must be at the FreeDOS prompt with the PC build loaded, and no
other program may hold the port.

  python tools/pmu/bench.py              build, type into DEBUG, run, report
  python tools/pmu/bench.py --save       also write C:\\BENCH.COM to the SD card
  python tools/pmu/bench.py --no-load    only watch: run BENCH.COM yourself
  python tools/pmu/bench.py --build-only
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
import time
from pathlib import Path

import pmu_proto as P
from pmu_host import BY_NAME, NCTR, SYS_HZ, Link

ROOT = Path(__file__).resolve().parents[2]
SRC = ROOT / "firmware" / "bench.asm"
OUT = ROOT / "build" / "bench"

# one event per counter (10 counters)
EVENTS = ["cycles", "instructions", "stall_cycles", "ucode_cycles", "decode_starved",
          "pq_flushes", "icache_misses", "dcache_accesses", "storeq_full", "interrupts"]


def find_nasm() -> str:
    for p in (Path(os.environ.get("LOCALAPPDATA", "")) / "bin" / "NASM" / "nasm.exe",):
        if p.exists():
            return str(p)
    return "nasm"


def build() -> bytes:
    OUT.mkdir(parents=True, exist_ok=True)
    raw = OUT / "bench.bin"
    subprocess.run([find_nasm(), "-f", "bin", "-l", str(OUT / "bench.lst"), "-o", str(raw), str(SRC)],
                   check=True)
    body = raw.read_bytes()
    img = body + (sum(body) & 0xFFFF).to_bytes(2, "little")
    (OUT / "BENCH.COM").write_bytes(img)
    print(f"BENCH.COM: {len(img)} bytes in {OUT}")
    return img


class Marker:
    def __init__(self, text: str) -> None:
        self.text = text


class BenchLink(Link):
    """Log lines starting with '@' become Marker objects in the frame stream."""

    def __init__(self, *a, **kw) -> None:
        super().__init__(*a, **kw)
        self.line = bytearray()

    def _on_log(self, data: bytes) -> None:
        for b in data:
            if b == 0x0A:
                s = self.line.decode("latin-1").strip()
                self.line.clear()
                if s.startswith("@"):
                    self.backlog.append(Marker(s))
                elif s:
                    print(f"  log: {s}")
            elif b != 0x0D:
                self.line.append(b)

    def type_text(self, text: str, delay: float) -> None:
        for ch in text:
            self.ser.write(ch.encode("ascii"))
            self.ser.flush()
            end = time.monotonic() + delay
            while time.monotonic() < end:
                self.poll()


def type_program(link: BenchLink, img: bytes, save: bool, delay: float) -> None:
    lines = ["", "debug"]
    for off in range(0, len(img), 16):
        chunk = img[off:off + 16]
        lines.append(f"e {0x100 + off:x} " + " ".join(f"{b:02x}" for b in chunk))
    if save:
        lines += ["n c:\\bench.com", "r bx", "0", "r cx", f"{len(img):x}", "w"]
    lines += ["g"]
    n = sum(len(s) + 1 for s in lines)
    print(f"typing {len(img)} bytes into DEBUG ({n} keys, ~{n * delay:.0f} s)")
    for i, s in enumerate(lines):
        link.type_text(s + "\r", delay)
        if s == "debug":
            t = time.monotonic()
            while time.monotonic() - t < 1.5:      # let DEBUG load
                link.poll()


def program_counters(link: Link) -> None:
    link.write(P.R_TEL_PERIOD, 0)
    for n, name in enumerate(EVENTS):
        link.write(P.R_EVSEL(n), P.evsel(BY_NAME[name].num))
    link.write(P.R_GCTRL, P.GCTRL_ENABLE)


def report(results: list[tuple[str, dict[str, float]]]) -> None:
    print()
    hdr = (f"{'kernel':14s} {'instr':>12s} {'cycles':>13s} {'IPC':>6s} {'CPI':>6s}"
           f" {'stall%':>7s} {'ucode%':>7s} {'starv%':>7s} {'flush/i':>8s}"
           f" {'I$miss':>7s} {'D$acc/i':>8s} {'sqfull%':>8s} {'irqs':>5s}")
    print(hdr)
    print("-" * len(hdr))
    for name, d in results:
        cyc, ins = d["cycles"], d["instructions"]
        if not cyc or not ins:
            print(f"{name:14s}  (no data)")
            continue
        pc = lambda k: 100 * d[k] / cyc
        print(f"{name:14s} {ins:12,.0f} {cyc:13,.0f} {ins / cyc:6.3f} {cyc / ins:6.2f}"
              f" {pc('stall_cycles'):7.1f} {pc('ucode_cycles'):7.1f} {pc('decode_starved'):7.1f}"
              f" {d['pq_flushes'] / ins:8.3f} {d['icache_misses']:7,.0f}"
              f" {d['dcache_accesses'] / ins:8.3f} {pc('storeq_full'):8.1f} {d['interrupts']:5,.0f}")


def watch(link: BenchLink, period_ms: float, timeout: float) -> list[tuple[str, dict[str, float]]]:
    link.write(P.R_TEL_CTRL, (1 << NCTR) - 1)
    link.write(P.R_TEL_PERIOD, max(1, int(SYS_HZ * period_ms / 1000)))
    unwrap = P.Unwrapper()
    totals: dict[int, int] = {}
    results = []
    current = None           # kernel name between @B and @E
    first = last = None      # totals at the first / last frame inside the window
    end = time.monotonic() + timeout
    for f in link.frames():
        if time.monotonic() > end:
            print("timed out waiting for markers")
            break
        if isinstance(f, Marker):
            tag, _, arg = f.text.partition(" ")
            if tag == "@S":
                print(f"started: {arg}")
            elif tag == "@X":
                print("BENCH.COM checksum mismatch: a key was lost while typing; rerun")
                break
            elif tag == "@B":
                current, first, last = arg, None, None
                print(f"  {arg} ...", flush=True)
            elif tag == "@E" and current:
                if first and last and last is not first:
                    results.append((current, {EVENTS[i]: last[i] - first[i] for i in range(NCTR)}))
                else:
                    results.append((current, {e: 0 for e in EVENTS}))
                current = None
            elif tag == "@Z":
                break
            continue
        if not isinstance(f, P.Counters):
            continue
        unwrap.update(-1, f.tsc)
        for i, v in f.values.items():
            totals[i] = unwrap.update(i, v)
        if current is not None and len(totals) == NCTR:
            snap = dict(totals)
            if first is None:
                first = snap
            last = snap
    return results


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", default="COM3")
    ap.add_argument("--baud", type=int, default=1_000_000)
    ap.add_argument("--build-only", action="store_true")
    ap.add_argument("--no-load", action="store_true", help="don't type the program; just watch")
    ap.add_argument("--save", action="store_true", help="have DEBUG write C:\\BENCH.COM (SD write)")
    ap.add_argument("--key-delay", type=float, default=0.03, help="seconds per typed key")
    ap.add_argument("--period-ms", type=float, default=10)
    ap.add_argument("--timeout", type=float, default=300)
    args = ap.parse_args()

    img = build()
    if args.build_only:
        return 0
    link = BenchLink(args.port, args.baud)
    try:
        program_counters(link)
        if not args.no_load:
            type_program(link, img, args.save, args.key_delay)
        else:
            print("waiting for BENCH.COM to start ...")
        results = watch(link, args.period_ms, args.timeout)
        if not args.no_load:
            link.type_text("q\r", args.key_delay)      # leave DEBUG
        report(results)
    except KeyboardInterrupt:
        pass
    finally:
        link.write(P.R_TEL_PERIOD, 0)
        link.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
