# z486 co-simulation regression (86Box lockstep)

Run this after every change to the CPU RTL. z486_MiSTer's Verilator
simulator runs the whole PC (BIOS, FreeDOS, JemmEx) with 86Box's CPU core in
lockstep. It stops at the first instruction where z486 and 86Box disagree:
CS:EIP, general registers, memory and I/O writes, or x87 state.

Everything runs in WSL2 Ubuntu on the build PC. The scripts live here and
build in the Linux file system: `~/z486_MiSTer` holds the simulator,
`~/z486-cosim` the baselines and run logs.

## Run it

From PowerShell:

```powershell
wsl -d Ubuntu --exec bash /mnt/d/git/fpga/boards/qmtech/xc7k325t/z486/sim/cosim/run_cosim.sh quick
```

Each run first copies the CPU RTL from `D:\git\z486_MiSTer\src\z486` into the
Linux clone, uncommitted edits included, so edit there as usual. It then
rebuilds the simulator and runs the tiers in order, stopping at the first
failure. The exit status is 0 only if every tier passed. A line per tier is
appended to `reports/cosim_runs.log`: date, tier, result, CPU commit
(`-dirty` = uncommitted edits), instructions, seconds. Logs are kept in
`~/z486-cosim/runs/<date-time>/`.

| Tier | What it covers | Time |
|---|---|---|
| `smoke` | Boot-sector test of an IRQ whose handler shares the interrupted code's EIP (`make test-cosim-irq-cs`), 2.7M instructions | ~1 min |
| `pmode` | From the `pre_jemmex` baseline: JemmEx loads, enters protected mode, sets up paging and V86 | ~2 min |
| `prompt` | From the `near_prompt` baseline: the end of FDAUTO.BAT in V86 mode, through to `C:\>` | ~1 min |
| `dos` | From `pre_jemmex` all the way to `C:\>`, ~100M instructions | ~30 min |
| `boot` | Cold boot to `C:\>`: BIOS POST, kernel, FDCONFIG menu, JemmEx, FDAUTO, ~146M instructions | ~45 min |
| `baseline` | `boot` with snapshots, then re-pins both baselines from it | ~45 min |

`quick` = smoke, pmode, prompt. `full` = quick + boot. Options: `--no-sync`
(use the clone's sources as they are, e.g. when editing inside WSL),
`--cpu-src DIR` (sync from another tree), `--keep-going`.

A tier passes when cosim finishes with no divergence, z486 issued at least a
minimum number of instructions (so a hang doesn't pass), and, for tiers that
end at the prompt, `C:\>` appeared on screen.

## When a tier fails

The summary prints the divergence line. The tier's log holds the full
report: 86Box's last instructions with registers before each, writes 86Box
made that z486 didn't match, and z486's last writes.

- Reproduce quickly: the snapshot tiers already start close to the code. For
  a failure late in `dos` or `boot`, rerun with snapshots
  (`--snapshot-dir`, see z486_MiSTer `verilator/README.md`) and restore the
  last one before the divergence.
- Waveforms: restore a snapshot with `--trace --trace-start <t> --trace-file
  x.fst --end <t2>` around the reported sim time.
- Classify it the way z86 does: a z486 bug, an 86Box bug, or behaviour the
  manuals leave undefined. For the last kind, teach the comparison in
  `verilator/cosim_host.cpp` about it (as for the CS RPL case below) and add
  the change to the patch here.

## When the harness changes

Snapshots restore the CPU from architectural state, so CPU RTL changes don't
invalidate them. Peripheral or harness changes may: a restore reports fields
that are new, gone or resized. Re-pin with the `baseline` tier if the
snapshot tiers start failing for that reason.

## Setup (once)

1. Enable WSL2 with Ubuntu (done on this PC: Ubuntu 26.04, firmware SVM on).
2. Packages, as root:
   `wsl -d Ubuntu -u root --exec bash /mnt/d/git/fpga/boards/qmtech/xc7k325t/z486/sim/cosim/setup_wsl.sh --packages`
3. The rest, as yourself:
   `wsl -d Ubuntu --exec bash /mnt/d/git/fpga/boards/qmtech/xc7k325t/z486/sim/cosim/setup_wsl.sh`
   It builds Verilator 5.054 into `~/opt/verilator`, clones z486_MiSTer from
   the D: checkout (submodules at their recorded commits), applies
   `z486_mister_wsl.patch`, unpacks `freedos.img`, and builds the simulator.
   Every step is skipped if already done.
4. `run_cosim.sh baseline` once, to pin the snapshots the quick tiers start
   from. It takes about 45 minutes.

Paths and versions are in `env.sh`; override them with environment variables.

## Why the local patch

`z486_mister_wsl.patch` changes z486_MiSTer's simulator, not the CPU:

- `gen_state_table.py`: Verilator 5.054 declares members as `::CData ...`
  and puts top-level ports in a named struct (`__VprimaryPorts`). Without
  the fix, snapshots silently save only the ports.
- CS comparison (`cosim_host.cpp`, `cosim/cosim86.[ch]`): z486 keeps CPL in
  CS[1:0] and clears it when MOV CR0 sets PE, while 86Box keeps the
  real-mode selector until the next CS load. A CS difference confined to
  RPL is accepted when z486's RPL equals 86Box's CPL in protected mode.
  Any other CS difference still diverges.

Other upstream slips are worked around without patching: `main.cpp`
includes `../../12.386tang/verilator/scancode.h` (symlinked), the default
disk is `../../sdcard/freedos.img`, and Verilator 5.054's UNOPTPUBLIC
warning is turned off on the make line. All are worth reporting upstream.

## Known noise

The sync strips CR from every text file. Upstream committed three test
programs (`tests/programs/call_gate.asm`, `call_gate_cross.asm`,
`simple_pass.asm`) with CRLF, so the clone shows them as modified. They are
not part of the simulator build.

Snapshots sometimes log one RAM byte where 86Box and z486's SDRAM differ, at
a different stack address each time. Most likely a store still in flight in
z486 when the snapshot is taken: 86Box executes at issue, and every CPU
write is compared when it happens. Not proven. Restores take RAM from
86Box's copy.
