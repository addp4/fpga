## QMTech XC7K325T CM4 carrier (xc7k325tffg676-1), minimal pin set.
## Pins taken from mega65-core-k325t-cm4 src/vhdl/qmtech-k325t-cm4.xdc
## (branch radxacm3), which was checked on real hardware by that project.
## Add more pins here only from that file or the carrier schematic.
##
## Unused pins are pulled up, so nothing drives the compute-module bus.
## Never load a bitstream built for a different QMTech K325T carrier.

set_property CFGBVS                         VCCO    [current_design]
set_property CONFIG_VOLTAGE                 3.3     [current_design]
set_property BITSTREAM.CONFIG.UNUSEDPIN     PULLUP  [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH  4       [current_design]
set_property CONFIG_MODE                    SPIx4   [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE    50      [current_design]
set_property BITSTREAM.GENERAL.COMPRESS     TRUE    [current_design]

## 50 MHz oscillator
set_property -dict {PACKAGE_PIN F22 IOSTANDARD LVCMOS33} [get_ports clk_in]
create_clock -name clk_in -period 20.000 [get_ports clk_in]

## LEDs, the group of three below the FPGA. Seen on hardware 2026-12-05:
## N26 = D7. R26/P26 = D2/D3 (assumed in that order; not yet told apart).
## Active-low: drive 0 to light.
set_property -dict {PACKAGE_PIN R26 IOSTANDARD LVCMOS33} [get_ports {led[0]}]
set_property -dict {PACKAGE_PIN P26 IOSTANDARD LVCMOS33} [get_ports {led[1]}]
set_property -dict {PACKAGE_PIN N26 IOSTANDARD LVCMOS33} [get_ports {led[2]}]
## LEDs are static indicators, so their output timing is irrelevant.
set_false_path -to [get_ports {led[*]}]
