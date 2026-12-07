# Platform options

Measured 2026-12-06. The figures come from the routed CM4 PC build (`build/cm4-pc-75mhz`) and from out-of-context CPU builds made with `synth_cpu_ooc.tcl` (`Z486_PART` selects another part).

## Where the resources go (CM4 PC build, x87 off)

| Block | LUTs | FFs | BRAM36 eq. | DSP |
|---|---:|---:|---:|---:|
| z486 CPU | 26.9K | 7.8K | 20.5 | 6 |
|   microcode ROM (LUT part) | 5.3K | | | |
|   cache unit | 5.4K | 1.3K | 12 | |
|   data unit (ALU, shifter, mul/div) | 5.3K | 1.3K | | 6 |
|   prefetch | 2.5K | 0.8K | | |
| Chipset (VGA, DMA, PIT, PIC, RTC, sound, IDE ...) | 5.7K | 4.7K | 69.5 | |
|   VGA (256 KB planes) | 0.8K | 0.9K | 65 | |
| DDR3 (MIG, bridge, clock converter) | 5.9K | 6.0K | | |
| BIOS preload ROM | 0.1K | | 24 | |
| SD disk (driver + ATA host) | 1.6K | 1.5K | 2 | 3 |
| **Total** | **40.3K** | **20.4K** | **117** | **9** |

The x87 FPU adds 12.4K LUTs, 4.0K FFs, 5.5 BRAM36 and 19 DSPs (OOC synthesis: 39.2K for CPU+x87 vs 27.2K for the CPU alone).

## Fit

Rows marked "full" are today's design plus x87. They don't count PMUs, branch prediction, more prefetch, L2 or video output.

| Part | LUTs | BRAM36 | Today | Full |
|---|---:|---:|---|---|
| XC7K325T | 203,800 | 445 | 20% LUT, 26% BRAM | ~26% LUT, ~28% BRAM |
| XC7A100T | 63,400 | 135 | 64% LUT, 87% BRAM | **~83% LUT, ~91% BRAM** |
| XC7A200T | 133,800 | 365 | 30% LUT, 32% BRAM | ~39% LUT, ~34% BRAM |

The A100T can't hold the full design. Above about 80% LUTs, routing congestion makes timing closure unreliable, and there'd be no room for anything else. Moving the BIOS out of BRAM (loading it from the SPI flash or the SD card) would free 24 BRAM36, but the LUT count is the hard limit. What would fit is a reduced PC: no x87 and no L2.

## Speed (CPU alone, OOC, place and route)

| Part | Worst path | Fmax |
|---|---|---|
| XC7K325T -1 | 13.0 ns | ~77 MHz |
| XC7A100T -2 (Wukong) | 14.2 ns | ~70 MHz |

Full PC with x87 on the K325T (`build_pc.tcl 75 1 cm4`, routed in context): 53.9K LUTs (26.5%), 122.5 BRAM36 (27.5%). At 75 MHz the worst slack is -0.72 ns (about 71 MHz), with 740 failing endpoints and hold met. The failing paths are all inside the CPU core: 327 of them end in `seg_unit` (address unit), and they start in the prefetch pointer, the address unit and the data unit's recipe registers. None are in the x87. Without x87 the same design closes at 75 MHz, so the FPU costs speed only indirectly, through placement. 70 MHz should close as is; holding 75 MHz with x87 is a timing-closure task in the address unit.

The A100T -2 is about 10% slower than the K325T -1. Both builds have the same worst path: a 28-level route from the data unit's micro-op recipe registers into the register file (`ecx`), 74% of it routing delay. The hold failures in OOC builds sit on input ports with zero input delay (for example `nmi`), so they're an artifact of running out of context.

## Recommendation: K325T core board + QMTech RP2040 daughterboard

The QMTech "DB_FPGA with RP2040" daughterboard plugs into the core board's J2/J3 connectors. Schematic: `D:\git\DB_FPGA_with_RP2040\DB_FPGA_V5-20221108.pdf` (V05). The pin table combines that schematic with LiteX (`litex_boards/extensions/qmtech.py`, `platforms/qmtech_xc7k325t.py`). The ball numbers come from LiteX's J2/J3 map for the core board; check them against the core board schematic before writing constraints.

| Peripheral | Daughterboard pins | K325T balls | Notes |
|---|---|---|---|
| microSD, 4-bit | J3:9-14 | dat0-3 AF22 AE22 W21 V21, cmd AF23, clk AE23 | 4.7K pull-ups on the board. The card-detect switch is pulled up but not wired to the FPGA. |
| VGA, 5-6-5 resistor DAC | J3:43-60 | R J3:56-60, G J3:50-55, B J3:45-49, HS J3:44, VS J3:43 | Matches what `system.sv` puts out. |
| Gigabit Ethernet, RTL8211EG, **GMII** | J3:15-42, J3:26 | 8-bit RX/TX, GTX J3:29 | Strapped for PHY address 1, GMII, 3.3 V I/O, 2 ns RX/TX delays, autonegotiation on. J3:26 is PHYRSTB: the FPGA must drive it high. INTB is pulled up but not wired. |
| RP2040 | GPIO0-1 on J3:7-8; GPIO2-15 and GPIO20-29 on J2:15-44 | | UART0 on GPIO28/29 = J2:16/J2:15. 12 MHz crystal, 2 MB W25Q16 flash. |
| RP2040 JTAG out (J1, 6 pins) | GPIO16-19 = TMS, TDI, TDO, TCK | | For xvc-pico (Xilinx Virtual Cable). Jumper it to the core board's JTAG header and Vivado programs the FPGA over the daughterboard's USB. |
| Pmod J10 | J2:17-24 | bank 16 | |
| Pmod J11 | J2:7-14 | bank 16 | |
| JP1 (2×9) | J2:45-60 | banks 14, 15 | 16 GPIO |

Power and USB:

- The daughterboard has no 5 V rail and no regulator. Everything on it, the RP2040 included, runs on 3.3 V from the core board (J2/J3 pins 3-4). The core board needs its own supply.
- The mini-USB (J4) is the RP2040's USB data port and powers nothing. Stock firmware is a 9600 baud USB-UART. SW1 (QCS) is the RP2040's boot select, so it reflashes over USB without risk. Firmware options: a fast USB-UART (COM1 for a Linux console), xvc-pico for JTAG, or a USB keyboard host through an OTG adapter that supplies 5 V.

Free I/O:

- The daughterboard uses almost all of the core board's I/O. The FPGA keeps 32 pins on Pmod J10, Pmod J11 and JP1, plus a 22-pin parallel link to the RP2040.
- PS/2 keyboard and mouse, I2S audio and a debug UART need about 12 pins. The RP2040 link is enough for it to act as the helper processor (loading BIOS and disk images, keyboard, menu), as the ARM chip does on MiSTer. That would also free the 24 BRAM36 of the BIOS staging ROM.
- Every one of the 32 header pins is half of a true differential pair (checked in Vivado's package data). On the Pmods the pairs run top to bottom (pins 1/7, 2/8, 3/9, 4/10); on JP1 they are neighbouring pins. One Pmod can therefore carry DVI (3 data pairs + clock, `TMDS_33`) if that bank is powered at 3.3 V; check that on the core board schematic. Check a DVI Pmod's pair layout before buying one.

What moving to the core board changes:

- DDR3 is one 16-bit MT41J128M16 (256 MB). The carrier's MIG also runs a 16-bit interface (128-bit app port at 4:1), but the pins differ, so the core board needs its own MIG configuration.
- The clock is 50 MHz on F22, as now. The core board has no USB-UART of its own; the RP2040 supplies one.
- The SD path (`sd_block_dev`, `ata_sd_host`) carries over with a new XDC. Video needs only the DAC pins. Ethernet needs an NE2000 (or similar) model in the chipset, which is new work.

## PMU workstream

A 486 has no RDTSC and no MSRs, so the counters sit outside the ISA: a small block on the chipset's I/O bus, fed by event wires from the core.

- 8 counters, 48 bits each, plus a free-running cycle counter. Each counter has an event select; there's a global freeze/clear. About 1-2K LUTs.
- Events: cycles, retired instructions, I-cache and D-cache accesses and misses, TLB misses and page walks, prefetch-queue-empty stalls, bus/DDR cycles and wait states, x87 ops, interrupts.
- The event wires come out of the CPU, so they go on a branch of the z486 submodule (the submodule is never changed in place).
- Bare-metal programs read the counters through IN/OUT. They boot as raw images in place of the BIOS, as the LED-blink firmware did, or as DOS .COM programs once FreeDOS boots from SD. Candidates: memory latency and bandwidth sweeps, branchy and straight-line loops, Dhrystone and CoreMark, and Whetstone/Linpack for x87.
