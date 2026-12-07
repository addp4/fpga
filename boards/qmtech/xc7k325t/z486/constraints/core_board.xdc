# QMTech XC7K325T core board (schematic QMTECH-XC7K325T-CORE-BOARD-V2-20211104).
# The core board's DDR3 uses the same balls as the CM4 carrier, so the MIG IP
# (ip/mig_ddr3.prj) and its pin constraints are shared.

# Configuration: 3.3 V bank 0, quad SPI flash (S25FL256L).
set_property CFGBVS                         VCCO    [current_design]
set_property CONFIG_VOLTAGE                 3.3     [current_design]
set_property BITSTREAM.CONFIG.UNUSEDPIN     PULLUP  [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH  4       [current_design]
set_property CONFIG_MODE                    SPIx4   [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE    50      [current_design]
set_property BITSTREAM.GENERAL.COMPRESS     TRUE    [current_design]

# 50 MHz oscillator (SYS_CLK_F22).
set_property -dict {PACKAGE_PIN F22 IOSTANDARD LVCMOS33} [get_ports clk_in]
create_clock -name clk_in -period 20.000 [get_ports clk_in]

# User LEDs, bank 14: D2 = J26, D3 = H26 (checked on hardware 2026-12-06 with
# two blink rates; matches LiteX). The schematic text extraction misplaces
# the LED net labels.
set_property -dict {PACKAGE_PIN J26 IOSTANDARD LVCMOS33} [get_ports {led[0]}]
set_property -dict {PACKAGE_PIN H26 IOSTANDARD LVCMOS33} [get_ports {led[1]}]
