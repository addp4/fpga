# Load a bitstream into the FPGA over JTAG (volatile: lost at power-off; the
# configuration flash is not touched).
#
# Usage (from the repo root):
#   vivado -mode batch -source scripts/program_jtag.tcl -tclargs <file.bit>
#
# Only for the QMTech K325T CM4 carrier with the module socket empty, unless
# the bitstream was built for what is fitted.

if {[llength $argv] < 1} { error "usage: program_jtag.tcl <file.bit>" }
set bit [file normalize [lindex $argv 0]]
if {![file exists $bit]} { error "no such bitstream: $bit" }

open_hw_manager
connect_hw_server
open_hw_target
set dev [lindex [get_hw_devices xc7k325t*] 0]
if {$dev eq ""} { error "no xc7k325t on the JTAG chain" }
current_hw_device $dev
set_property PROGRAM.FILE $bit $dev
program_hw_devices $dev
refresh_hw_device -update_hw_probes false $dev
puts "PROGRAMMED $bit"
puts "DONE=[get_property REGISTER.CONFIG_STATUS.BIT14_DONE_PIN $dev]"
set raw [get_hw_sysmon_reg $dev 0x00]
if {[scan $raw %x code] == 1} {
    puts [format "TEMP_C %.1f" [expr {($code >> 4) * 503.975 / 4096.0 - 273.15}]]
} else {
    puts "TEMP_RAW $raw"
}
close_hw_target
