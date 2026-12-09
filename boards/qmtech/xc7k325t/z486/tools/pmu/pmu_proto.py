"""PMU link protocol: frame decoding, commands, register map, event table.

Wire format (rtl/pmu/pmu_link.sv, docs/pmu.md): frames are
0x00 <escaped payload + crc8> 0x00, with 0x00 -> DB DC and DB -> DB DD.
Bytes outside frames are the plain-text debug log.
"""

from __future__ import annotations

import tomllib
from dataclasses import dataclass, field
from pathlib import Path

CH_COUNTERS = 0x10
CH_SAMPLES = 0x11
CH_REPLY = 0x12
CH_COMMAND = 0x20
CHANNELS = (CH_COUNTERS, CH_SAMPLES, CH_REPLY)

OP_WRITE = 1
OP_READ = 2

# register indices (rtl/pmu/pmu_core.sv)
R_CONFIG = 0x00
R_OVF = 0x01
R_TEL_PERIOD = 0x02
R_TEL_CTRL = 0x03
R_GCTRL = 0x04
R_TSC_LO = 0x05
R_TSC_HI = 0x06
R_SAMPLES = 0x07


def R_CTR_LO(n: int) -> int: return 0x10 + 2 * n
def R_CTR_HI(n: int) -> int: return 0x11 + 2 * n
def R_EVSEL(n: int) -> int: return 0x30 + n
def R_PERIOD(n: int) -> int: return 0x40 + n


GCTRL_ENABLE = 1 << 0
GCTRL_FREEZE = 1 << 1
GCTRL_CLEAR = 1 << 2
GCTRL_SNAPSHOT = 1 << 3

MODE_NAMES = ("real", "v86", "cpl0", "cpl12", "cpl3")
MODE_ALL = 0x1F


def evsel(event: int, *, en: bool = True, edge: bool = False, inv: bool = False,
          thresh: int = 0, modes: int = MODE_ALL, sample: bool = False,
          irq: bool = False) -> int:
    return ((event & 0xFF) | (en << 8) | (edge << 9) | (inv << 10)
            | ((thresh & 7) << 11) | ((modes & 0x1F) << 14) | (sample << 19) | (irq << 20))


def crc8(data: bytes) -> int:
    c = 0
    for b in data:
        c ^= b
        for _ in range(8):
            c = ((c << 1) ^ 0x07) & 0xFF if c & 0x80 else (c << 1) & 0xFF
    return c


def escape(data: bytes) -> bytes:
    out = bytearray()
    for b in data:
        if b == 0x00:
            out += b"\xdb\xdc"
        elif b == 0xDB:
            out += b"\xdb\xdd"
        else:
            out.append(b)
    return bytes(out)


def unescape(data: bytes) -> bytes | None:
    out = bytearray()
    it = iter(data)
    for b in it:
        if b == 0xDB:
            n = next(it, None)
            if n == 0xDC:
                out.append(0x00)
            elif n == 0xDD:
                out.append(0xDB)
            else:
                return None
        else:
            out.append(b)
    return bytes(out)


def encode_command(op: int, index: int, data: int = 0) -> bytes:
    body = bytes([CH_COMMAND, op, index]) + (data & 0xFFFFFFFF).to_bytes(4, "little")
    return b"\x00" + escape(body + bytes([crc8(body)])) + b"\x00"


@dataclass
class Reply:
    seq: int
    index: int
    data: int


@dataclass
class Counters:
    seq: int
    flags: int
    mask: int
    tsc: int                       # low 32 bits
    values: dict[int, int]         # counter -> low 32 bits
    mode: int
    cs: int
    eip: int

    @property
    def frozen(self) -> bool: return bool(self.flags & 1)
    @property
    def overflow(self) -> bool: return bool(self.flags & 2)
    @property
    def samples_lost(self) -> bool: return bool(self.flags & 4)
    @property
    def tick_missed(self) -> bool: return bool(self.flags & 8)


@dataclass
class Sample:
    counter: int
    mode: int
    cs: int
    eip: int
    cs_base: int
    t16: int

    @property
    def linear(self) -> int:
        return (self.cs_base + self.eip) & 0xFFFFFFFF


@dataclass
class Samples:
    seq: int
    records: list[Sample] = field(default_factory=list)


def mode_name(mode: int) -> str:
    for i, n in enumerate(MODE_NAMES):
        if mode == 1 << i:
            return n
    return f"?{mode:02x}"


def parse_frame(raw: bytes):
    """Decode one unescaped frame (payload + crc). Returns a frame object or None."""
    if len(raw) < 3 or crc8(raw[:-1]) != raw[-1]:
        return None
    p = raw[:-1]
    ch, seq = p[0], p[1]
    try:
        if ch == CH_REPLY and len(p) == 7:
            return Reply(seq, p[2], int.from_bytes(p[3:7], "little"))
        if ch == CH_COUNTERS:
            flags = p[2]
            mask = int.from_bytes(p[3:5], "little")
            tsc = int.from_bytes(p[5:9], "little")
            pos = 9
            values = {}
            for i in range(16):
                if mask >> i & 1:
                    values[i] = int.from_bytes(p[pos:pos + 4], "little")
                    pos += 4
            if len(p) != pos + 7:
                return None
            mode = p[pos]
            cs = int.from_bytes(p[pos + 1:pos + 3], "little")
            eip = int.from_bytes(p[pos + 3:pos + 7], "little")
            return Counters(seq, flags, mask, tsc, values, mode, cs, eip)
        if ch == CH_SAMPLES:
            n = p[2]
            if len(p) != 3 + 14 * n:
                return None
            recs = []
            for k in range(n):
                r = p[3 + 14 * k:3 + 14 * (k + 1)]
                recs.append(Sample(r[0] & 0x0F, r[1], int.from_bytes(r[2:4], "little"),
                                   int.from_bytes(r[4:8], "little"),
                                   int.from_bytes(r[8:12], "little"),
                                   int.from_bytes(r[12:14], "little")))
            return Samples(seq, recs)
    except IndexError:
        return None
    return None


class StreamDecoder:
    """Split the UART byte stream into log text and frames.

    feed() returns a list of ("log", bytes), ("frame", obj) or ("bad", bytes).
    A 0x00 followed by a byte that isn't a channel number is not a frame (for
    example the 0x00 the FPGA sends while it configures): those bytes are
    returned as log text.
    """

    MAX_FRAME = 600

    def __init__(self) -> None:
        self.inside = False
        self.buf = bytearray()
        self.text = bytearray()

    def _flush_text(self, out: list) -> None:
        if self.text:
            out.append(("log", bytes(self.text)))
            self.text.clear()

    def feed(self, data: bytes) -> list:
        out: list = []
        for b in data:
            if not self.inside:
                if b == 0x00:
                    self._flush_text(out)
                    self.inside = True
                    self.buf.clear()
                else:
                    self.text.append(b)
                continue
            if b == 0x00:
                if not self.buf:
                    continue                      # repeated opening delimiter
                raw = unescape(bytes(self.buf))
                frame = parse_frame(raw) if raw is not None else None
                out.append(("frame", frame) if frame is not None else ("bad", bytes(self.buf)))
                self.inside = False
                self.buf.clear()
                continue
            self.buf.append(b)
            if (len(self.buf) == 1 and b not in CHANNELS) or len(self.buf) > self.MAX_FRAME:
                self.text += self.buf             # not a frame after all
                self.buf.clear()
                self.inside = False
        self._flush_text(out)
        return out


class Unwrapper:
    """Extend 32-bit counter values from successive frames to running totals."""

    def __init__(self) -> None:
        self.last: dict[int, int] = {}
        self.total: dict[int, int] = {}

    def update(self, key: int, value32: int) -> int:
        if key in self.last:
            self.total[key] += (value32 - self.last[key]) & 0xFFFFFFFF
        else:
            self.total[key] = value32
        self.last[key] = value32
        return self.total[key]


@dataclass
class Event:
    num: int
    name: str
    kind: str
    where: str
    impl: bool
    desc: str


def load_events(path: Path | None = None) -> dict[int, Event]:
    path = path or Path(__file__).with_name("events.toml")
    with open(path, "rb") as f:
        t = tomllib.load(f)
    return {e["num"]: Event(e["num"], e["name"], e["kind"], e["where"],
                            bool(e.get("impl", False)), e["desc"]) for e in t["event"]}
