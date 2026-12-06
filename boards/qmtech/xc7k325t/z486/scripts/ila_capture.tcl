# Program a bitstream with its debug probes, arm the bus ILA to trigger on
# "stuck" (rising), wait for it and save the samples as CSV.
#
# Usage: vivado -mode batch -source scripts/ila_capture.tcl -tclargs <file.bit> <out.csv> [timeout_s] [trigger]
#   trigger  stuck (default): "stuck" rising, 7900 samples before it
#            addr_ge:HHHHHHHH: a bus request (mem_valid) at or above that
#            byte address, 100 samples before it
#            qaddr_ge:HHHHHHHH: like addr_ge, storing only accepted requests
#            any:SECONDS: wait that long after programming, then trigger on
#            any bus request (mem_valid), 4000 samples before it
# The probes file is <file>.ltx beside the bitstream.

set bit [file normalize [lindex $argv 0]]
set csv [file normalize [lindex $argv 1]]
set timeout_s [expr {[llength $argv] > 2 ? [lindex $argv 2] : 300}]
set trigger [expr {[llength $argv] > 3 ? [lindex $argv 3] : "stuck"}]
set ltx [file rootname $bit].ltx

open_hw_manager
connect_hw_server
open_hw_target
set dev [lindex [get_hw_devices xc7k325t*] 0]
current_hw_device $dev
set_property PROGRAM.FILE $bit $dev
set_property PROBES.FILE $ltx $dev
set_property FULL_PROBES.FILE $ltx $dev
program_hw_devices $dev
refresh_hw_device $dev
puts "PROGRAMMED $bit"

set ila [lindex [get_hw_ilas -of_objects $dev] 0]
# Net names change in synthesis; probe4 ("stuck") is the only 1-bit probe.
foreach p [get_hw_probes -of_objects $ila] {
    puts "probe $p width [get_property WIDTH $p]"
}
set stuck [get_hw_probes -of_objects $ila -filter {WIDTH == 1}]
set ctrl  [get_hw_probes -of_objects $ila -filter {WIDTH == 18}]
set addr  [get_hw_probes -of_objects $ila -filter {WIDTH == 32}]
if {[string match "any:*" $trigger]} {
    after [expr {[string range $trigger 4 end] * 1000}]
    set_property TRIGGER_COMPARE_VALUE "eq18'bXXXXXXXXXXXXXXXXX1" $ctrl
    set_property CONTROL.TRIGGER_POSITION 4000 $ila
    puts "trigger: any mem_valid"
} elseif {[string match "qaddr_ge:*" $trigger]} {
    # Same as addr_ge, but store only accepted requests (valid && ready).
    set ge [string range $trigger 9 end]
    set_property TRIGGER_COMPARE_VALUE "gteq32'h$ge" $addr
    set_property TRIGGER_COMPARE_VALUE "eq18'bXXXXXXXXXXXXXXX1X1" $ctrl
    set_property CONTROL.TRIGGER_CONDITION AND $ila
    set_property CONTROL.CAPTURE_MODE BASIC $ila
    set_property CAPTURE_COMPARE_VALUE "eq18'bXXXXXXXXXXXXXXX1X1" $ctrl
    set_property CONTROL.TRIGGER_POSITION 10 $ila
    puts "trigger: accepted request at or above 0x$ge, accepts only"
} elseif {[string match "addr_ge:*" $trigger]} {
    set ge [string range $trigger 8 end]
    set_property TRIGGER_COMPARE_VALUE "gteq32'h$ge" $addr
    set_property TRIGGER_COMPARE_VALUE "eq18'bXXXXXXXXXXXXXXXXX1" $ctrl
    set_property CONTROL.TRIGGER_CONDITION AND $ila
    set_property CONTROL.TRIGGER_POSITION 100 $ila
    puts "trigger: mem_valid && mem_addr >= 0x$ge"
} else {
    set_property TRIGGER_COMPARE_VALUE eq1'bR $stuck
    set_property CONTROL.TRIGGER_POSITION 7900 $ila
    puts "trigger: stuck rising ($stuck)"
}
set_property CONTROL.DATA_DEPTH 8192 $ila
run_hw_ila $ila
puts "ARMED"
if {[catch {wait_on_hw_ila -timeout [expr {($timeout_s + 59) / 60}] $ila} msg]} {
    puts "NO TRIGGER: $msg"
    exit 1
}
puts "STATUS [get_property STATUS.CORE_STATUS $ila] samples=[get_property STATUS.SAMPLE_COUNT $ila] window=[get_property STATUS.WINDOW_COUNT $ila]"
set data [upload_hw_ila_data $ila]
puts "UPLOADED $data"
write_hw_ila_data -force [file rootname $csv].ila $data
write_hw_ila_data -force -csv_file $csv $data
puts "SAVED $csv"
