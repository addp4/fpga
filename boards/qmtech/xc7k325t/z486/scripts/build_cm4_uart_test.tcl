# UART wiring test, no CPU: CM4 carrier (J13) or core board (U5 pins 5/6 =
# RP2040 daughterboard Pmod J11 pins 1/7).
# Prints a banner once a second at 115200 8N1 and echoes received bytes.
#
# Usage (from the project folder):
#   vivado -mode batch -source scripts/build_cm4_uart_test.tcl [-tclargs cm4|core]

source [file join [file dirname [file normalize [info script]]] env.tcl]

set board [expr {[llength $argv] > 0 ? [lindex $argv 0] : "cm4"}]
if {$board ni {cm4 core}} { error "board must be cm4 or core" }
set label "${board}-uart-test"
set build_dir [file join $proj_dir build $label]
file mkdir $build_dir

read_verilog -sv [list \
    [file join $proj_dir rtl uart.sv] \
    [file join $proj_dir rtl cm4_uart_test_top.sv]]
set defines {}
if {$board eq "cm4"} {
    read_xdc [file join $proj_dir constraints cm4_carrier.xdc]
    read_xdc [file join $proj_dir constraints cm4_uart_j13.xdc]
} else {
    lappend defines Z486_CORE_DB=1
    read_xdc [file join $proj_dir constraints core_board.xdc]
    read_xdc [file join $proj_dir constraints core_uart_u5.xdc]
}

cd $build_dir
synth_design -top cm4_uart_test_top -part $part -verilog_define $defines
opt_design
place_design
route_design
write_checkpoint -force [file join $build_dir routed.dcp]

report_timing_summary -delay_type min_max -check_timing_verbose \
    -file [file join $build_dir timing_summary.rpt]
report_utilization -file [file join $build_dir utilization.rpt]
report_drc -file [file join $build_dir drc.rpt]
log_run $proj_dir $build_dir $label

set bit [file join $build_dir uart_test.bit]
file delete -force $bit
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
if {($wns < 0 || $whs < 0) && ![info exists ::env(Z486_ALLOW_TIMING_FAIL)]} {
    error "timing not met (WNS=$wns WHS=$whs): no bitstream written"
}
write_bitstream -force $bit
