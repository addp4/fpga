# z486 on DDR3 (CM4 carrier)

Step 5 of the bring-up plan: the CPU's RAM moves from a 64 KB block RAM to
the board's 256 MB DDR3. ROM, COM1 and the POST port stay on chip. This
first version has no L2. A block-RAM-sized L2 comes later, once this works.

```mermaid
flowchart TB
    osc["50 MHz oscillator (F22)"] --> mmcm["MMCM"]
    mmcm -- "75 MHz cpu_clk" --> cpu
    mmcm -- "200 MHz sys_clk" --> mig

    subgraph cpu_dom ["cpu_clk 75 MHz"]
        cpu["z486 CPU"] --> dec["Bus decode (z486_uart_soc)"]
        dec --> rom["ROM 64 KB BRAM<br/>F0000 and FFFF0000"]
        dec --> com1["COM1 at 3F8h<br/>J13 → FT232 → COM3"]
        dec --> post["POST port 80h → LEDs"]
        dec --> adp["CPU → mem0 adapter (new)<br/>bursts, 128-bit line reads"]
        adp --> br["z486_ddr_axi_bridge (from z486_XL)<br/>L2_ENABLE=0, memory_base=0"]
    end

    br -- "AXI4 128-bit, ID 1 bit" --> cc["AXI clock converter<br/>75 → 100 MHz, ID 1 → 4 bits"]

    subgraph mig_dom ["ui_clk 100 MHz"]
        mig["MIG mig_ddr3<br/>AXI4 128-bit, 28-bit address"]
    end

    cc --> mig
    mig <--> ddr["DDR3 MT41K128M16<br/>256 MB, x16, 800 MT/s"]

    classDef new fill:#FAECE7,stroke:#993C1D,color:#712B13
    classDef ip fill:#E1F5EE,stroke:#0F6E56,color:#085041
    class adp new
    class cc,mig,mmcm ip
```

Coral is new RTL for this step. Teal is Xilinx IP or primitives.

## Notes

- RAM below 1 MB, except the ROM window, goes to DDR3. So does everything
  above 1 MB, up to 128 MB. That's the CPU's limit: z486's L1 caches tag
  only 27 physical address bits (`PHYS_ADDR_BITS`), so higher addresses
  alias in the cache. The first build decoded all 256 MB. On hardware, the
  soak's write to 0x080F01A0 overwrote the cached copy of its own loop at
  F000:01A0. The upper 128 MB of DDR3 is free for other uses.
- The bridge's DMA port (`mem1`) and 64-bit `aux` port are tied off for now.
- The bridge's AXI master has a 1-bit ID and a 40-bit address. The MIG takes a
  4-bit ID and a 28-bit address, so the ID is padded with zeros and the upper
  address bits are dropped. RAM therefore aliases every 256 MB.
- The bridge issues single beats of 4 or 16 bytes. The MIG is generated
  without narrow-burst support, so the top level sends every beat full width
  (AxSIZE = 16 bytes) at a 16-byte-aligned address. Write strobes still pick
  the bytes, and the bridge selects the 32-bit read lane itself.
- The "adapter" is just decode in `z486_uart_soc` (`EXT_RAM = 1`). With
  `LINE_WRAP = 0` (the default), the CPU's L1 issues only aligned 4-word line
  fills (`line_read`) and single-word accesses. The bridge serves a line fill
  as one 128-bit beat on `line_dout`.
- `cache_invalidate` is tied low: there's no L2 yet.
- Files: `rtl/cm4_cpu_ddr3_top.sv`, `rtl/z486_uart_soc.sv`,
  `scripts/build_cm4_cpu_ddr3.tcl`, `scripts/axi_cc.tcl`, `firmware/ddr3.asm`.
