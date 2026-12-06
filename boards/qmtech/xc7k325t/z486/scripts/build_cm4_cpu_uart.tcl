# Bitstream for the CM4 carrier: z486 with 64 KB RAM, 64 KB firmware ROM and
# COM1 on J13, running firmware/hello.asm (prints over the UART at 115200).
#
# Usage (from the project folder):
#   vivado -mode batch -source scripts/build_cm4_cpu_uart.tcl -tclargs [mhz] [x87] [nasm defines...]
#     mhz  50, 75, 80 or 100 (default 75)
#     x87  0 or 1 (default 0)
#     e.g. -tclargs 75 0 -DLOOP_DELAY=1000000

source [file join [file dirname [file normalize [info script]]] env.tcl]

set cpu_mhz    [expr {[llength $argv] > 0 ? [lindex $argv 0] : 75}]
set enable_x87 [expr {[llength $argv] > 1 && [lindex $argv 1] eq "1"}]
set nasm_args  [lrange $argv 2 end]

# {CLKFBOUT_MULT_F CLKOUT0_DIVIDE_F} from 50 MHz, VCO within 600-1200 MHz.
array set mmcm {50 {20.0 20.0} 75 {15.0 10.0} 80 {20.0 12.5} 100 {20.0 10.0}}
if {![info exists mmcm($cpu_mhz)]} {
    error "CPU clock must be one of [lsort -integer [array names mmcm]] MHz"
}

set suffix [expr {$enable_x87 ? "-x87" : ""}]
set label "cm4-cpu-uart${suffix}-${cpu_mhz}mhz"
set build_dir [file join $proj_dir build $label]
file mkdir $build_dir
copy_z486_images $cpu_dir $build_dir
build_firmware [file join $proj_dir firmware hello.asm] $build_dir hello {*}$nasm_args

read_z486_sources $cpu_dir $build_dir 1
read_verilog -sv [list \
    [file join $proj_dir rtl uart.sv] \
    [file join $proj_dir rtl z486_uart_soc.sv] \
    [file join $proj_dir rtl cm4_cpu_uart_top.sv]]
read_xdc [file join $proj_dir constraints cm4_carrier.xdc]
read_xdc [file join $proj_dir constraints cm4_uart_j13.xdc]

cd $build_dir
synth_design -top cm4_cpu_uart_top -part $part \
    -include_dirs [list $cpu_dir [file join $cpu_dir x87]] \
    -define Z486_XILINX=1 \
    -generic "CPU_MHZ=$cpu_mhz" \
    -generic "CLKFBOUT_MULT=[lindex $mmcm($cpu_mhz) 0]" \
    -generic "CLKOUT_DIVIDE=[lindex $mmcm($cpu_mhz) 1]" \
    -generic "ENABLE_X87=$enable_x87"
report_utilization -file [file join $build_dir utilization_synth.rpt]

# Explore directives; no post-route phys_opt (crashes Vivado 2026.2 here).
opt_design -directive Explore
place_design -directive Explore
phys_opt_design -directive Explore
route_design -directive Explore
write_checkpoint -force [file join $build_dir routed.dcp]

report_timing_summary -delay_type min_max -check_timing_verbose \
    -file [file join $build_dir timing_summary.rpt]
report_utilization -file [file join $build_dir utilization.rpt]
report_drc -file [file join $build_dir drc.rpt]
log_run $proj_dir $build_dir $label

set bit [file join $build_dir cm4_cpu_uart.bit]
file delete -force $bit
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
if {($wns < 0 || $whs < 0) && ![info exists ::env(Z486_ALLOW_TIMING_FAIL)]} {
    error "timing not met (WNS=$wns WHS=$whs): no bitstream written"
}
write_bitstream -force $bit
