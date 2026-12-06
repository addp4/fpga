## J12: SD card Pmod, Digilent PmodMicroSD order, driven as a native 4-bit SD
## bus (driver_sd). Pins as measured in the MEGA65 port of this carrier
## (mega65-core-k325t-cm4 src/vhdl/qmtech-k325t-cm4.xdc, where it ran in SPI
## mode): 1=DAT3 2=CMD 3=DAT0 4=CLK 7=DAT1 8=DAT2 9=CD (low = card present).
## Pull-ups on CMD and DAT, which the card drives open-drain style at times.
set_property -dict {PACKAGE_PIN F23 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW}             [get_ports sd_clk]
set_property -dict {PACKAGE_PIN D23 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW PULLUP TRUE} [get_ports sd_cmd]
set_property -dict {PACKAGE_PIN D25 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW PULLUP TRUE} [get_ports {sd_dat[0]}]
set_property -dict {PACKAGE_PIN E22 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW PULLUP TRUE} [get_ports {sd_dat[1]}]
set_property -dict {PACKAGE_PIN D24 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW PULLUP TRUE} [get_ports {sd_dat[2]}]
set_property -dict {PACKAGE_PIN E21 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW PULLUP TRUE} [get_ports {sd_dat[3]}]
set_property -dict {PACKAGE_PIN E25 IOSTANDARD LVCMOS33 PULLUP TRUE}                   [get_ports sd_cd_n]
