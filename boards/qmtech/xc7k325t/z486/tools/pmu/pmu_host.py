"""PMU host tool: program counters, watch live rates, log CSV, profile.

Talks to rtl/pmu/pmu_link.sv over the debug UART (default COM3, 1 Mbaud).
Debug-log text that arrives meanwhile goes to the console (or --log-file).
Only one program can hold the port: close your terminal first.

  python tools/pmu/pmu_host.py info
  python tools/pmu/pmu_host.py set 2 mem_line_reads [--edge] [--modes real,v86]
  python tools/pmu/pmu_host.py live [--period-ms 100]
  python tools/pmu/pmu_host.py log out.csv --seconds 30 [--period-ms 10]
  python tools/pmu/pmu_host.py profile --seconds 20 [--event cycles] [--period 7500]
  python tools/pmu/pmu_host.py read 0x00 | write 0x04 5 | off

Telemetry and sampling are switched off again when the tool exits.
"""

from __future__ import annotations

import argparse
import collections
import csv
import sys
import time

import serial

import pmu_proto as P

EVENTS = P.load_events()
BY_NAME = {e.name: e for e in EVENTS.values()}
SYS_HZ = 75_000_000          # PMU clock (clk_sys) on the current build
NCTR = 10
SAMPLE_CTR = 9               # counter used by `profile`


class Link:
    def __init__(self, port: str, baud: int, log_file: str | None = None) -> None:
        self.ser = serial.Serial(port, baud, timeout=0.02)
        # drop bytes queued before we opened (e.g. the tail of a frame from a
        # previous run), which would otherwise show up as log text
        time.sleep(0.05)
        self.ser.reset_input_buffer()
        self.dec = P.StreamDecoder()
        self.backlog: collections.deque = collections.deque()
        self.bad = 0
        self.log_out = open(log_file, "ab") if log_file else None

    def close(self) -> None:
        self.ser.close()
        if self.log_out:
            self.log_out.close()

    def _on_log(self, data: bytes) -> None:
        if self.log_out:
            self.log_out.write(data)
            self.log_out.flush()
        else:
            sys.stdout.write(data.decode("latin-1"))
            sys.stdout.flush()

    def poll(self) -> None:
        data = self.ser.read(max(1, self.ser.in_waiting))
        for kind, x in self.dec.feed(data):
            if kind == "log":
                self._on_log(x)
            elif kind == "frame":
                self.backlog.append(x)
            else:
                self.bad += 1

    def frames(self):
        while True:
            while self.backlog:
                yield self.backlog.popleft()
            self.poll()

    def write(self, index: int, value: int) -> None:
        self.ser.write(P.encode_command(P.OP_WRITE, index, value))
        self.ser.flush()

    def read(self, index: int, timeout: float = 1.0) -> int:
        self.ser.write(P.encode_command(P.OP_READ, index))
        self.ser.flush()
        end = time.monotonic() + timeout
        kept = []
        while time.monotonic() < end:
            self.poll()
            while self.backlog:
                f = self.backlog.popleft()
                if isinstance(f, P.Reply) and f.index == index:
                    self.backlog.extendleft(reversed(kept))
                    return f.data
                kept.append(f)
        self.backlog.extendleft(reversed(kept))
        raise TimeoutError(f"no reply for register {index:#04x} (is the PMU build loaded?)")


def parse_int(s: str) -> int:
    return int(s, 0)


def event_num(s: str) -> int:
    if s in BY_NAME:
        return BY_NAME[s].num
    try:
        return int(s, 0)
    except ValueError:
        sys.exit(f"unknown event {s!r}; names: {', '.join(sorted(BY_NAME))}")


def event_name(n: int) -> str:
    return EVENTS[n].name if n in EVENTS else f"event{n}"


def modes_mask(s: str | None) -> int:
    if not s:
        return P.MODE_ALL
    m = 0
    for name in s.split(","):
        if name not in P.MODE_NAMES:
            sys.exit(f"unknown mode {name!r}; use {', '.join(P.MODE_NAMES)}")
        m |= 1 << P.MODE_NAMES.index(name)
    return m


def read_setup(link: Link) -> dict[int, int]:
    return {n: link.read(P.R_EVSEL(n)) for n in range(NCTR)}


def describe_evsel(v: int) -> str:
    if not v & (1 << 8):
        return "off"
    parts = [event_name(v & 0xFF)]
    if v & (1 << 9): parts.append("edge")
    if v & (1 << 10): parts.append("inv")
    if (v >> 11) & 7: parts.append(f"thresh>={(v >> 11) & 7}")
    m = (v >> 14) & 0x1F
    if m != P.MODE_ALL:
        parts.append("modes=" + ",".join(n for i, n in enumerate(P.MODE_NAMES) if m >> i & 1))
    if v & (1 << 19): parts.append("sample")
    if v & (1 << 20): parts.append("irq")
    return " ".join(parts)


def labels(setup: dict[int, int]) -> dict[int, str]:
    return {n: (describe_evsel(v) if v & (1 << 8) else "off") for n, v in setup.items()}


# ---------------------------------------------------------------- commands

def cmd_info(link: Link, args) -> None:
    cfg = link.read(P.R_CONFIG)
    print(f"PMU version {cfg & 0xFF}: {(cfg >> 8) & 0xFF} counters x {(cfg >> 16) & 0xFF} bits, "
          f"{cfg >> 24} event slots")
    g = link.read(P.R_GCTRL)
    print(f"enable={g & 1} freeze={(g >> 1) & 1}  telemetry period={link.read(P.R_TEL_PERIOD)} cycles")
    link.write(P.R_GCTRL, (g & 3) | P.GCTRL_SNAPSHOT)
    for n, v in read_setup(link).items():
        lo, hi = link.read(P.R_CTR_LO(n)), link.read(P.R_CTR_HI(n))
        print(f"  {n}: {describe_evsel(v):40s} {hi << 32 | lo:>16,d}")
    tsc = link.read(P.R_TSC_HI) << 32 | link.read(P.R_TSC_LO)
    print(f"TSC {tsc:,d} ({tsc / SYS_HZ:.1f} s at {SYS_HZ / 1e6:.0f} MHz)")
    impl = [e.name for e in EVENTS.values() if e.impl]
    print("events driven by this build:", ", ".join(impl))


def cmd_set(link: Link, args) -> None:
    v = P.evsel(event_num(args.event), en=not args.off, edge=args.edge, inv=args.inv,
                thresh=args.thresh, modes=modes_mask(args.modes))
    link.write(P.R_EVSEL(args.counter), v)
    print(f"counter {args.counter}: {describe_evsel(link.read(P.R_EVSEL(args.counter)))}")


def cmd_read(link: Link, args) -> None:
    v = link.read(args.index)
    print(f"{args.index:#04x} = {v:#010x} ({v})")


def cmd_write(link: Link, args) -> None:
    link.write(args.index, args.value)


def cmd_off(link: Link, args) -> None:
    link.write(P.R_TEL_PERIOD, 0)
    link.write(P.R_TEL_CTRL, 0x3FF)


def start_telemetry(link: Link, period_ms: float, samples: bool = False) -> None:
    link.write(P.R_TEL_CTRL, (1 << NCTR) - 1 | (samples << 16))
    link.write(P.R_TEL_PERIOD, max(1, int(SYS_HZ * period_ms / 1000)))


def derived(names: dict[int, str], rate: dict[int, float]) -> list[str]:
    by = {}
    for n, lab in names.items():
        by.setdefault(lab, n)
    out = []
    cyc = rate.get(by.get("cycles", -1))
    req, wr, occ = (rate.get(by.get(k, -1)) for k in
                    ("mem_requests", "mem_writes", "mem_reads_outstanding"))
    if req is not None and wr is not None and occ is not None and req - wr > 0:
        out.append(f"avg CPU read latency {occ / (req - wr):.1f} cycles")
    wait = rate.get(by.get("mem_wait_cycles", -1))
    if cyc and wait is not None:
        out.append(f"memory-wait share {100 * wait / cyc:.1f}%")
    line = rate.get(by.get("mem_line_reads", -1))
    if line is not None:
        out.append(f"line fills {line * 16 / 1e6:.1f} MB/s")
    # CPU events (phase 1)
    get = lambda k: rate.get(by.get(k, -1))
    ins = get("instructions")
    if cyc and ins:
        out.append(f"IPC {ins / cyc:.3f}  (CPI {cyc / ins:.2f})")
    for acc, miss, lab in (("icache_accesses", "icache_misses", "I-cache"),
                           ("dcache_accesses", "dcache_misses", "D-cache")):
        a, m = get(acc), get(miss)
        if a and m is not None:
            out.append(f"{lab} miss rate {100 * m / a:.2f}%")
    if cyc:
        shares = [(k, get(k)) for k in ("stall_cycles", "ucode_cycles", "halted_cycles",
                                        "decode_starved", "walk_cycles", "x87_wait_cycles")]
        txt = ", ".join(f"{k} {100 * v / cyc:.1f}%" for k, v in shares if v is not None)
        if txt:
            out.append("cycle shares: " + txt)
    return out


def cmd_live(link: Link, args) -> None:
    names = labels(read_setup(link))
    start_telemetry(link, args.period_ms)
    unwrap = P.Unwrapper()
    window = collections.deque()       # (tsc_total, {ctr: total})
    last_print = 0.0
    for f in link.frames():
        if not isinstance(f, P.Counters):
            continue
        t = unwrap.update(-1, f.tsc)
        totals = {i: unwrap.update(i, v) for i, v in f.values.items()}
        window.append((t, totals))
        while window and t - window[0][0] > SYS_HZ:      # one-second window
            window.popleft()
        now = time.monotonic()
        if now - last_print < 1.0 or len(window) < 2:
            continue
        last_print = now
        (t0, a), (t1, b) = window[0], window[-1]
        secs = (t1 - t0) / SYS_HZ
        rate = {i: (b[i] - a[i]) / secs for i in b}
        print(f"\n--- {t1 / SYS_HZ:9.2f} s  mode={P.mode_name(f.mode)} CS:EIP={f.cs:04x}:{f.eip:08x}"
              f"{'  FROZEN' if f.frozen else ''}{'  (ticks missed)' if f.tick_missed else ''}")
        for i in sorted(rate):
            if names.get(i, "off") != "off":
                print(f"  {i}: {names[i]:34s} {rate[i]:>14,.0f}/s  {rate[i] / SYS_HZ:8.4f}/cycle")
        for d in derived(names, rate):
            print("  " + d)
        if link.bad:
            print(f"  ({link.bad} damaged frames so far)")
        if args.seconds and now - args._start > args.seconds:
            return


def cmd_log(link: Link, args) -> None:
    names = labels(read_setup(link))
    start_telemetry(link, args.period_ms)
    unwrap = P.Unwrapper()
    end = time.monotonic() + args.seconds
    rows = 0
    with open(args.out, "w", newline="") as fh:
        w = csv.writer(fh)
        cols = [i for i in range(NCTR) if names[i] != "off"]
        w.writerow(["seq", "tsc", "flags", "mode", "cs", "eip"] + [f"{i}:{names[i]}" for i in cols])
        for f in link.frames():
            if time.monotonic() > end:
                break
            if not isinstance(f, P.Counters):
                continue
            t = unwrap.update(-1, f.tsc)
            vals = [unwrap.update(i, f.values[i]) if i in f.values else "" for i in cols]
            w.writerow([f.seq, t, f.flags, P.mode_name(f.mode), f"{f.cs:04x}", f"{f.eip:08x}"] + vals)
            rows += 1
    print(f"{rows} rows in {args.out}" + (f", {link.bad} damaged frames" if link.bad else ""))


def cmd_profile(link: Link, args) -> None:
    ev = event_num(args.event)
    link.write(P.R_EVSEL(SAMPLE_CTR), P.evsel(ev, modes=modes_mask(args.modes), sample=True))
    link.write(P.R_PERIOD(SAMPLE_CTR), args.period)
    # counters only every 100 ms, so samples get most of the UART
    start_telemetry(link, 100, samples=True)
    hits: collections.Counter = collections.Counter()
    by_mode: collections.Counter = collections.Counter()
    n = lost_frames = 0
    out = open(args.out, "w", newline="") if args.out else None
    w = csv.writer(out) if out else None
    if w:
        w.writerow(["mode", "cs", "eip", "linear", "t16"])
    end = time.monotonic() + args.seconds
    for f in link.frames():
        if time.monotonic() > end:
            break
        if isinstance(f, P.Counters) and f.samples_lost:
            lost_frames += 1
        if not isinstance(f, P.Samples):
            continue
        for s in f.records:
            n += 1
            by_mode[P.mode_name(s.mode)] += 1
            hits[s.linear >> args.bucket_bits << args.bucket_bits] += 1
            if w:
                w.writerow([P.mode_name(s.mode), f"{s.cs:04x}", f"{s.eip:08x}",
                            f"{s.linear:08x}", s.t16])
    link.write(P.R_EVSEL(SAMPLE_CTR), P.evsel(0, en=False))
    link.write(P.R_PERIOD(SAMPLE_CTR), 0)
    if out:
        out.close()
    print(f"{n} samples of {event_name(ev)} every {args.period:,d}"
          + (f"; samples were dropped in {lost_frames} intervals (raise --period)" if lost_frames else ""))
    if not n:
        return
    print("by mode: " + ", ".join(f"{m} {100 * c / n:.1f}%" for m, c in by_mode.most_common()))
    size = 1 << args.bucket_bits
    print(f"top {args.top} {size}-byte blocks (linear address = CS base + EIP):")
    for addr, c in hits.most_common(args.top):
        print(f"  {addr:08x}-{addr + size - 1:08x}  {100 * c / n:5.1f}%  {c}")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", default="COM3")
    ap.add_argument("--baud", type=int, default=1_000_000)
    ap.add_argument("--log-file", help="write debug-log text here instead of the console")
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("info", help="counters, their events and values")
    p = sub.add_parser("set", help="program a counter")
    p.add_argument("counter", type=int)
    p.add_argument("event", help="event name or number")
    p.add_argument("--edge", action="store_true")
    p.add_argument("--inv", action="store_true")
    p.add_argument("--thresh", type=int, default=0)
    p.add_argument("--modes", help="comma list of real,v86,cpl0,cpl12,cpl3 (default all)")
    p.add_argument("--off", action="store_true", help="disable the counter")
    p = sub.add_parser("read", help="read a register")
    p.add_argument("index", type=parse_int)
    p = sub.add_parser("write", help="write a register")
    p.add_argument("index", type=parse_int)
    p.add_argument("value", type=parse_int)
    sub.add_parser("off", help="stop telemetry")
    p = sub.add_parser("live", help="rates once a second")
    p.add_argument("--period-ms", type=float, default=100)
    p.add_argument("--seconds", type=float, default=0, help="stop after this long (0 = until Ctrl-C)")
    p = sub.add_parser("log", help="CSV of counter totals per frame")
    p.add_argument("out")
    p.add_argument("--seconds", type=float, default=10)
    p.add_argument("--period-ms", type=float, default=10)
    p = sub.add_parser("profile", help="hardware EIP sampling")
    p.add_argument("--seconds", type=float, default=10)
    p.add_argument("--event", default="cycles")
    p.add_argument("--period", type=int, default=75_000, help="events per sample (default 1 ms of cycles)")
    p.add_argument("--modes")
    p.add_argument("--top", type=int, default=25)
    p.add_argument("--bucket-bits", type=int, default=6, help="block size as a power of two (default 64 bytes)")
    p.add_argument("--out", help="also write every sample to this CSV")
    args = ap.parse_args()
    args._start = time.monotonic()

    link = Link(args.port, args.baud, args.log_file)
    try:
        {"info": cmd_info, "set": cmd_set, "read": cmd_read, "write": cmd_write, "off": cmd_off,
         "live": cmd_live, "log": cmd_log, "profile": cmd_profile}[args.cmd](link, args)
    except KeyboardInterrupt:
        pass
    except TimeoutError as e:
        print(e, file=sys.stderr)
        return 1
    finally:
        if args.cmd in ("live", "log", "profile"):
            try:
                cmd_off(link, args)
            except serial.SerialException:
                pass
        link.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
