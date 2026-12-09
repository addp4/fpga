# PMU and live telemetry: design

Status: phase 0 built and working on the core board (2026-12-08); later phases are design. This replaces the sketch in
`platforms.md` ("PMU workstream").

## Goals

1. Measure z486 as it is now: where cycles go in FreeDOS, DOOM, Dhrystone,
   CoreMark. That tells us what the out-of-order, clock and SMP work should
   fix first.
2. Let unmodified programs be profiled. A DOS game can't be rebuilt to call
   a profiler, so sampling must happen in hardware, invisible to software.
3. Live view. Counters and samples stream to a host while the PC runs; no
   stop, dump and reboot.
4. Reusable on other cores (a future OOO z486, SMP, other projects). Only a
   thin adapter knows the core; the counter block, transports and host tool
   don't.
5. Small: about 1.5K LUTs, so it fits on small FPGAs next to the CPU.

Not goals: architectural compatibility with any real x86 PMU (a 486 has no
MSRs or RDPMC), or cycle-exact trace (that's the debugger's retire-trace
ring, a separate block that can share the transport).

## Block diagram

```
 z486 CPU ──pmu_events──┐                    ┌── pmu_iobus ──── x86 IN/OUT (IO_BASE, 8 ports)
 (branch: event port)   │                    │
 system.sv ─cpu_eip/cs/pe/vm─┤  pmu_core     ├── pmu_link ─ framed bytes ── UART / RP2040 link
 pc_top: ext_mem0/1, MIG ────┤  (counters,   │                                   └─ host: pmu_host.py
                        └──► filters,       └── sample FIFO (EIP samples on overflow)
                              shadows)
```

Files (all in this repo's `rtl/pmu/` except the CPU adapter):

| Module | Knows about | Purpose |
|---|---|---|
| `z486_pmu_events` (CPU branch) | z486 internals | Packs internal signals into the `pmu_events` port |
| `pmu_board_events` | pc_top, system.sv ports | Memory-bus events, mode bits, EIP |
| `pmu_core` | nothing core-specific | Event select, filters, counters, shadows, overflow |
| `pmu_iobus` | 8-bit PC I/O bus | x86 register access |
| `pmu_link` | byte stream (valid/ready) | Telemetry and sample frames out, command frames in, sharing the UART with the log and keyboard |
| `pmu_pkg` (generated) | event table | Event numbers and widths |
| `tools/pmu/` | event table | `pmu_proto.py` (protocol), `pmu_host.py` (viewer, CSV logger, profiler); later DOS `PMU.COM` |

The event table (`tools/pmu/events.toml`, read with Python's built-in
`tomllib`) is the single source: `tools/pmu/gen_pkg.py` generates
`rtl/pmu/pmu_pkg.sv` from it, and the host tool reads it directly, so RTL
and tools can't disagree. `sim/run_tb_pmu.sh` fails if the package is stale.

## Event interface

The adapter presents a flat vector of events, each a small unsigned
increment per cycle:

```systemverilog
// pmu_pkg (generated)
localparam int PMU_NEV      = 64;   // event slots
localparam int PMU_INC_BITS = 2;    // per-cycle increment 0..3 (room for superscalar)
typedef logic [PMU_INC_BITS-1:0] pmu_inc_t;
// pmu_events[i] = how many times event i happened this cycle
```

Plus a context word, used by filters and samples, not counted:
`{cpl[1:0], pe, vm, cs[15:0], eip[31:0]}`.

Events are registered once in the adapter and once in `pmu_core`, so their
logic never sits on the CPU's critical paths. Two cycles' latency doesn't
matter for counting.

Rules for adapters:

- One-bit events are level ("cycles in which X") or pulse ("times X
  happened"). Edge mode in the counter turns a level into a count of
  episodes, e.g. "number of D-cache fills" from "cycles a fill is
  outstanding".
- Latency is measured as occupancy: count "cycles with a read outstanding"
  and "reads issued". Average latency is the quotient (Little's law), with
  no per-request timers.
- An event that doesn't exist on a core reads as zero; its number stays
  reserved.

## Event list (z486)

Signal names are from the CPU source at z486_MiSTer `c1b99f3`. "Board"
events need no CPU change; "CPU" events come from the event port on our
fork (as built in phase 1: `perf_ev` on `z486.sv`, `cpu_perf_ev` on
`system.sv`, 2 bits per event, registered once in the CPU).

| # | Event | Kind | Source | Where |
|---|---|---|---|---|
| 0 | Cycles (CPU clock enabled) | level | constant 1, gated by the clock enable | board |
| 1 | Instructions issued | pulse | `i_issue` (cosim's issue count; it already includes `!stall`) | CPU |
| 2 | Stall cycles | level | `stall` | CPU |
| 3 | Microcode cycles | level | `uc_active && !recipe_state.hardwired` (a microcode routine, not a hardwired recipe) | CPU |
| 4 | Halted cycles (HLT) | level | `halted` | CPU |
| 5 | Prefetch-queue flushes (taken jumps, calls, returns, far transfers) | pulse | `q_flush` | CPU |
| 6 | Decode starved (nothing to issue, not halted, no stall) | level | `!pb_valid && !uc_active && !halted` | CPU |
| 7 | Throttle parked | level | `throttle_parked_r` | CPU |
| 8 | I-cache accesses | pulse | `icache_req_valid && icache_req_accepted` | CPU |
| 9 | I-cache misses (fill started) | pulse | `l1_icache` enters `S_FILL` (includes uncached fetches) | CPU |
| 10 | D-cache accesses | pulse, up to 3 | demand `dcache_req_valid && dcache_req_accepted` (not I/O, INTA or x87), plus `fast_store_valid && fast_store_accepted`, plus reads that start on the VIPT probe path (`vipt_issue_load`, the RMW read probe, `ucrd_take`; added 2026-12-09, before that loads read 0). A probe read that misses and falls back to the paging path counts twice | CPU |
| 11 | D-cache misses (fill started) | pulse | `l1_cache` enters `S_FILL` (includes uncached reads) | CPU |
| 12 | Store queue full cycles | level | `l1_cache.storeq_full` | CPU |
| 13 | TLB misses (page walks) | pulse | `paging_unit.walk_request` (a one-cycle pulse) | CPU |
| 14 | Prefetch page walks | pulse | `walk_request` while in `PG_PF_WALKING` | CPU |
| 15 | Page-walk cycles | level | paging FSM in `PG_WALKING`, `PG_CROSS_WALK2` or `PG_PF_WALKING` | CPU |
| 16 | Interrupts taken | pulse | `interrupt_entry` rising (INTR, NMI, single-step and debug traps) | CPU |
| 17 | x87 instructions | pulse | `i_issue` with an ESC opcode (D8-DF) | CPU |
| 18 | x87 busy wait cycles | level | `stall_x87_direct` | CPU |
| 19 | Hardware-detected faults | pulse | `any_fault` rising: segment/protection #GP, #PF, divide overflow. Faults raised inside microcode (V86 IOPL #GP and others) are missed: z486 has no signal for them short of watching for jumps to the handler routines; deferred (2026-12-08). Cosim prints the reference's fault count beside it | CPU |
| 32 | CPU memory requests | pulse | `ext_mem0_valid && ext_mem0_ready` | board |
| 33 | CPU line reads (cache fills) | pulse | same, `ext_mem0_line_read` | board |
| 34 | CPU memory writes | pulse | same, `ext_mem0_write` | board |
| 35 | CPU memory wait cycles | level | `ext_mem0_valid && !ext_mem0_ready` | board |
| 36 | CPU reads outstanding (occupancy) | level | request accepted until `resp_valid` | board |
| 37 | DMA requests (IDE, floppy, SB) | pulse | `ext_mem1_valid && ext_mem1_ready` | board |
| 38 | DDR3 app commands | pulse | MIG `app_en && app_rdy` | board |
| 39 | DDR3 reads outstanding | level | MIG read occupancy | board |
| 40 | VGA framebuffer reads | pulse | `ddram_rd` (VGA side) | board |
| 41 | I/O port accesses | pulse | system.sv I/O bus (needs a port tap) | board |

Derived metrics the host tool prints: IPC, CPI stack (stall / microcode /
starved / memory wait shares), miss rates, average memory latency,
DDR bandwidth.

## Counter block (`pmu_core`)

Parameters: `NEV` (64), `NPROG` (8), `WIDTH` (48), `NCORES` (1).

- 2 fixed counters (cycles, instructions) and 8 programmable ones, all 48
  bits: 22 days at 150 MHz before wrapping.
- Per programmable counter, an event-select register:

| Bits | Field | Meaning |
|---|---|---|
| 7:0 | event | event number |
| 8 | en | count |
| 9 | edge | count 0→1 transitions of a level event |
| 10 | inv | count cycles where the event is 0 |
| 13:11 | thresh | if nonzero, count cycles where increment ≥ thresh |
| 18:14 | mode mask | count only in: real, V86, CPL0, CPL1-2, CPL3 |
| 19 | ovf_sample | on overflow, capture a sample record |
| 20 | ovf_irq | on overflow, raise the PMU interrupt |
| 23:21 | reserved | |
| 27:24 | core | SMP: core number, or 15 = sum of all cores |

- Global control: enable, freeze, clear all, snapshot all. Freeze also
  follows the debugger's clock freeze, so counters stop exactly when the
  CPU does.
- Snapshot copies every counter into a shadow bank in one cycle, so a
  reader (x86 or telemetry) sees all counters from the same instant.
  Telemetry and x86 reads each have their own snapshot, so they never
  disturb each other.
- Mode filter: CPL comes from `cpu_cs[1:0]` in protected mode (z486 keeps
  CPL there, see the cosim notes in `CLAUDE.md`), real mode from `!cpu_pe`,
  V86 from `cpu_vm`.

Timing: a 48-bit adder is 12 CARRY4s, a few nanoseconds, so phase 0 uses a
plain full-width add at 75 MHz. If it ever limits the clock (150 MHz and
above), split each counter into a 16-bit low part and a 32-bit high part
with the carry registered between them, and let the snapshot account for
the pending carry. Event select is a 64:1 mux of 2-bit values, registered.

As built: every counter is programmable (counter 0 defaults to cycles,
counter 1 to instructions). "Clear all" restarts a sampling counter's
period instead of zeroing it.

Cost estimate (7-series): counters and adders ~500 LUT / 480 FF, shadows
480 FF ×2, select muxes ~350 LUT, filters and control ~150 LUT, I/O adapter
~100 LUT, telemetry ~300 LUT, sample FIFO 1 BRAM18. About 1.4K LUTs, 1.8K
FFs, 1 BRAM: under 1% of the K325T, a few percent of an Artix-7 35T.
These figures are for `STORAGE = "FABRIC"`; see "Alternatives considered:
counter storage" for the RAM and DSP options.

Measured (phase 0 build, 2026-12-08): `pmu_core` 1.5K LUTs, 2.3K FFs,
1.5 BRAM36 (the 512 × 112-bit sample FIFO); `pmu_link` 1.35K LUTs, 0.4K
FFs; 2.9K LUTs in all, 1.4% of the K325T. The core is on estimate; the link
is about four times it, most likely its 112-bit frame shift register with
eight load sources. Sending records and counters through a byte-select mux
instead should bring it near the estimate, which matters on small parts.

## Hardware sampling (profiling unmodified programs)

A counter is preloaded with `-period` and set to `ovf_sample`. On overflow
the PMU captures a sample record into the FIFO and reloads the counter. No
interrupt reaches the CPU, so it works for any program, with interrupts
off, in any mode, including BIOS code.

Sample record (14 bytes): counter number, mode bits, CS, EIP, CS base
(`cpu_cs_base`, so the host can form linear addresses without reading
descriptor tables), and a 16-bit cycle timestamp. If two sampling counters
overflow in the same cycle, the lower-numbered one is recorded and the
other counts as lost.

Examples:

- Every 10 000 cycles → time profile (where the time goes).
- Every 100 D-cache misses → which code misses.
- Every TLB miss → page-walk hot spots.

Skid: `cpu_eip` is the instruction at or just after the event, typically
one to a few instructions late. Good enough for function-level profiles;
the debugger's retire trace is for exact attribution.

The host turns linear addresses into names when a map file exists (OpenWatcom
or NASM `.map` for our own programs, DOS4GW/DOOM symbols if available),
otherwise it shows a histogram by 64-byte block and segment.

`ovf_irq` is the optional software path, for an OS-level profiler (Linux
`perf` later). It raises an ISA IRQ, parameter `IRQ`, default 11. IRQ 11
is the only line system.sv leaves unconnected; it uses 0-10 and 12-15.
A control bit (GCTRL bit 4) switches it to NMI instead.

Background: Linux on a 486 had no PMU and no local APIC, so it never had
NMI-based sampling. The old kernel profiler (`profile=` boot option,
`readprofile`) sampled EIP in the PIT's IRQ0 tick. Today's `perf` on a CPU
without a PMU uses hrtimer software events, which go through the same kind
of maskable interrupt. Time spent with interrupts disabled is charged to
the point where they are re-enabled. A maskable IRQ is therefore what a
486 Linux expects, and a perf driver can claim it with `request_irq`. NMI
removes the interrupts-off blind spot, but DOS memory managers hook NMI
(INT 2), and on Linux it needs a registered NMI handler, so it stays
optional. Hardware sampling into the FIFO has no blind spot and needs no
CPU interrupt, so the IRQ path only has to be good enough for `perf`.

## x86 access (`pmu_iobus`)

System.sv's I/O bus is 8 bits wide; 32-bit `IN`/`OUT` arrive as byte
accesses. The PMU takes 8 ports at parameter `IO_BASE` (8-aligned). The
default is 8890h, next to the speed-control block at 8888h-888Fh. Whether
anything probes that range isn't known yet. A wrong guess costs only a
rebuild, and software finds the base by probing for the ID bytes (or from a
command-line option to `PMU.COM`).

| Port | R/W | Function |
|---|---|---|
| base+0 | R/W | INDEX: register number |
| base+1 | R/W | GCTRL: bit0 enable, bit1 freeze, bit2 clear all (self-clearing), bit3 snapshot, bit4 overflow interrupt is NMI, bit7 overflow pending (write 1 to clear) |
| base+2 | R | ID: 'P' (50h) |
| base+3 | R | version |
| base+4 to base+7 | R/W | DATA: 32-bit view of the indexed register, byte 0 at base+4 |

Indexed registers:

| Index | Register |
|---|---|
| 00h | config: number of counters, width, number of events, cores |
| 01h | overflow status, one bit per counter |
| 02h | telemetry period in cycles (0 = off) |
| 03h | telemetry control: which counters are in a frame, sampling on/off |
| 10h + 2n | counter n bits 31:0 (n = 0 cycles, 1 instructions, 2-9 programmable) |
| 11h + 2n | counter n bits 47:32 |
| 30h + n | event select for counter n (n = 2-9) |
| 40h + n | reload value for counter n bits 31:0 (sampling period) |

Reads come from the x86 shadow bank: set GCTRL.snapshot, then read any
counters without tearing. Writing a counter writes the live counter.

Software:

- `PMU.COM` (NASM, tiny): `PMU RUN prog args` programs events, runs the
  program, and prints counts and derived metrics. `PMU SET`, `PMU READ`,
  `PMU CLEAR` for scripts.
- A header plus `.asm` library for bare-metal tests and OpenWatcom C
  (Dhrystone, CoreMark, memory latency/bandwidth sweeps).

## Telemetry and host link (`pmu_link`)

Every telemetry period the link takes a snapshot and sends a counters
frame. Sample records go out in their own frames, up to 8 records each, so
a sample frame holds the UART for at most about 1.2 ms at 1 Mbaud. A
counters frame starts when the UART is free, so the interval between frames
varies a little; each frame carries its own TSC, so rates stay exact.

Framing: `0x00`, the payload and a crc8 (polynomial 07h), `0x00`. Inside,
`0x00` is sent as `DB DC` and `DB` as `DB DD` (SLIP-style escaping). Every
frame starts with a channel byte, as the planned RP2040 link uses
(`platforms.md`). COBS was the first choice, but it needs the whole frame
buffered before sending; escaping streams with no buffer.

```
counters 10h | seq | flags | mask[2] | tsc[31:0] | value[31:0] per mask bit |
             mode | CS | EIP | crc8
         flags: [0] frozen [1] overflow [2] samples lost [3] tick missed
samples  11h | seq | n | n × 14-byte record | crc8
reply    12h | seq | index | data[31:0] | crc8
```

Counters are sent as the low 32 bits of their totals, not as deltas, so the
link needs no copy of the previous frame. The host extends them to 48-bit
totals from successive frames (fine for intervals up to 57 s at 75 MHz). A
lost frame shows as a gap in `seq` and costs only that interval.

Commands come in on the same UART's RX, which also carries keyboard input.
A `0x00` opens a command frame (same escaping); every other byte goes on to
the keyboard. Command: `20h, op, index, data[31:0], crc8`, op 1 = write
register, op 2 = read register (answered with a reply frame). One read may
be outstanding: the host waits for each reply. So the host can program the
PMU in phase 0, before the x86 port interface exists.

Bandwidth: 10 counters ≈ 60 bytes per frame.

| Link | Rate | Frames/s (counters only) |
|---|---|---|
| FT232 debug UART, 1 Mbaud (shared with the BIOS log; 2026-12-08) | 100 KB/s | 1 000 plus a few thousand samples/s |
| Same, 3 Mbaud once RX has a resistor divider | 300 KB/s | as the RP2040 link below |
| RP2040 link, 3 Mbaud UART | 300 KB/s | 1 000 plus ~20K samples/s |
| JTAG (BSCANE2 + `hw_server`) | ~1 MB/s | lab use without the RP2040 |

Until the RP2040 link exists, telemetry shares J13 TX with the BIOS log
through a small two-input arbiter that never splits a frame. Log bytes are
sent as plain text; each PMU frame has a `0x00` before and after it. Log
text never contains `0x00`, so the host tool shows bytes outside delimiters
as the log and decodes the rest as frames. A `0x00` followed by something
other than a channel byte (the FPGA sends one `0x00` while it configures)
is treated as log text.

Host tool (`tools/pmu/pmu_host.py`, Python 3.11+, pyserial):

- `info`: counters, their events and values, TSC.
- `set N EVENT [--edge] [--inv] [--thresh K] [--modes ...]`: program a counter.
- `live`: rates once a second, plus derived figures (average CPU read
  latency, memory-wait share, line-fill bandwidth). Later: IPC and a CPI
  stack once CPU events exist, and a graphical view.
- `log FILE`: CSV with one row per frame (48-bit totals), for later plots.
- `profile`: hardware EIP sampling; prints the share by mode and the
  hottest 64-byte blocks of linear address, optionally every sample to CSV.
  Later: map files and flame graphs.
- `read`/`write`/`off`: raw register access; stop telemetry.

The tool turns telemetry and sampling off when it exits, so a plain serial
terminal sees only the log again.

## Examples

Both commands run on the PC side against the board's debug UART (COM3,
1 Mbaud) and need the port to themselves: close any terminal on it first.
The board must be running a PMU build (`build_pc.tcl ... core`).

**Watch the counters live.** `python tools/pmu/pmu_host.py live` prints,
once a second, the rate of every enabled counter over the last second
(per second and per cycle), followed by derived figures: IPC and CPI,
I- and D-cache miss rates, and the share of cycles stalled, in microcode,
halted or starved for decode. The header line shows the CPU mode and
CS:EIP of the latest frame. `info` shows which event each counter holds;
`set N EVENT` changes one (for example `set 4 tlb_misses`, or
`set 2 cycles --modes v86` to count only V86 time). Stop with Ctrl-C.

**Measure IPC of known code.** `python tools/pmu/bench.py` assembles
`firmware/bench.asm` into BENCH.COM, types it into FreeDOS DEBUG through
the UART keyboard (about a minute) and runs it, with the board at the DOS
prompt. BENCH.COM runs a set of small kernels (NOP, ALU, loads, stores,
PUSH/POP, taken jumps, MUL, a byte-checksum loop) and writes `@B name`
and `@E name` to port 402h around each one; the markers arrive in the
debug log in order with the telemetry frames, so the tool takes each
kernel's figures from the frames between them and prints a table of
instructions, cycles, IPC, CPI and cycle shares. `--save` also writes
C:\BENCH.COM to the SD card; `--no-load` only watches, for running
BENCH.COM by hand. Results of the first run: `reports/bench_2026-12-08.txt`.

## Reuse on other cores

A new core needs:

1. An adapter producing `pmu_events` (with whatever subset it has) and the
   context word.
2. An entry in `events.toml` for any event that is new.
3. A register adapter for its bus. `pmu_iobus` covers 8-bit PC I/O; an
   AXI-Lite or Wishbone adapter is about 100 lines.

`pmu_core`, `pmu_telemetry`, the frame format and the host tool are
unchanged. The OOO z486 would add events such as ROB full, issue-queue
full, branch mispredicts and retired vs issued instructions; the 2-bit
increments already allow more than one per cycle.

SMP: `NCORES` instances of the event vector feed one `pmu_core`. Each
event select picks a core or the sum. Shared events (DDR, coherence
traffic, snoops) are core-independent. Samples carry the core number.

## Verification

- Unit test: `pmu_core` under Verilator with random event streams against a
  C++ model, including the split-carry snapshot and overflow reload.
- Cosim: the cosim harness already counts issued instructions and cycles.
  After a run, the PMU's instruction counter must equal the harness's issue
  count, and its cycle counter the cycle count (exactly, from the same
  reset). Add this check to `sim/cosim/run_cosim.sh` once the PMU is in the
  simulated system.
- Hardware calibration programs: a loop of known length (instructions =
  iterations × body), a strided memory sweep (D-cache misses match the
  expected count once the array exceeds 8 KB), and cycles against the PIT.

## Time-stamp counter (RDTSC)

Decision (user, 2026-12-07): add RDTSC to z486, on a CPU branch.

Why: it makes cycle timing available to any program with no PMU driver.
It also prepares for newer Linux. In 2025 Ingo Molnar proposed making TSC
and CMPXCHG8B (CX8) mandatory on 32-bit x86, which drops the 486. The tip
tree took "Remove M486/M486SX/ELAN support" in March 2026, and Phoronix
expected the phase-out to begin in Linux 7.1. Check mainline for the final
state. Such a kernel checks the CPUID feature bits at boot and refuses to
start without both TSC and CX8. RDTSC alone therefore isn't enough for new
kernels; existing kernels up to that change (including the LTS releases)
run on a 486 without either.

The TSC lives in the PMU block, not the CPU: one free-running 64-bit
counter on the CPU clock (stopped by the debugger's freeze, like the PMU
counters), wired into the CPU as an input port `tsc[63:0]`. With SMP, every
core reads the same counter, so the TSCs are synchronized by construction,
which Linux wants for a usable TSC clocksource. The clock is fixed, and the
speed throttle parks instructions rather than slowing the clock, so the TSC
rate is constant. The PMU's cycle counter can be a copy of it.

What the CPU needs, roughly in order of size:

| Item | Work | Size |
|---|---|---|
| RDTSC (`0F 31`) | Decoder entry; a short microcode routine writing EAX then EDX from the `tsc` input (registered once at the port) | small: a day or two plus tests |
| CR4.TSD | RDTSC at CPL > 0 raises #GP(0) when CR4.TSD = 1 | small, but needs CR4 (next row) |
| CPUID and EFLAGS.ID | z486 has neither today. Software detects CPUID by toggling EFLAGS bit 21, so that bit must become writable. CPUID leaf 0 (vendor string, max leaf 1) and leaf 1 (family 4, feature bits FPU when x87 is enabled, TSC, CX8 once it exists) | a few days |
| CR4 | Linux assumes a CPU with CPUID also has CR4 and reads and writes it. A minimal CR4: TSD implemented, the other bits read as 0 and writes of 0 accepted | small, with CPUID |
| CMPXCHG8B (`0F C7 /1`) | 64-bit compare of EDX:EAX with m64; if equal store ECX:EBX, else load m64 into EDX:EAX; locked. On z486's 32-bit data path that is two loads and two conditional stores, which must be atomic with respect to DMA and snoops, and must fault before any store if either dword faults (including an operand that crosses a page) | the largest item: a week or more with tests |

Cosim: 86Box's 486 models have neither RDTSC nor CPUID. The harness
treats RDTSC as a nondeterministic read: after z486 runs it, the reference
gets z486's EDX:EAX (as for I/O port reads). For CPUID, the reference's
answer is replaced with z486's, or its CPU model is patched to match. Both
are small harness changes, on top of the existing `z486_mister_wsl.patch`.

Order: RDTSC, CPUID, EFLAGS.ID and CR4 together, since a TSC that CPUID
doesn't report is invisible to Linux. CMPXCHG8B is deferred (user,
2026-12-07); it comes back when booting a current kernel becomes a goal.

Where the CPU changes live (user, 2026-12-07): our own fork of z486_MiSTer,
not proposed upstream for now, so the work doesn't wait on discussion with
z486's author. The PMU event port, RDTSC, CPUID and CR4 all go there. The
fork keeps upstream's history so its fixes can still be merged in.

CPUID vendor string: our own (user, 2026-12-08, to try first). What the
clones of the era did:

| CPU | Vendor string |
|---|---|
| Intel 486 (later steppings), Pentium | `GenuineIntel` |
| AMD Am486, Am5x86, K5 | `AuthenticAMD` |
| Cyrix 5x86, 6x86 | `CyrixInstead` (CPUID off by default; enabled through a Cyrix configuration register) |
| UMC U5S | `UMC UMC UMC ` |
| NexGen Nx586 | `NexGenDriven` |
| IDT WinChip | `CentaurHauls` |
| Rise mP6 | `RiseRiseRise` |
| National Semiconductor Geode | `Geode by NSC` |

Every clone used its own string; none claimed `GenuineIntel`. Software
that cares mostly reads the family and feature bits; Linux handles an
unknown vendor with its generic code. Choice: `z486z486z486` (12
characters, in the repeated style of UMC and Rise), family 4, and only the
feature bits that are really implemented. It is one constant in the CPUID
routine, so it can change if some program turns out to need `GenuineIntel`.

## Phases

| Phase | What | Needs CPU or system.sv change? |
|---|---|---|
| 0 (**done 2026-12-08**) | `pmu_core` + `pmu_link` in `pc_top` with board events (32-37, 40) and the `cpu_eip`/`cpu_cs`/`cpu_pe`/`cpu_vm` ports system.sv already exports. Time and memory-miss profiles of unmodified DOS programs over the debug UART. Host `live`, `log`, `profile` | No |
| 1 (**done 2026-12-08**) | CPU event port (events 1-19) on our fork of z486_MiSTer (`D:\git\z486_k325t`, branch `k325t`); cosim instruction-count check in every tier | CPU fork |
| 2 | `pmu_iobus` at `IO_BASE` (default 8890h), `PMU.COM`, bare-metal benchmark set | system.sv branch: an external I/O window |
| 3 | Overflow interrupt for software profiling; debugger clock-freeze tie-in | system.sv branch |
| 3b | TSC in the PMU block; RDTSC, CPUID, EFLAGS.ID, minimal CR4 in the CPU; cosim harness support. CMPXCHG8B deferred | CPU fork |
| 4 | RP2040 link transport (shared with COM1, keyboard); host-side programming | RP2040 firmware |
| 5 | SMP and OOO events | with those cores |

Phase 0 is useful immediately: it answers "where does DOOM spend its time"
with no change to the CPU or chipset.

## Alternatives considered: counter storage

Decision (2026-12-07): counter storage becomes a `pmu_core` parameter,
`STORAGE = "FABRIC" | "RAM" | "DSP"`. Phase 0 on the K325T uses `FABRIC`.
The K325T has 840 DSPs and about 200K LUTs, mostly free, so saving PMU
resources there doesn't matter.

| Option | How | Cost (8-10 counters) | Good | Bad |
|---|---|---|---|---|
| `FABRIC` | Flip-flops and carry-chain adders, split 16/32 with a registered carry | ~500 LUT, ~480 FF for the counters | Simple, portable, atomic snapshot | Cost grows linearly with counters and width |
| `RAM` | One 5-bit pre-counter per event in fabric. A single 48-bit adder visits each counter slot in LUTRAM or block RAM in turn. With 8 counters each slot is visited every 8 cycles, at most 24 counts, so 5 bits never overflow | ~150-200 LUT, hardly more for 32-64 counters | Best for small FPGAs and many counters (SMP, OOO); every family has LUTRAM or block RAM (iCE40: block RAM) | A snapshot is spread over one pass of the adder (≤ 8 cycles); overflow is seen up to 8 cycles late, adding to sampling skid |
| `DSP` | One DSP48E1 per counter as a 48-bit accumulator (P = P + C); the pattern detector flags overflow; switch the DSP to load C for one cycle to preload a sampling period | Saves ~500 LUT / 480 FF; 1 DSP per counter | Runs at 400+ MHz with no carry split; overflow detection for free | Select muxes, filters and shadows stay in fabric; an atomic shadow needs a second, cascaded DSP. Competes with the multiplier, x87 and audio for DSPs (the PC build uses 9, 28 with x87). Inference is reliable in Vivado, less so in Yosys and other tools, so other vendors need hand-instantiated primitives |

Where each fits: `FABRIC` by default; `RAM` for small parts (Artix-7 50T,
Spartan-7, ECP5) or large counter counts; `DSP` only when DSPs are spare
and a few fast, wide counters are wanted.

Another option: 16- to 24-bit hardware counters, extended to 48 bits by
the host from successive telemetry values (already how frames work) or by an overflow
interrupt on the x86 side. It combines with `RAM` or `FABRIC`.

## Alternatives considered: memory-mapped registers instead of I/O ports

Decision (2026-12-07): the x86 register interface uses I/O ports, not
MMIO.

Why not MMIO:

- **Reachable from DOS.** Any real-mode or V86 program can use `IN`/`OUT`.
  An MMIO window above 1 MB needs unreal mode, DPMI or XMS tricks from DOS.
  A window below 1 MB would go in the upper memory area, where free space
  depends on option ROMs, the EMS page frame and the UMBs JemmEx creates,
  so it changes from one setup to the next.
- **Never cached, never reordered.** z486 caches memory and has a 4-entry
  store queue; I/O accesses bypass both and are serialized. An MMIO window
  must be uncached explicitly. z486 has one uncached device window
  (`ENABLE_DEVICE_MMIO`), and the Voodoo (zsst) uses it as its PCI BAR, so
  the PMU would need a second one in the CPU.
- **No CPU change.** The I/O window is a chipset change only, in
  system.sv's I/O decode. An MMIO window is a CPU change.
- **Speed doesn't matter here.** MMIO's real advantage is width: one 32-bit
  read instead of four byte reads on the 8-bit I/O bus. A full snapshot of
  10 counters is about 90 I/O accesses, a few microseconds. Telemetry and
  sampling don't use the x86 path at all.
- **Linux is fine either way** (`request_region` or `ioremap`).

MMIO stays right for other cores. Non-x86 cores have no I/O space, so they
get an AXI-Lite or Wishbone register adapter on `pmu_core`. If x86 software
ever reads counters in a hot path, for example `perf` at every context
switch, add an MMIO adapter as a second front end; `pmu_core` doesn't
change.

## Alternatives considered: microcode tag table for routine events

Status (2026-12-08): undecided, not rejected. The preferred way to count
events that happen inside microcode, if they are ever needed.

Problem: some events have no signal in the RTL. A fault raised by the
microcode itself (for example #GP when a V86 program hits an IOPL check:
the `ALUJMP_JIO_OK` condition fails and the micro-program falls through
into #GP delivery) is just a taken micro-branch into the fault routine.
Event 19 sees only hardware-detected faults (`any_fault`); in the cosim
`pmode` tier the reference delivers 19 #GP and the PMU counts 0.

Option: a side table, 2560 × N bits (one entry per microcode word, as
deep as `UCODE_ROM_DEPTH`), generated by a script from a named list of
microcode addresses, for example the fault entry points already in
`z486_pkg.sv` (`UADDR_GENERAL_FAULT1`, `UADDR_STACK_FAULT`,
`UADDR_PAGE_FAULT`, `UADDR_DIVIDE_ERROR`, `UADDR_DOUBLE_FAULT`,
`UADDR_TSS_PROBLEM`, `UADDR_INVALID_LOCK`). It is indexed by the
registered address of the micro-op being executed (`uc_addr`), and each
tag bit, qualified by the execute and not-stalled condition, becomes a
`perf_ev` event. A few bits generalize: faults, task switches, gate
transfers, string-op iterations, each meaning "this microcode routine
ran".

Why a side table rather than the alternatives:

- Not a change to the microcode image. `ucode.hex` is Intel's recovered
  80386 microcode, excluded from z486's Apache grant and without source;
  widening its words means patching the hex and keeping the RTL's entry
  addresses in step.
- Not address comparators scattered in the RTL. The list of what to count
  is data in one place.
- Not x86-level detection (watching EIP reach the IDT handler), which any
  program could fake by jumping there. Microcode addresses are invisible
  to x86 code, so a tag count is only ever a real delivery.

Timing: none on the CPU's paths. Index with the registered current
address, never the next-address logic, which is on z486's worst
(stall/advance) path. Register the output; it drives only `perf_ev`.
That is two or three LUT levels, one extra cycle of event latency.
Area: a sparse table reduces to a 12-bit address decode, a handful of
LUT6 per tag bit; `uc_addr` gains a little fanout (a register output,
which Vivado can duplicate).

To check before relying on it: that the counted events are 1:1 with
entries to the tagged words. Risks: a routine entered partway or
sharing words with other paths (overcount), or a microcode check that
builds its fault in its own code and joins the shared delivery tail
without passing a tagged entry (undercount). Test in cosim: histogram
the micro-addresses executed when the reference delivers each fault (it
reports them by vector); if every delivery starts at a tagged word and
nothing else reaches those words, the PMU count can become a pass/fail
check against the reference, as the instruction count is.

## Open questions

1. I/O port window: check that nothing in the BIOS, FreeDOS drivers or
   JemmEx probes or traps the 8 ports at `IO_BASE` (default 8890h). If
   something does, move `IO_BASE`.
2. The exact source signal for each CPU event (table above) is checked when
   the branch is made.
3. Does any program we care about refuse to run without `GenuineIntel`?
   Check when CPUID exists.
4. Event validation (open, 2026-12-09). Events are checked ad hoc today:
   only the instruction count has a pass/fail check (cosim), and event 10
   counted stores but not loads until a bench run showed 0 for a load
   kernel. Needed: a systematic check of every event, from
   - known-answer tests: bench kernels with exact expected counts per
     instruction (accesses, misses, fills, walks, flushes), plus kernels
     that miss on purpose (a buffer larger than the D-cache, code larger
     than the I-cache, a page stride); `bench.py` fails outside a
     tolerance;
   - invariants between events, checked live and in cosim, e.g.
     I + D cache fills = `mem_line_reads`; stores = `mem_writes` (write-
     through); misses <= accesses; stall + microcode + halted +
     decode-starved <= cycles; every cache access needs a translation, so
     a TLB lookup count should match I + D accesses while paging is on
     (no TLB lookup event exists yet, only walks; the VIPT path's sidecar
     TLB and the main TLB would both need counting);
   - reference counts in cosim: 86Box's memory reads/writes, interrupts,
     faults and taken branches per tier, compared with tolerances for
     z486's extra microcode accesses.
