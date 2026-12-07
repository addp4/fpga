# z486 PC chipset on the QMTech XC7K325T boards

The z486-pc chipset (`system.sv` from z486_MiSTer `src/`) runs with its RAM
in DDR3, on the CM4 carrier and on the core board with the RP2040
daughterboard (`build_pc.tcl ... cm4|core`). On the core board it boots
FreeDOS from the SD card, shows VGA on a monitor and takes keys typed on
the debug UART. No sound yet. The diagram shows the CM4 carrier build.

```mermaid
flowchart TB
    osc["50 MHz oscillator"] --> mmcm["MMCM"]
    mmcm -- "75 MHz clk_sys" --> pc
    mmcm -- "200 MHz" --> mig

    subgraph sys_dom ["clk_sys 75 MHz"]
        pre["bios_preload (new)<br/>ROM window from BRAM"] -- "aux, before reset" --> br
        pc["system.sv (z486-pc)<br/>CPU, PIC, PIT, RTC, 8042, DMA, IDE, VGA"]
        pc -- "ext_mem0 CPU / ext_mem1 DMA / ddram aux" --> br["cm4_ddr3_mem<br/>z486_ddr_axi_bridge, L2 off"]
        kbd["ps2_kbd_responder (new)<br/>keyless keyboard"] <--> pc
        pc -- "port 0x402, watchdog, POST codes" --> log["debug log FIFO 4 KB"]
        log --> tx["UART TX 115200<br/>J13 → COM3"]
    end

    br --> cc["AXI clock converter"] --> mig["MIG, ui_clk 100 MHz"] <--> ddr["DDR3 256 MB"]

    classDef new fill:#FAECE7,stroke:#993C1D,color:#712B13
    classDef ip fill:#E1F5EE,stroke:#0F6E56,color:#085041
    class pre,kbd new
    class cc,mig,mmcm ip
```

## Boot

1. The MIG calibrates. `bios_preload` then writes the 256 KB ROM window
   (VGA BIOS at 0xC0000, zeros, PC BIOS at 0xF0000) into DDR3 at 0x300C0000
   through the bridge's aux port. This is where MiSTer's HPS stages it.
2. `system.sv` leaves reset. Its boot FSM copies the window into guest RAM
   at 0xC0000 and into the mirror at 0x00FC0000, then releases the CPU.
3. The BIOS POSTs. With no disk, it ends at `FATAL: No bootable device.`
   The chipset watchdog then reports the halt (`Z386 STALL ... E=00000C10`).

## Debug log (J13, COM3)

- Banner on every PC reset.
- Bytes the BIOS writes to I/O port 0x402, and the chipset watchdog's
  messages.
- Each new POST code (port 0x80) as `<xx>`.
- The BIOS console. This Bochs BIOS build sends all its messages, panics
  included, only through INT 10h. The build patches its teletype helper at
  F000:0673 to write to port 0x402 instead. The patch touches only the hex
  file generated in `build/`, and only if the original bytes match. Set
  `Z486_BIOS_NOPATCH` once there is video.

Typical log:

```
z486 PC on QMTech XC7K325T
<00><77>Bochs BIOS - build: 06/02/26  Options: eltorito
Booting from Hard Disk...
Boot failed: could not read the boot disk
FATAL: No bootable device.
```

## Disk (SD card on J12)

A Digilent PmodMicroSD in J12 is the primary master hard disk. The whole
card is the disk: write a raw image to it (dd, Win32 Disk Imager, Rufus in
DD mode). The card must be SDHC or SDXC (4 GB and up): `driver_sd` does not
handle standard-capacity cards. The board's own microSD slot (J9) is wired
to the CM4 socket, not the FPGA.

- `rtl/sd_block_dev.sv`: the chipset's native 4-bit SD driver
  (`src/soc/driver_sd`, from ao486) in the 25 MHz domain, so the card clock
  is 12.5 MHz. The driver has no slow identification phase; ao486 ran it at
  15 MHz. There is an 8 KB sector buffer between the domains, and XPM
  handshakes carry commands and results.
- `rtl/ata_sd_host.sv`: answers IDE0's requests on `system.sv`'s management
  bus, as Main_MiSTer does on MiSTer. Its commands follow z486_MiSTer's
  Verilator host model (`verilator/ide_hps.cpp`): IDENTIFY, READ/WRITE
  SECTORS, INITIALIZE DEVICE PARAMETERS, RECALIBRATE and READ VERIFY.
  Anything else is aborted. Reads fetch up to 16 sectors ahead.
- Probe at power-up: card init, then sector 0. The disk size is the largest
  partition end in the MBR, or 504 MB without a valid MBR, since the driver
  can't read the card's capacity. Geometry is 16 heads × 63 sectors. The PC
  stays in reset until the probe ends.
- Log: `[SD nnnnnnnn]` (size in sectors, hex), `[SD none]` or
  `[SD init error]` after the banner. Also `{cc}` for each ATA command
  other than read or write, and `{!}` for an SD error.
- Test: `sim/run_tb_ata.sh` runs the host against the real `ide.v`.
- First disk: `freedos.img` from z486_MiSTer `verilator/freedos.zip`
  (32 MB, one FAT16 partition, 16×63 geometry).

## Notes

- Without a keyboard, `keyboard_init` panics (`Keyboard error`).
  `ps2_kbd_responder` uses the chipset's `z486_ps2_device`. It answers
  commands the way the Verilator model does (0xFF → FA AA, 0xF2 → FA AB 83,
  ...). Its `key_data`/`key_we` port takes set-2 scancodes.
- Keyboard from a terminal: `uart_keyboard` turns bytes received on the
  debug UART into key presses. Printable ASCII maps to the US-layout key
  (with Shift); CR is Enter (LF ignored), BS/DEL Backspace, TAB Tab,
  Ctrl-A..Z Ctrl+letter, ESC [ A-D the arrows, a lone ESC Escape. It pushes
  one whole key at a time while the PS/2 device is idle (`key_ready`). Open
  COM3 at 115200 8N1 in a terminal (PuTTY, Tera Term) to type and read the
  log at once.
- Video (core board + daughterboard): `system.sv`'s VGA on clk_sys, its
  pixel enable averaging the mode's dot clock, into the 5-6-5 resistor DAC.
  HSYNC is negative; VSYNC is positive for 400-line frames (text mode, 13h)
  and negative for 480-line ones, chosen by counting lines per frame, so
  monitors recognise 720x400. Build with `Z486_BIOS_NOPATCH` to put the
  BIOS's own messages on screen instead of the log.
- Tied off: the HPS management bus and disk images (`img_*`), the PS/2
  mouse, MIDI, joystick and sound. `ram_size` = 128 MB, the CPU's limit.
- Two chipset files clash with others by module name. `soc/ide_hps.v`
  defines a second `ide` (`backend.qip` uses `ide.v`), so the build skips
  it. opl3 has its own `reset_sync`, so `pc_top` writes out its own
  reset synchronizer.
- The BIOS images are not in this repository. The build reads them from
  `Z486_ROM_DIR` or `z486_MiSTer/verilator` (boot0.rom, boot1.rom).
- Files: `rtl/pc_top.sv`, `rtl/bios_preload.sv`, `rtl/uart_keyboard.sv`,
  `rtl/ps2_kbd_responder.sv`, `rtl/cm4_ddr3_mem.sv` (shared with the CPU
  DDR3 build), `scripts/build_pc.tcl`.
