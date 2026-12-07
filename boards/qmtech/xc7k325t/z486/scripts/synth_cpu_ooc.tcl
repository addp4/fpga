# Out-of-context build of the z486 CPU alone on the K325T, to get real
# utilization and timing before any board integration.
# Adapted from z486 boards/kv260/scripts/build_cpu.tcl (KV260 part -> K325T).
#
# Usage (from the repo root):
#   vivado -mode batch -source scripts/synth_cpu_ooc.tcl -tclargs <x87> <mhz> [synth|impl]
#     x87   0 or 1      build without/with the x87 FPU
#     mhz   1..127      target CPU clock (100 -> 10 ns)
#     stage synth|impl  stop after synthesis, or place and route too (default impl)
# Example:
#   vivado -mode batch -source scripts/synth_cpu_ooc.tcl -tclargs 1 100 impl

source [file join [file dirname [file normalize [info script]]] env.tcl]

set enable_x87 [expr {[llength $argv] > 0 && [lindex $argv 0] eq "1"}]
set cpu_mhz    [expr {[llength $argv] > 1 ? [lindex $argv 1] : 100}]
set stage      [expr {[llength $argv] > 2 ? [lindex $argv 2] : "impl"}]

if {![string is integer -strict $cpu_mhz] || $cpu_mhz < 1 || $cpu_mhz > 127} {
    error "CPU frequency must be an integer from 1 through 127 MHz"
}
if {$stage ni {synth impl}} {
    error "stage must be synth or impl"
}

set suffix [expr {$enable_x87 ? "-x87" : ""}]
set label "cpu-ooc${suffix}-${cpu_mhz}mhz-${stage}"
if {[info exists ::env(Z486_PART)]} { append label "-$part" }
set build_dir [file join $proj_dir build $label]
file mkdir $build_dir
copy_z486_images $cpu_dir $build_dir
read_z486_sources $cpu_dir $build_dir 0

set period_ns [expr {1000.0 / double($cpu_mhz)}]
set xdc [file join $build_dir cpu_ooc.xdc]
set f [open $xdc w]
puts $f [format {create_clock -name cpu_clk -period %.6f [get_ports clk]} $period_ns]
# OOC boundary: reset is synchronised by the wrapper; I/O delays of 0 let the
# report show the CPU's own internal paths.
puts $f {set_false_path -from [get_ports reset_n]}
# All ports, so the constraints follow upstream port-list changes.
puts $f {set_input_delay -clock cpu_clk 0.0 [get_ports -filter {DIRECTION == IN && NAME != clk && NAME != reset_n}]}
puts $f {set_output_delay -clock cpu_clk 0.0 [all_outputs]}
close $f
read_xdc $xdc

cd $build_dir
synth_design -top z486 -part $part -mode out_of_context \
    -include_dirs [list $cpu_dir [file join $cpu_dir x87]] \
    -define Z486_XILINX=1 -generic "ENABLE_X87=$enable_x87" \
    -generic "CLOCK_RATE_MHZ=$cpu_mhz"
write_checkpoint -force [file join $build_dir z486_cpu_synth.dcp]
report_utilization -hierarchical -file [file join $build_dir utilization_synth.rpt]
report_timing_summary -max_paths 20 -file [file join $build_dir timing_synth.rpt]

if {$stage eq "impl"} {
    opt_design -directive Explore
    place_design -directive Explore
    phys_opt_design -directive Explore
    route_design -directive Explore

    # Save everything before post-route phys_opt: in 2026.2 that pass
    # crashes Vivado (EXCEPTION_ACCESS_VIOLATION) on this design every time,
    # so it only runs when Z486_POSTROUTE_PHYSOPT is set.
    write_checkpoint -force [file join $build_dir z486_cpu_routed.dcp]
    report_timing_summary -delay_type min_max -report_unconstrained \
        -check_timing_verbose -file [file join $build_dir timing_summary.rpt]
    report_timing -delay_type max -from [all_registers] -to [all_registers] \
        -max_paths 20 -path_type full_clock_expanded \
        -file [file join $build_dir timing_internal.rpt]
    report_utilization -hierarchical -file [file join $build_dir utilization.rpt]
    report_drc -file [file join $build_dir drc.rpt]
    log_run $proj_dir $build_dir "${label}-routed"

    if {[info exists ::env(Z486_POSTROUTE_PHYSOPT)]} {
        phys_opt_design -directive Explore
        write_checkpoint -force [file join $build_dir z486_cpu_physopt.dcp]
        report_timing_summary -delay_type min_max -report_unconstrained \
            -check_timing_verbose -file [file join $build_dir timing_summary_physopt.rpt]
        log_run $proj_dir $build_dir "${label}-physopt"
    }
} else {
    log_run $proj_dir $build_dir $label
}
