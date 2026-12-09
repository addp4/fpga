"""Check tb_pmu's output with the host tool's decoder (tools/pmu/pmu_proto.py).

  python sim/check_tb_pmu.py <dir with tb_pmu_tx.hex and tb_pmu_kb.hex>
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools" / "pmu"))
import pmu_proto as P  # noqa: E402

fails = []


def check(cond: bool, what: str) -> None:
    print(("ok   " if cond else "FAIL ") + what)
    if not cond:
        fails.append(what)


def read_hex(path: Path) -> bytes:
    return bytes(int(l, 16) for l in path.read_text().split())


def main() -> int:
    d = Path(sys.argv[1])
    tx = read_hex(d / "tb_pmu_tx.hex")
    kb = read_hex(d / "tb_pmu_kb.hex")

    items = P.StreamDecoder().feed(tx)
    log = b"".join(x for k, x in items if k == "log")
    frames = [x for k, x in items if k == "frame"]
    bad = [x for k, x in items if k == "bad"]
    replies = [f for f in frames if isinstance(f, P.Reply)]
    counters = [f for f in frames if isinstance(f, P.Counters)]
    samples = [r for f in frames if isinstance(f, P.Samples) for r in f.records]
    print(f"{len(tx)} TX bytes: {len(frames)} frames ({len(counters)} counters, "
          f"{len(samples)} samples, {len(replies)} replies), {len(bad)} bad, log {log!r}")

    check(not bad, "no bad frames")
    check(log == b"HELLO\n", "log text passes through intact")
    check(kb == b"abz", f"keyboard bytes 'abz' (got {kb!r})")

    by_idx = {r.index: r.data for r in replies}
    check(by_idx.get(0x00) == (64 << 24) | (48 << 16) | (10 << 8) | 1, "config register reply")
    check(by_idx.get(0x30) == P.evsel(0), "evsel 0 reply (cycles, all modes)")

    seqs = [f.seq for f in frames]
    check(all((b - a) & 0xFF == 1 for a, b in zip(seqs, seqs[1:])), "frame sequence numbers")

    check(len(counters) >= 15, f"counter frames: {len(counters)}")
    for a, b in zip(counters, counters[1:]):
        dt = (b.tsc - a.tsc) & 0xFFFFFFFF
        dv = {i: (b.values[i] - a.values[i]) & 0xFFFFFFFF for i in a.values if i != 9}
        # a frame starts when the link is free, so dt is 2000 plus or minus
        # the time a sample frame or the log held the UART
        ok = (dt >= 1000
              and dv[0] == dt                       # cycles
              and abs(dv[2] - dt / 4) <= 1          # every 4th cycle
              and abs(dv[3] - dt / 50) <= 1         # burst starts (edge mode)
              and abs(dv[5] - dt / 5) <= 10         # burst cycles (10 of 50)
              and abs(dv[6] - dt) <= 3)             # 0,1,2 increments: mean 1
        if not ok:
            check(False, f"counter deltas seq {b.seq}: dt={dt} {dv}")
            break
    else:
        check(True, "counter deltas every frame (cycles, rate, edge, level, 2-bit increments)")
    check(all(f.mode == 1 and f.cs == 0x1234 for f in counters), "frame context (real mode, CS)")

    smp_frames = [f for f in frames if isinstance(f, P.Samples)]
    print("sample frames (seq:n):", " ".join(f"{f.seq}:{len(f.records)}" for f in smp_frames))
    print("flags of counter frames:", sorted({f.flags for f in counters}))
    check(30 <= len(samples) <= 60, f"sample count ~40+ (got {len(samples)})")
    eips = [s.eip for s in samples]
    check(all(b - a == 1000 for a, b in zip(eips, eips[1:])), "samples exactly 1000 cycles apart")
    check(all(s.counter == 9 and s.cs == 0x1234 and s.cs_base == 0x12340 and s.mode == 1
              for s in samples), "sample records (counter, CS, base, mode)")
    check(all((s.t16 - s.eip) & 0xFFFF == (samples[0].t16 - samples[0].eip) & 0xFFFF
              for s in samples), "sample timestamps track EIP")

    snap = by_idx.get(0x14)
    last = counters[-1].values[2] if counters else 0
    check(snap is not None and snap >= last, f"register snapshot of counter 2 ({snap} >= {last})")

    print("PASS" if not fails else f"FAIL ({len(fails)})")
    return 0 if not fails else 1


if __name__ == "__main__":
    sys.exit(main())
