# VGA on the QMTech RP2040 daughterboard: 5-6-5 resistor DAC (1k/2k networks),
# syncs through 100 ohm (polarity set per mode in pc_top). Nets J3_IO43..60 (DB_FPGA V5 schematic); bit order
# (index 0 = LSB) from LiteX's qmtech extension, not yet checked on a screen.
# Banks 12/13, VCCO from the daughterboard.
set_property -dict {PACKAGE_PIN W26 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports vga_hs]
set_property -dict {PACKAGE_PIN W25 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports vga_vs]
set_property -dict {PACKAGE_PIN P23 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_r[0]}]
set_property -dict {PACKAGE_PIN P25 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_r[1]}]
set_property -dict {PACKAGE_PIN N26 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_r[2]}]
set_property -dict {PACKAGE_PIN N23 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_r[3]}]
set_property -dict {PACKAGE_PIN M26 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_r[4]}]
set_property -dict {PACKAGE_PIN T22 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_g[0]}]
set_property -dict {PACKAGE_PIN U25 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_g[1]}]
set_property -dict {PACKAGE_PIN R22 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_g[2]}]
set_property -dict {PACKAGE_PIN T23 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_g[3]}]
set_property -dict {PACKAGE_PIN R23 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_g[4]}]
set_property -dict {PACKAGE_PIN R25 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_g[5]}]
set_property -dict {PACKAGE_PIN V26 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_b[0]}]
set_property -dict {PACKAGE_PIN U26 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_b[1]}]
set_property -dict {PACKAGE_PIN V24 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_b[2]}]
set_property -dict {PACKAGE_PIN V23 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_b[3]}]
set_property -dict {PACKAGE_PIN U24 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports {vga_b[4]}]
