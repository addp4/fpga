# Debug log UART on core-board header U5 (bank 16, 3.3 V from the core board):
#   U5 pin 5 = A8 = FPGA TX  -> adapter RXD
#   U5 pin 6 = A9 = FPGA RX  <- adapter TXD
#   U5 pin 3/4 = GND
# With the RP2040 daughterboard fitted, the same balls are its Pmod B pin 1
# (A8) and pin 7 (A9). Use a 3.3 V adapter. The FT232RL here idles its TX at
# 3.7 V: put a Schottky in series (cathode toward the adapter) and a pull-up
# from A9 to 3V3, as on the carrier's J13. Keep PULLUP on A9.
set_property -dict {PACKAGE_PIN A8 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports uart_tx]
set_property -dict {PACKAGE_PIN A9 IOSTANDARD LVCMOS33 PULLUP TRUE}       [get_ports uart_rx]
