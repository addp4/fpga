# z486 on QMTech XC7K325T

Port of nand2mario's z486 (486-class CPU core) to QMTech Kintex-7 boards.
Targets: the QMTech XC7K325T **CM4 carrier** board (own FPGA + DDR3,
CM4-style module socket, no compute module fitted), and from 2026-12-06 the
**K325T core board on QMTech's RP2040 daughterboard** (SD, VGA, gigabit
Ethernet all wired to the FPGA), which is the main platform going forward.
The RTL is shared; builds take a board argument. The A100T can't hold the
full design (`docs/platforms.md`). Kria K26 / z86 are out of scope for now.

## Layout

- `D:\git\fpga\boards\qmtech\xc7k325t\z486` — this project (scripts, top
  levels, constraints), inside the `addp4/fpga` monorepo
  (https://github.com/addp4/fpga, public, branch `main`). Commit only this
  folder's files unless asked; the repo root `.gitignore` also applies (it
  ignores `*.rpt`, so add `!` rules here to track a report).
- `D:\git\z486_k325t` — our fork of z486_MiSTer (branch `k325t`, also in
  its `src/z486` submodule; remotes `local` = the clone below, `upstream` =
  GitHub nand2mario; no GitHub fork yet). Holds the CPU changes (PMU event
  port, later RDTSC/CPUID). `scripts/env.tcl` and the cosim prefer it;
  `pc_top` needs its `cpu_perf_ev` port. Override with `Z486_CPU_DIR`.
- `D:\git\z486_MiSTer\src\z486` — upstream z486 CPU sources (submodule),
  kept unmodified for reference and merges. Don't edit it in place: CPU
  changes go on the fork (not proposed upstream for now; user, 2026-12-07).
  Never commit z486 microcode/ROM images to the public
  repo (not covered by z486's Apache license); builds copy them into build/.
- `D:\git\z486_XL` — Xilinx (KV260) reference: AArch64 host services, DDR
  bridge, `deps/z486-pc` PC chipset.
- `D:\git\mega65-k325t-cm4`, `D:\git\mega65-core-k325t-cm4` (sparse: XDCs
  only) — working MEGA65 port on the same carrier. Source of truth for pins:
  `src/vhdl/qmtech-k325t-cm4.xdc`.
- `D:\git\QMTECH_XC7K325T_CORE_BOARD` — core board manuals and schematic.
- `D:\git\QMTECH_Kintex-7_Development_Board` — this carrier's manuals and
  schematic (`hardware/QMTECH-XC7K325T-DEVELOPMENT-BOARD_SCHEMATIC_20231120_V01.pdf`;
  QMTech calls the CM4 carrier the "Development Board").

## Hardware facts

- Part `xc7k325tffg676-1` (slowest grade). First timing target 75–85 MHz;
  100 MHz is a stretch.
- Carrier: 50 MHz oscillator on F22; LEDs R26/P26/N26 = D2/D3/D7 (D7
  confirmed on hardware; D2/D3 order assumed), active-low; buttons U26/V26 (polarity
  unverified). D4 is the power LED. Chip marking shows no speed-grade line;
  treat as -1. JTAG IDCODE 0x43651093. Pmods J11 (bank 15), J12/J13 (bank 14), all 3.3 V.
  Pmod pinout: 1-4 and 7-10 signals, 5/11 GND, 6/12 3.3 V.
- Debug UART: FT232RL USB-serial adapter = COM3 on the build PC, 8N1 (115200 for the cm4 builds; the PC build, `build_pc.tcl`, uses 1 Mbaud),
  wired to J13: pin 1 (A24, FPGA TX) -> adapter RX, pin 2 (B26, FPGA RX) <-
  adapter TX, pin 5 GND. The adapter's TX idles at 3.7 V (above the bank's
  recommended input maximum), so a Schottky diode sits in series on that wire,
  cathode toward the adapter, with the FPGA's internal pull-up on B26
  (`constraints/cm4_uart_j13.xdc`): keep PULLUP on that pin. Claude can read
  and write COM3 from PowerShell (System.IO.Ports.SerialPort).
  An external pull-up from J13 pin 2 to pin 6 (3.3 V) is fitted too: with
  only the weak internal pull-up, B26 floated while the adapter idled high
  and picked up the FPGA TX wire beside it, so the FPGA received its own
  output and echo firmware looped forever (fixed 2026-12-05; 10/10 echo
  trials clean afterwards, one with characters lost to RX overrun).
- DDR3 (both boards): one Micron MT41K128M16, 16-bit, 256 MB. The carrier's
  MIG config (`mega65-core-k325t-cm4/src/vhdl/qmtech-k325t-cm4_mig_ddr3.prj`)
  runs it at 400 MHz (800 MT/s), 4:1 PHY (100 MHz user clock), 200 MHz ref
  input, 1.5 V setting. The core board's DDR3 uses the same balls (checked
  against QMTech's core board MIG example), so the same IP serves both.
  Ours: `ip/mig_ddr3.prj` (same pins/timing; AXI4 128-bit, 28-bit address,
  4-bit ID, XADC enabled), generated into build/ by `scripts/mig.tcl`.
- Core board (schematic `QMTECH-XC7K325T-CORE-BOARD-V2-20211104.pdf`): 50 MHz
  oscillator on F22; user LEDs D2 = J26, D3 = H26 (checked on hardware,
  as LiteX has them; pdftotext misplaces the schematic's LED labels). Headers U5 and U4 (2×32):
  pins 1-2 3V3 on U5 but VCCO_12_13 on U4 (banks 12/13 get their I/O
  voltage from the board plugged in), 61-62 VIN, the rest of the
  non-signal pins GND. The RP2040 daughterboard (QMTech DB_FPGA V5) numbers
  them J2/J3 with signal pin n = core-board pin n-2, as LiteX does
  (`litex_boards/extensions/qmtech.py`). It carries a microSD socket (no
  card detect), 5-6-5 VGA, an RTL8211EG GMII PHY, the RP2040 (USB-UART at
  9600 by default) and Pmods A/B.
- Core board debug UART: the same FT232RL on U5 pin 5 (A8, FPGA TX) -> adapter RX,
  pin 6 (A9, FPGA RX) <- adapter TX, pin 3 GND. Same 3.7 V idle problem as
  on J13: Schottky in series on the adapter's TX (cathode toward the
  adapter) and a pull-up from A9 to 3V3 (U5 pin 1). On the daughterboard
  these balls are Pmod B pins 1 and 7. Runs at 1 Mbaud in both directions
  (2026-12-08). 3 Mbaud waits for a resistor divider in place of the
  Schottky (user, 2026-12-08): with the pull-up, RX rising edges are likely
  too slow for 333 ns bits (3 Mbaud was not tried).
- The z486 CPU can use at most 128 MB: its L1 caches tag only 27 physical
  address bits (`PHYS_ADDR_BITS` in `l1_cache.sv` and `l1_icache.sv`), so
  higher addresses alias in the cache. The CPU builds decode RAM only below
  0x08000000. Widening it to 32 bits is the right fix (two constants, no
  extra BRAM), deferred for now (user, 2026-12-06): it means a patch on a
  branch of the z486 submodule. The upper 128 MB of DDR3 is free for other
  uses (a disk image, a framebuffer).
- The carrier's microSD slot J9 is wired only to the CM4 socket (SD_CLK,
  SD_CMD, SD_D0-3 to JP3; power switched by the module's SD_PWR_ON, from
  3V3_CM4), not to the FPGA (schematic sheet 2). The FPGA's SD card goes on
  a Digilent PmodMicroSD in J12 (`constraints/cm4_sd_j12.xdc`; Pmod on
  order, 2026-12-06).
- Never build with pins for a different QMTech carrier: ~25 outputs would
  fight the compute-module GPIO bus. Keep `UNUSEDPIN PULLUP`.
- Fit a heatsink before long runs. Check die temperature through XADC.

## Tools

- Vivado 2026.2: `D:/xilinx/2026.2/Vivado/bin/vivado.bat`. Free BASIC
  license at `%USERPROFILE%\.Xilinx\Xilinx.lic` (locked to a disk serial,
  expires 2027-12-06). Windows, native (not WSL).
- Synthesis spawns several child vivado.exe processes; a run that outlives
  its shell keeps going, so check `tasklist` before starting another.
- Newer z486 sources need the `default_nettype` workaround in `env.tcl`
  (`data_access.sv`); report it upstream rather than patching the submodule.
- Every script sources `scripts/env.tcl`, which sets the part and
  `general.maxThreads 8`.
- Run Vivado in batch mode from the repo root, in the background for anything
  past synthesis, with output to a log file:
  `vivado.bat -mode batch -nojournal -log build/<name>.log -source scripts/<x>.tcl -tclargs ...`
- Use forward slashes in Tcl paths.
- nasm 3.02 at `%LOCALAPPDATA%\bin\NASM` (not on PATH; the build finds it).
  Python 3.13 (user install, `py` or `python`; pyserial) for host tools.
  Verilator: in WSL only (`sim/cosim/`).

## Builds

| Script | What | Args |
|---|---|---|
| `scripts/synth_cpu_ooc.tcl` | CPU alone, out-of-context | `<x87 0/1> <mhz> [synth\|impl]` |
| `scripts/build_cm4_led_demo.tcl` | Bitstream: CPU runs x86 blink firmware from BRAM | `[mhz 50/75/80/100] [x87 0/1]` |
| `scripts/build_cm4_ddr3_test.tcl` | Bitstream: MIG + AXI tester over all 256 MB, no CPU | none |
| `scripts/build_cm4_uart_test.tcl` | Bitstream: J13 UART banner once a second + echo, no CPU | none |
| `scripts/build_cm4_cpu_uart.tcl` | Bitstream: z486 + 64 KB RAM/ROM + COM1, runs `firmware/hello.asm` | `[mhz] [x87] [nasm -D...]` |
| `scripts/build_cm4_cpu_ddr3.tcl` | Bitstream: z486 with RAM in DDR3 (XL bridge, L2 off, AXI clock converter, MIG), runs `firmware/ddr3.asm`; `Z486_ILA=1` adds a bus ILA | `[mhz] [x87] [nasm -D...]` |
| `scripts/build_pc.tcl` | Bitstream: z486-pc chipset (`system.sv`, top `rtl/pc_top.sv`) on DDR3, BIOS preloaded, BIOS console and POST codes on a UART, SD card as the IDE hard disk. `cm4`: log on J13, SD Pmod on J12. `core`: core board + RP2040 daughterboard, log on U5 pins 5/6, SD socket and VGA on the daughterboard. BIOS images from `Z486_ROM_DIR` or z486_MiSTer/verilator; `Z486_BIOS_NOPATCH` keeps INT 10h output (set it once a screen is attached) | `[mhz] [x87] [cm4\|core]` |
| `scripts/program_jtag.tcl` | Load a bitstream over JTAG (volatile) | `<file.bit>` |
| `scripts/capture_uart.ps1` | Capture the debug UART to a file; start it before loading a bitstream | `-Seconds N [-Port COM3] [-Baud 1000000] [-Out file]` |
| `scripts/check_debug_uart.py` | Debug UART check, both directions: captures the PC build's log, then after boot types a DEBUG session that writes "ZOK" to port 402h; exit 0 if it comes back. Start it, then load the bitstream | `[--port COM3] [--baud 1000000] [--boot-wait 60]` |
| `sim/run_tb_ata.sh` | xsim: `ata_sd_host` against z486_MiSTer's `ide.v` (probe, IDENTIFY, read, write) | none |
| `sim/run_tb_kbd.sh` | xsim: `uart_keyboard` (ASCII to PS/2 set 2: shift, Ctrl, arrows, ESC) | none |
| `sim/run_tb_pmu.sh` | xsim: `pmu_core` + `pmu_link` with known event patterns; the TX bytes are decoded by `sim/check_tb_pmu.py` with the host tool's own decoder; exit 0 = PASS. Also fails if `pmu_pkg.sv` is stale | none |
| `tools/pmu/pmu_host.py` | **PMU host tool** over the debug UART (close the terminal first): `info`, `set N EVENT`, `live`, `log FILE`, `profile` (hardware EIP sampling), `read`/`write`/`off`. Design: `docs/pmu.md` | `[--port COM3] [--baud 1000000] <cmd>` |
| `tools/pmu/bench.py` | **IPC microbenchmarks**: builds `firmware/bench.asm` into BENCH.COM, types it into FreeDOS DEBUG over the UART keyboard (~55 s), runs it and reports IPC, CPI and cycle shares per kernel from the PMU counters between the `@B`/`@E` markers it writes to port 402h. Board at the DOS prompt, port free | `[--save] [--no-load] [--build-only]` |
| `tools/pmu/gen_pkg.py` | Regenerate `rtl/pmu/pmu_pkg.sv` after editing `tools/pmu/events.toml` | `[--check]` |
| `scripts/ila_capture.tcl` | Load an ILA build, arm, save samples as CSV (trigger: `stuck`, `addr_ge:H`, `qaddr_ge:H`, `any:S`) | `<file.bit> <out.csv> [timeout_s] [trigger]` |
| `sim/cosim/run_cosim.sh` | **CPU regression**: z486 vs 86Box in lockstep (WSL2). Syncs CPU RTL from the fork `D:\git\z486_k325t\src\z486`, rebuilds, runs tiers; each tier also checks the PMU instructions event against the issue count; exit 0 = all passed; results to `reports/cosim_runs.log`. Run `quick` after every CPU change. See `sim/cosim/README.md` | `quick` (~4 min) \| `full` \| `smoke pmode prompt dos boot baseline`, `--no-sync`, `--keep-going` |
| `sim/cosim/setup_wsl.sh` | One-time cosim setup (re-runnable): Verilator 5.054, z486_MiSTer clone, local patch, disk image, build. `--packages` as root for apt | none |

From PowerShell use `wsl -d Ubuntu --exec bash /mnt/d/git/...` (with plain
`wsl -d Ubuntu -- ...` the login shell expands `$?` and other `$` text first).

Outputs go to `build/<label>/` (ignored by git). Each run appends WNS/WHS,
Vivado version and commit to `reports/runs.log` (tracked); copy reports worth
keeping into `reports/`.

## Results so far

- 2026-12-05, CPU OOC, no x87, 100 MHz target, post-synthesis: 27.2K LUTs
  (13% of K325T), 7.8K FFs, 16 RAMB36 + 9 RAMB18, 6 DSP. WNS -5.1 ns
  (~66 MHz estimate). Worst path: 31 LUT levels from the segment descriptor
  cache through decoder, data_access, address/data units, TLB,
  microsequencer, dcache, hardwired control and microcode ROM back to the
  descriptor cache's clock enable — a global stall/advance chain.
- Same, after place and route (Explore directives): WNS -3.04 ns at
  10 ns, ~76.7 MHz; 27.8K LUTs. Reports in build/cpu-ooc-100mhz-impl/.
  Post-route `phys_opt_design -directive Explore` reached -2.81 ns (~78 MHz)
  and then crashed Vivado 2026.2, reproducibly (twice); it now runs only
  when `Z486_POSTROUTE_PHYSOPT` is set. Hold failures (WHS -0.28 ns) start
  at OOC input ports with 0 ns input delay (e.g. a20_enable): OOC artifact.

- 2026-12-05, `build_cm4_led_demo.tcl 75`: default directives missed by
  0.19 ns; Explore directives pass (WNS +0.121, WHS +0.066). 24.9K LUTs,
  33 BRAM tiles. Loaded over JTAG on the CM4 carrier: D7 heartbeat ~1 Hz,
  D2/D3 flicker fast — z486 runs the x86 blink firmware on hardware.
- 2026-12-05, `build_cm4_ddr3_test.tcl`: WNS +0.988, WHS +0.026; 5.1K LUTs.
  On hardware: calibration completes, full 256 MB write/read passes toggle
  D2 about once a second, no errors (D3 steady). Die 39.4 °C after a few
  minutes of continuous traffic (31.7 °C with the CPU blink), no heatsink;
  rails nominal.
- 2026-12-05, `build_cm4_uart_test.tcl`: banner received on COM3 once a
  second and typed bytes echoed back, through the series diode.
- 2026-12-05, `build_cm4_cpu_uart.tcl 75`: WNS +0.475, WHS +0.054; 24.7K
  LUTs, 52.5 BRAM tiles. On hardware the x86 firmware prints its banner,
  passes the 64 KB RAM test (word, complement, byte-enable) and prints a tick
  every ~0.85 s (LOOP_DELAY 3,000,000). Echo works (after the J13 pull-up
  fix). COM1 has a one-byte receive register and no FIFO, so characters
  that arrive while the firmware is printing a tick line are dropped.
- 2026-12-06, `build_cm4_cpu_ddr3.tcl 75`: z486 with RAM in DDR3 through
  XL's bridge (L2 off), the AXI clock converter and the MIG. WNS +0.225, WHS
  +0.028 (128 MB build); 31.8K LUTs, 36.5 BRAM tiles. The calibration-done
  crossings use `xpm_cdc_single` (a plain 2-flop synchronizer failed
  timing: ui_clk and cpu_clk are related clocks). On hardware: banner,
  segment 0, 64-960 KB, 1 MB timing (posted write 11 CPU clocks per dword,
  uncached read 21, ~280 ns; the same with CR0.CD/NW cleared), then 15
  clean soak passes over 1-128 MB in 5 minutes (~20 s each, die 39 °C).
  The first 256 MB build hung at 0x080F01A0: its
  write aliased (27-bit L1 tags) onto the cached fill-loop code at
  F000:01A0; found with the debug ILA (`Z486_ILA=1`,
  `scripts/ila_capture.tcl`).
- 2026-12-06, `build_cm4_pc.tcl 75`: the z486-pc chipset (`system.sv`) on
  DDR3. WNS +0.028, WHS +0.053 (thin); 38.3K LUTs, 111 BRAM tiles. On
  hardware the Bochs BIOS POSTs fully: banner, keyboard OK, no drives,
  "Booting from Hard Disk... FATAL: No bootable device." Needed: the
  keyless PS/2 keyboard (without it, `Keyboard error` panic), and the BIOS
  console patch (`build_cm4_pc.tcl`), since this BIOS prints only through
  INT 10h. See `docs/pc_chipset.md`.
- 2026-12-06, SD disk for `build_cm4_pc.tcl`: `sd_block_dev` (driver_sd at
  25 MHz) and `ata_sd_host` (ATA in RTL). `sim/run_tb_ata.sh` passes; the
  build meets timing (WNS +0.246, WHS +0.055). Not tested on hardware yet:
  waiting for a PmodMicroSD for J12 (J9 is not wired to the FPGA).
  `build/freedos.img` (from z486_MiSTer/verilator/freedos.zip) is the first
  disk to try.
- 2026-12-06, platform study (`docs/platforms.md`): x87 adds 12.4K LUTs,
  5.5 BRAM36, 19 DSPs. Full PC + x87 (`build_pc.tcl 75 1 cm4`): 53.9K LUTs
  (26.5%), WNS -0.716 at 75 MHz (~71 MHz), all failing paths inside the
  CPU's address unit. The A100T would be ~83% LUTs with x87: not a target.
- 2026-12-06, `build_pc.tcl 75 0 core` (core board + RP2040 daughterboard,
  VGA added): WNS +0.125, WHS +0.052, 40.3K LUTs. Loaded over JTAG onto the
  bare core board (DONE=1, 31.5 °C). The refactored `build_pc.tcl 75 0 cm4`
  still meets timing (WNS +0.351, WHS +0.007).
- 2026-12-06, core board on the RP2040 daughterboard, `build_pc.tcl 75 0
  core` with `[wait ...]` boot messages (WNS +0.134, WHS +0.051): **boots
  from SD.** Log: banner, `[SD 0000fff0]`, POST, `{ec}IDE0 master: HDD 31MB
  z486 SD card`, `Booting from Hard Disk...`, then quiet (FreeDOS writes
  through INT 10h to VGA), with no watchdog stall or SD error. The SD
  socket works at 12.5 MHz with no slow init. VGA works on a Dell LCD:
  FreeDOS runs FDCONFIG.SYS/FDAUTO.BAT to its prompt in 80x25 colour text
  (colours right, so LiteX's bit order holds). With both syncs negative
  the monitor took text mode for 640x480 (bottom rows and first column cut
  off); with VSYNC positive for 400-line frames (`pc_top`, by line count)
  all 25 rows fit on factory settings.
- 2026-12-06, keys over the UART (`rtl/uart_keyboard.sv`, ASCII to PS/2
  set 2; `sim/run_tb_kbd.sh` passes), `build_pc.tcl 75 0 core` WNS +0.243,
  WHS +0.051: typing `ver` on COM3 gives FreeCOM's version line on screen.
  Debugging notes: the first LED pins (G24/F24) were wrong (now J26/H26),
  and an early PowerShell capture loop dropped all data (fixed:
  `scripts/capture_uart.ps1`).

- 2026-12-08, debug UART at 1 Mbaud (`DEBUG_BAUD`, `build_pc.tcl 75 0 core`
  WNS +0.203, WHS +0.053): `scripts/check_debug_uart.py` passes: banner,
  BIOS log, SD boot, and "ZOK" typed through DEBUG comes back. The log
  starts with one 0x00 byte as the FPGA configures.
- 2026-12-08, PMU phase 0 (`rtl/pmu/`, `docs/pmu.md`): board events and
  hardware EIP sampling, host link on the debug UART. `sim/run_tb_pmu.sh`
  passes. `build_pc.tcl 75 0 core` WNS +0.156, WHS +0.055, 43.4K LUTs
  (PMU 2.9K: `pmu_core` 1.5K LUTs / 2.3K FFs / 1.5 BRAM36, `pmu_link`
  1.35K LUTs, more than estimated, likely its 112-bit frame shifter). On
  the board: `check_debug_uart.py` still passes (log and keyboard go
  through `pmu_link`); `pmu_host.py info/live/profile` work. At the idle
  FreeDOS prompt: cycles exactly 75,000,000/s; the D-cache is
  write-through, so ~6.7M writes/s against ~48K line fills/s; average line
  fill ~35.6 cycles from DDR3; profile 84% V86 (DOS under JemmEx), 16%
  CPL0 (JemmEx monitor); hot spots in DOS in the HMA and the BIOS
  keyboard poll at FE800h.
- 2026-12-08, PMU phase 1: CPU event port (events 1-19, `perf_ev` in
  `z486.sv`, taps in `l1_cache`, `l1_icache`, `paging_unit`) on the fork.
  Cosim quick passes; the PMU instruction count equals the cosim issue
  count in every tier (within the one-cycle register lag).
  `build_pc.tcl 75 0 core` WNS +0.208, WHS +0.053, 42.8K LUTs.
  `check_debug_uart.py` passes. Idle FreeDOS prompt: IPC 0.215 (CPI 4.66),
  57% of cycles in microcode routines, 4.5% stalled, 4.8% decode-starved;
  I-cache fills 48K/s = all the line reads the board sees (uncached BIOS
  ROM fetches of the keyboard poll); D-cache misses ~0. Typing `dir /s`:
  interrupts track timer + keyboard, 340 page walks, 201 D-cache misses,
  no faults. The faults event counts only hardware-detected faults: in the
  cosim pmode tier the reference delivers 19 #GP (V86 IOPL traps raised in
  microcode) and the PMU counts 0; counting those would mean watching for
  jumps to the microcode handler routines, so it is deferred (user,
  2026-12-08). JemmEx's ring-0 time at the prompt is INT reflection, not faults.
- 2026-12-08, `tools/pmu/bench.py` (`reports/bench_2026-12-08.txt`): from
  cache, the pipeline runs at 1 instruction/cycle for NOP, ALU reg-reg,
  MOV imm, loads and stores (IPC 0.985 with the loop overhead). An operand
  size prefix costs 1 cycle (ADD r32 2 cycles), ADD r16,[mem] takes 3 (486:
  2), a taken JMP 3 (decode-starved 4%), PUSH+POP 3 for the pair, MUL r16
  11.7 (all microcode). A 5-instruction byte-checksum loop: IPC 0.714
  (7 cycles, the same as a 486). So the 0.215 IPC at the idle prompt comes
  from that code (microcoded instructions, uncached ROM), not the pipeline.
  Event 10 (`dcache_accesses`) counted stores but not loads served by the
  VIPT probe path, so it read 0 for loads. Fixed on the fork 2026-12-09
  (adds `vipt_issue_load`, the RMW read probe and `ucrd_take`): cosim quick
  passes; `build_pc.tcl 75 0 core` WNS +0.077, WHS +0.012;
  `check_debug_uart.py` passes; the bench now shows 0.992 accesses per
  instruction for loads, stores and PUSH/POP, 0.200 for the checksum loop.

## Rules

- Trust only the final post-route `report_timing_summary` (setup and hold),
  never the router's log line.
- Don't add `set_false_path`, `set_multicycle_path`, `set_max_delay
  -datapath_only` or clock-group exceptions without asking me first. The only
  existing ones: OOC `reset_n` input, LED outputs.
- Treat RAM-inference and multi-driver warnings as errors until explained.
- Don't upgrade Vivado mid timing closure; record the version with results.
- Volatile JTAG loads (`scripts/program_jtag.tcl`, `scripts/ila_capture.tcl`) are OK
  without asking (user, 2026-12-06). Never write the config flash without
  asking.

## Bring-up plan

1. Part list has `xc7k325tffg676-1`; license works.
2. QMTECH LED example on the core board (check pins before using it on the
   carrier).
3. `synth_cpu_ooc.tcl 0 100 synth`, then `1 100 impl` — utilization and
   timing baseline.
4. `build_cm4_led_demo.tcl 50` — first z486 code running on the carrier.
5. ~~MIG DDR3 memory test~~ (done) → ~~UART wiring test~~ (done) → ~~x86
   firmware prints through a UART I/O port~~ (done) → ~~CPU on DDR3 via XL's `z486_ddr_axi_bridge` with `L2_ENABLE=0` + AXI
   clock converter~~ (done, 128 MB) → ~~PC chipset (z486-pc `system.sv`),
   BIOS POST~~ (done) → disk source (BIOS boots) → 16550 COM1 on IRQ4 (Linux
   console) → L2 in front of DDR3 (BRAM-sized; no URAM on K325T).
6. Core board: ~~BIOS log over the FT232RL, daughterboard, SD boot~~ (done) → ~~VGA~~ (done; `Z486_BIOS_NOPATCH` puts the BIOS text on screen too).
7. ~~Keys from the UART~~ (done) → real keyboard (PmodPS2 on the
   daughterboard) → sound (PmodI2S2) → Ethernet
   (NE2000-style card on the RTL8211EG) → PMU counters (`docs/pmu.md`).

## Open items

- VGA: a dark vertical stripe runs through the first character column on
  the Dell LCD (it showed once the image was shifted right with manual
  adjust). Not yet known whether it comes from our VGA output (timing,
  blanking at the left edge) or from the monitor, which sat idle for years.
  The user will try another monitor first.
- x87 timing: the full PC with x87 (`build_pc.tcl 75 1`) reaches ~71 MHz
  (WNS -0.716 at 75 MHz); every failing path is inside the CPU's address
  unit. Closing it needs CPU RTL changes, on a branch of the z486
  submodule.
- Roadmap past bring-up (user, 2026-12-06): x87 FPU, PMU counters with
  bare-metal test programs, a branch predictor, prefetch. Utilization was
  kept low (26.5% LUTs with x87) to leave room for these. End goal: Linux.

## Research direction (user, 2026-12-07)

Measured against nand2mario's z86 (https://nand2mario.github.io/posts/2026/z86/,
Pentium Pro-style OOO; FULL 3-wide 167k LUTs CPU+L2, 1.03 DMIPS/MHz; LITE
1-decode/2-issue 78k LUTs; signoff Fmax 108-112 MHz on UltraScale+, headline
numbers at 150 MHz overclocked). Aims:

- Performance per LUT: strong performance in smaller FPGAs. Single-issue
  out-of-order is a candidate. The bar: z86 LITE's DOOM per MHz equals
  z486's (37 fps per 100 MHz each), so a single-decode OOO must beat that,
  most likely by hiding memory latency. TetriumSX (in-order 486SX, 18.5k
  ALMs) reaches 54 fps per 100 MHz, near z86 FULL's 58.
- Clock: high Fmax at signoff (slow corner), not overclocked.
- SMP: two or more cores, coherent caches, APICs, SMP Linux.
- Tools: PMU and live telemetry, built to be reusable on other cores
  (design: `docs/pmu.md`; phase 0 needs no CPU change). RDTSC, CPUID and
  a minimal CR4 will be added on our CPU fork (user, 2026-12-07); new Linux
  kernels (7.1 phase-out) also need CMPXCHG8B, deferred. CPUID vendor
  string: our own, `z486z486z486` (user, 2026-12-08; `docs/pmu.md`).
- Methods taken from z86: Verilator cosim against 86Box at retirement
  with portable snapshots (z486_MiSTer `verilator/` already has this:
  `--cosim`, `--snapshot-dir`, 86Box branch `z486-cosim` checked out), and
  an on-chip debugger that freezes the CPU clock with a BUFGCE after
  draining in-flight AXI/IDE transfers, with register and pipeline readout,
  a retire-trace ring, breakpoints, stepping and a deadlock watchdog
  (z86-dbg: ~470 LUTs, 1 BRAM36). Our transport would be the UART or JTAG,
  since we have no ARM PS.
- Cosim setup (2026-12-07): WSL2 Ubuntu 26.04 (default distro, user
  `nomura`). Linux-side clone `~/z486_MiSTer` (LF endings; submodules
  cloned from the D: checkout at their recorded commits). Verilator 5.054
  built from source in `~/opt/verilator` (Ubuntu's 5.032 can't parse the
  sources); apt packages: build-essential, libsdl2-dev, libpng-dev,
  liblz4-dev, zstd (snapshots go through the `zstd` command), nasm, flex,
  bison. Build: `make VERILATOR_X_FLAGS=-Wno-UNOPTPUBLIC` with
  `~/opt/verilator/bin` first on PATH. Local workarounds, all upstream
  issues to report: `gen_state_table.py` patched for 5.054's class layout
  (ports in a named `__VprimaryPorts` struct, members declared `::CData`);
  `main.cpp` includes `../../12.386tang/verilator/scancode.h` (symlinked at
  `~/12.386tang`); the default disk is `../../sdcard/freedos.img`
  (`~/sdcard`, unzipped from `verilator/freedos.zip`).
- Cosim results: `make test-cosim-irq-cs` passes (2.67M instructions, no
  divergence, ~60 s). About 255-290k CPU clocks/s with cosim on.
- Clean baseline (2026-12-07): FreeDOS 1.3 from `freedos.img` (64 MB,
  default menu entry, JemmEx) boots to `C:\>` under cosim with no
  divergence: ~146M instructions, ~600M CPU clocks (8 s of real time at
  75 MHz), most of it in V86 mode under JemmEx. Snapshots in
  `~/snap/freedos` (boot) and `~/snap/freedos2` (JemmEx to prompt; the last
  is near the prompt). It first diverged at JemmEx's `MOV CR0` (PE=1):
  z486 holds CPL in CS[1:0] and clears it on entering protected mode
  (`z486.sv`, "Entering protected mode makes CPL 0"), while 86Box keeps the
  real-mode selector and holds CPL in CS's descriptor. Both are valid
  until the next CS load; only PUSH CS / MOV r,CS in that window would
  show it. Fixed in the cosim comparison: a CS difference confined to RPL
  is accepted when z486's RPL equals the reference CPL in protected mode.
- Local patches to the Linux clone (state-table generator for Verilator
  5.054, the CS comparison): `sim/cosim/z486_mister_wsl.patch` (applied by
  `setup_wsl.sh`). Upstream candidates. The regression is
  `sim/cosim/run_cosim.sh` with baselines pinned in
  `~/z486-cosim/baselines` (`pre_jemmex`, `near_prompt`); a planted CPU bug
  (CPL 1 on entering protected mode) failed `pmode` in 30 s, as it should.
- Snapshots log one reference/SDRAM RAM byte difference now and then, at
  a different address each time (stack, e.g. 0009FB82, 000010EE). Guest
  RAM restores from the reference's copy. Probably one store still in
  flight in z486 when the snapshot is taken (the reference steps at issue
  and every CPU write is compared when it happens); not proven.
