# Bitstream for the CM4 carrier: z486 with its RAM in the 256 MB DDR3 (through
# z486_XL's z486_ddr_axi_bridge, L2 off, and an AXI clock converter to the
# MIG), 64 KB firmware ROM and COM1 on J13, running firmware/ddr3.asm.
#
# Usage (from the project folder):
#   vivado -mode batch -source scripts/build_cm4_cpu_ddr3.tcl -tclargs [mhz] [x87] [nasm defines...]
#     mhz  50, 75, 80 or 100 (default 75)
#     x87  0 or 1 (default 0)
#
# The bridge comes from a z486_XL checkout beside this repo (D:/git/z486_XL),
# or from Z486_XL_DIR.

source [file join [file dirname [file normalize [info script]]] env.tcl]
source [file join $proj_dir scripts mig.tcl]
source [file join $proj_dir scripts axi_cc.tcl]
source [file join $proj_dir scripts ila.tcl]

# Z486_ILA set: add the bus-debug ILA (scripts/ila.tcl) and write a .ltx.
set with_ila [info exists ::env(Z486_ILA)]

set cpu_mhz    [expr {[llength $argv] > 0 ? [lindex $argv 0] : 75}]
set enable_x87 [expr {[llength $argv] > 1 && [lindex $argv 1] eq "1"}]
set nasm_args  [lrange $argv 2 end]

# CLKOUT0_DIVIDE_F from a 600 MHz VCO (CLKOUT1 / 3 = 200 MHz for the MIG).
array set divide {50 12.0 75 8.0 80 7.5 100 6.0}
if {![info exists divide($cpu_mhz)]} {
    error "CPU clock must be one of [lsort -integer [array names divide]] MHz"
}

if {[info exists ::env(Z486_XL_DIR)]} {
    set xl_dir [file normalize $::env(Z486_XL_DIR)]
} else {
    set xl_dir ""
    set dir $proj_dir
    while {1} {
        set try [file join $dir z486_XL]
        if {[file exists [file join $try platform kv260 rtl z486_ddr_axi_bridge.sv]]} {
            set xl_dir $try; break
        }
        set parent [file dirname $dir]
        if {$parent eq $dir} break
        set dir $parent
    }
}
set bridge_src [file join $xl_dir platform kv260 rtl z486_ddr_axi_bridge.sv]
if {![file exists $bridge_src]} {
    error "z486_ddr_axi_bridge.sv not found under $xl_dir (set Z486_XL_DIR)"
}

set suffix [expr {$enable_x87 ? "-x87" : ""}]
if {$with_ila} { append suffix "-ila" }
set label "cm4-cpu-ddr3${suffix}-${cpu_mhz}mhz"
set build_dir [file join $proj_dir build $label]
file mkdir $build_dir
copy_z486_images $cpu_dir $build_dir
build_firmware [file join $proj_dir firmware ddr3.asm] $build_dir ddr3 {*}$nasm_args

create_project -in_memory -part $part
add_mig_ddr3 $proj_dir
add_axi_cc $proj_dir
set defines [list Z486_XILINX=1]
if {$with_ila} { add_ila $proj_dir; lappend defines Z486_DEBUG_ILA=1 }
read_z486_sources $cpu_dir $build_dir 1
read_verilog -sv [list \
    $bridge_src \
    [file join $proj_dir rtl uart.sv] \
    [file join $proj_dir rtl z486_uart_soc.sv] \
    [file join $proj_dir rtl cm4_ddr3_mem.sv] \
    [file join $proj_dir rtl cm4_cpu_ddr3_top.sv]]
read_xdc [file join $proj_dir constraints cm4_carrier.xdc]
read_xdc [file join $proj_dir constraints cm4_uart_j13.xdc]

cd $build_dir
synth_design -top cm4_cpu_ddr3_top -part $part \
    -include_dirs [list $cpu_dir [file join $cpu_dir x87]] \
    -verilog_define $defines \
    -generic "CPU_MHZ=$cpu_mhz" \
    -generic "CLKOUT_DIVIDE=$divide($cpu_mhz)" \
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
report_clock_utilization -file [file join $build_dir clocks.rpt]
report_clock_interaction -file [file join $build_dir clock_interaction.rpt]
report_cdc -file [file join $build_dir cdc.rpt]
report_drc -file [file join $build_dir drc.rpt]
log_run $proj_dir $build_dir $label

set bit [file join $build_dir cm4_cpu_ddr3.bit]
file delete -force $bit
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
if {($wns < 0 || $whs < 0) && ![info exists ::env(Z486_ALLOW_TIMING_FAIL)]} {
    error "timing not met (WNS=$wns WHS=$whs): no bitstream written"
}
write_bitstream -force $bit
if {$with_ila} { write_debug_probes -force [file join $build_dir cm4_cpu_ddr3.ltx] }
