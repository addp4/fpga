## Debug UART on the CM4 carrier's J13 header (3.3 V bank 14), wired to a
## 3.3 V USB-serial adapter (FT232RL on this bench; COM3 on the build PC).
##   J13 pin 1 (A24) = FPGA TX -> adapter RX
##   J13 pin 2 (B26) = FPGA RX <- adapter TX
##   J13 pin 5       = GND
## J13 carries the joystick Pmod in the MEGA65 build; we don't use that here.
## Read this file only in designs that have the uart_tx/uart_rx ports.

set_property -dict {PACKAGE_PIN A24 IOSTANDARD LVCMOS33 DRIVE 8 SLEW SLOW} [get_ports uart_tx]
set_property -dict {PACKAGE_PIN B26 IOSTANDARD LVCMOS33 PULLUP TRUE}       [get_ports uart_rx]
## No timing exceptions: both ports are asynchronous (rx has a two-flop
## synchronizer in RTL), so they are left unconstrained and show up only as
## "no input/output delay" in check_timing.
