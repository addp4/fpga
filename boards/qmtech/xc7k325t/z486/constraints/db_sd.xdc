# microSD socket J9 on the QMTech RP2040 daughterboard (DB_FPGA V5 schematic,
# nets J3_IO9..14; balls from the core board's U4 header, which LiteX's
# qmtech_xc7k325t platform numbers the same way). Bank 12, whose VCCO comes
# from the daughterboard. 4.7k pull-ups on the board; card detect is not wired
# to the FPGA.
set_property -dict {PACKAGE_PIN AE23 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW}             [get_ports sd_clk]
set_property -dict {PACKAGE_PIN AF23 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW PULLUP TRUE} [get_ports sd_cmd]
set_property -dict {PACKAGE_PIN AF22 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW PULLUP TRUE} [get_ports {sd_dat[0]}]
set_property -dict {PACKAGE_PIN AE22 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW PULLUP TRUE} [get_ports {sd_dat[1]}]
set_property -dict {PACKAGE_PIN W21  IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW PULLUP TRUE} [get_ports {sd_dat[2]}]
set_property -dict {PACKAGE_PIN V21  IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW PULLUP TRUE} [get_ports {sd_dat[3]}]
