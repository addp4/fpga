# Host link and virtual disk: design

Status: design (2026-12-09), nothing built. Builds on the PMU link
(`docs/pmu.md`, "Telemetry and host link").

## Goals

1. **A virtual hard disk that lives on the host as a file.** Testing on the
   SD card is slow to iterate on: files are hard to move onto it, it wears,
   a bug can corrupt it, and there is no easy way back to a known state.
   An image file on the PC gives copy-on-write overlays (revert by deleting
   one file), mtools access between runs, and a log of every sector.
2. **One link to the host for everything:** debug log, UART keyboard, PMU
   telemetry and the disk, over one framed byte stream.
3. **Portable.** Any FPGA board with a few free 3.3 V pins can use it. No
   dependency on the QMTech RP2040 daughterboard, the CM4 socket or a
   Raspberry Pi.
4. **Cheap, interchangeable hardware.** The fast transport is a $2
   microcontroller board (RP2040/RP2350, ESP32-S3), not a special adapter.

Not goals: replacing the SD backend (it stays, for running without a PC),
or making the PC see a real SD card (the guest sees an IDE disk either way).

## How the guest sees a disk today

The disk is abstracted in the FPGA, not in the BIOS:

```
 x86 software ── IN/OUT 1F0h-1F7h ── ide.v (z486_MiSTer) ── ata_sd_host ── sd_block_dev ── SD card
   BIOS INT 13h, DOS (through INT 13h),         ATA registers   ATA commands     block reads/writes
   Linux (own PATA driver, no BIOS)                             in RTL
```

`ata_sd_host` answers IDENTIFY ("z486 SD card"), READ/WRITE SECTORS and a
few others, and turns them into block requests on a narrow interface:

| Signal | Meaning |
|---|---|
| `cmd_valid`, `cmd_write`, `cmd_lba[31:0]`, `cmd_count[4:0]` | read or write 1-16 sectors |
| `busy`, `done` (pulse), `error` (with done) | completion |
| `buf_addr`, `buf_wdata`, `buf_we`, `buf_rdata` | 8 KB sector buffer (16 sectors × 512 B) |
| `init_done`, `init_ok` | backend ready |

That interface is the seam: **a new backend implements it, and nothing
above it changes.** BIOS, DOS and Linux keep seeing the same IDE disk.

Linux note: Linux drives the ATA registers itself (PIO, through
`pata_legacy` or the old `ide` driver) and never calls the BIOS. Whether
IRQ 14 and DMA work with `ide.v` has not been checked; check before Linux.

## Architecture

```
                 FPGA                                              host (Windows)
 ┌────────────────────────────────────────────┐
 │ ata_sd_host ─ block if ─┬─ sd_block_dev ─ SD│   (stand-alone default)
 │                         ├─ host_block_dev ──┼─┐
 │                         └─ ddr_block_dev ───┼─┼─ (RAM disk, phase 4)
 │                                            │ │
 │ debug log ─┐                               │ │
 │ keyboard ──┤                               │ │
 │ PMU ───────┼─ link_mux ─ byte stream ──────┼─┴── transport ── host_server.py
 │ disk ──────┘  (pmu_link framing)           │     (UART / SPI-MCU / JTAG)   ├ image + overlay
 └────────────────────────────────────────────┘                               ├ PMU tools
                                                                              └ console
```

Three layers, each swappable on its own:

1. **Block backend** (`host_block_dev`): implements the block interface
   by sending request frames and waiting for replies.
2. **Framing and multiplexing**: the existing `pmu_link` format (frames
   `00 <escaped payload + crc8> 00`, plain log bytes between frames), with
   new channels for the disk. The arbiter already never splits a frame.
3. **Transport**: moves bytes with a valid/ready handshake each way. It
   does not know about frames. Today the only one is the debug UART;
   `pmu_link` is split so the transport is a separate module.

## Disk protocol

New channels beside counters (10h), samples (11h), reply (12h) and command
(20h):

| Direction | Channel | Payload |
|---|---|---|
| FPGA → host | 13h disk request | `tag, op (1 read, 2 write), lba[31:0], count` + for writes `count × 512` data bytes |
| host → FPGA | 21h disk reply | `tag, status` + for reads `count × 512` data bytes |
| host → FPGA | 22h disk info | `sectors[31:0]`, model string; sent on connect and on request |

- One request outstanding at first (the ATA engine issues one command at a
  time anyway); `tag` lets a later version pipeline.
- A whole multi-sector command (up to 16 sectors, 8 KB) goes as one
  request, so the round trip is paid once per command, not per sector.
- CRC8 per frame as now. On a bad CRC or a timeout, the FPGA retries the
  request (reads are idempotent; a write is repeated with the same tag and
  the server ignores a duplicate).
- With no host connected, the backend reports no disk (or falls back to
  the SD card, a build-time choice), so the BIOS boots as it does today
  without a card.

## Host server

`tools/host/host_server.py`, one process holding the port:

- **Image + overlay.** A read-only base image and a sparse overlay file of
  changed sectors. `--reset` discards the overlay; `--commit` merges it.
  Base images stay unmodified, so every run can start from a known state.
- **File access between runs:** mtools (`mcopy`) on the merged image or
  the base, no SD shuffling.
- **Sector log:** optional trace of every request (LBA, count, time) for
  chasing corruption.
- **Shares the stream** with the PMU tools and the console: the PMU
  commands (`live`, `profile`, `bench`) and keyboard input become clients
  of the server (a local socket) instead of opening the port themselves.

## Transports

| Transport | FPGA pins | Throughput | Notes |
|---|---|---|---|
| Debug UART, FT232RL | 2 | 0.1 MB/s at 1 Mbaud, 0.3 at 3 | works today; 3 Mbaud waits for the resistor divider in place of the Schottky. Set the FTDI latency timer to 1 ms (default 16 ms costs one timer per round trip) |
| **SPI to a USB microcontroller** | 6 (one Pmod) | ~0.8-1 MB/s | **the chosen fast path**, see below |
| UART to an FT232H | 2 (4 with RTS/CTS) | up to ~1.2 MB/s | 3.3 V I/O, no diode needed. 12 Mbaud does not divide 75 MHz: pick a rate both sides make exactly, or add fractional bit timing |
| JTAG (BSCAN user chain) | none | a few MB/s bulk | every Xilinx board; needs Vivado's hw_server running; poor per-request latency |
| Ethernet | PHY | 10+ MB/s | boards with a PHY; much more logic (later, with the NE2000 work) |

Rejected for now: a Raspberry Pi over GPIO or a CM4 in the carrier's
socket (CM4 modules are scarce and expensive, and the socket ties the
design to one QMTech carrier); the daughterboard's own RP2040 (other roles
may need it, and it exists only on that board); FT232H FIFO modes (12-14
pins, EEPROM setup, a 60 MHz clock over jumper wires).

### SPI to a USB microcontroller

```
 PC ── USB full speed ── MCU (RP2040 / RP2350 / ESP32-S3) ── SPI + ATTN ── FPGA Pmod
```

- **MCU choice:** USB sets the speed. RP2040/RP2350 (TinyUSB, any device
  class, PIO) is the default; ESP32-S3 (USB OTG) is fine. ESP32-C3/C6/H2
  have only the fixed USB-Serial-JTAG block (a few hundred KB/s); classic
  ESP32 has no USB. All are USB full speed (12 Mbit/s): about 1 MB/s.
  Only the ESP32-P4 has high-speed USB, and it is not a $2 board.
- **Pins** (one Pmod, 3.3 V): SCK, MOSI, MISO, CS from the MCU (SPI
  master); ATTN from the FPGA ("I have bytes"); GND. Use more than one
  ground wire if the wires are long.
- **SPI clock:** 15-20 MHz. That is 2-2.5 MB/s raw, more than USB can
  carry, so the SPI side is never the bottleneck. Over 10-20 cm jumper
  wires 20-30 MHz is usually clean; above that, MISO's round trip (wire
  delay both ways plus the FPGA's clock-to-out) eats the half cycle.
- **FPGA side:** an SPI slave that oversamples SCK with the system clock
  (75 MHz allows ~15-18 MHz SCK). A version clocked by SCK itself, on a
  clock-capable pin with a FIFO into the system clock, reaches 30+ MHz if
  ever needed.
- **Flow:** the FPGA raises ATTN when its TX side has bytes; the MCU then
  clocks a transfer, sending any host bytes on MOSI at the same time. The
  first byte each way is a length, so both sides know how much is valid.
- **Firmware is a dumb bridge:** USB bytes to SPI and back, frame-format
  agnostic. One image serves every FPGA project using this link. Prefer a
  vendor bulk interface (WinUSB, libusb from Python) over CDC for lower
  overhead; CDC also works and needs no driver.
- **Latency:** USB full speed runs in 1 ms frames and nothing waits on a
  latency timer, so a disk round trip is ~1-2 ms.
- **Possible bonus, to test:** an RP2040/RP2350 can also be a JTAG cable
  for Vivado (Xilinx Virtual Cable, e.g. the `xvc-pico` project), so one
  board on the Pmod and JTAG header could load bitstreams too. Bitstream
  loads over USB full speed would be slow.

## Expected speed

FreeDOS boot reads roughly 1-3 MB; a small Linux root tens of MB.

| Setup | FreeDOS boot disk time (2 MB) |
|---|---|
| FT232RL, 1 Mbaud | ~20 s plus round trips |
| FT232RL, 3 Mbaud, latency timer 1 ms | ~7-10 s |
| SPI to MCU | ~2-4 s |
| DDR3 RAM disk (phase 4) | well under 1 s, after the upload |

## DDR3 RAM disk (phase 4)

The CPU can address only 128 MB (27-bit L1 tags), so the upper 128 MB of
the DDR3 is free. `ddr_block_dev` serves sectors from there at memory
speed. The host uploads the image over the fastest transport (SPI-MCU, or
JTAG through a JTAG-to-AXI master), the guest runs on it, and the host
reads it back only when asked. A crashed run never touches the master
image. Limit: images up to 128 MB; upload time (32 MB over the MCU link
~30-40 s, faster over JTAG).

## Phases

| Phase | What | Needs |
|---|---|---|
| 1 | Split `pmu_link` into framing and transport; transport = current UART. Host server owns the port; PMU tools and keyboard become its clients | host + small RTL refactor |
| 2 | Disk channels, `host_block_dev`, image + overlay in the server, over the debug UART | RTL + host |
| 3 | SPI slave transport and RP2350/RP2040 bridge firmware | RTL + MCU firmware |
| 4 | `ddr_block_dev` RAM disk, upload and read-back | RTL + host |

Build option: backend `sd | host | ddr`, with SD the default for builds
meant to run without a PC attached.

## Open questions

- IRQ 14 and DMA in `ide.v` (Linux would rather not poll PIO).
- Whether the guest needs the disk at power-on (BIOS probe) before the
  host connects: wait for the host, time out to "no disk", or fall back to
  SD.
- One USB device for everything (disk, console, PMU, JTAG) or separate
  interfaces on the same MCU.
- FT232H exact baud rates against 75 MHz, if that path is ever used.
