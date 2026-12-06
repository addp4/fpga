# Bitstream for the CM4 carrier: DDR3 memory controller + AXI memory tester
# over all 256 MB, no CPU. See rtl/cm4_ddr3_test_top.sv for the LED meanings.
#
# Usage (from the project folder):
#   vivado -mode batch -source scripts/build_cm4_ddr3_test.tcl

source [file join [file dirname [file normalize [info script]]] env.tcl]
source [file join $proj_dir scripts mig.tcl]

set label "cm4-ddr3-test"
set build_dir [file join $proj_dir build $label]
file mkdir $build_dir

create_project -in_memory -part $part
add_mig_ddr3 $proj_dir
read_verilog -sv [list \
    [file join $proj_dir rtl axi_mem_tester.sv] \
    [file join $proj_dir rtl cm4_ddr3_test_top.sv]]
read_xdc [file join $proj_dir constraints cm4_carrier.xdc]

cd $build_dir
synth_design -top cm4_ddr3_test_top -part $part
report_utilization -file [file join $build_dir utilization_synth.rpt]

opt_design
place_design
phys_opt_design
route_design
write_checkpoint -force [file join $build_dir routed.dcp]

report_timing_summary -delay_type min_max -check_timing_verbose \
    -file [file join $build_dir timing_summary.rpt]
report_utilization -file [file join $build_dir utilization.rpt]
report_clock_utilization -file [file join $build_dir clocks.rpt]
report_clock_interaction -file [file join $build_dir clock_interaction.rpt]
report_drc -file [file join $build_dir drc.rpt]
report_io -file [file join $build_dir io.rpt]
log_run $proj_dir $build_dir $label

set bit [file join $build_dir cm4_ddr3_test.bit]
file delete -force $bit
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
if {($wns < 0 || $whs < 0) && ![info exists ::env(Z486_ALLOW_TIMING_FAIL)]} {
    error "timing not met (WNS=$wns WHS=$whs): no bitstream written"
}
write_bitstream -force $bit
