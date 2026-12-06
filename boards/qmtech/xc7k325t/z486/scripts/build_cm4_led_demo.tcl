# Full bitstream for the CM4 carrier: z486 running the x86 LED-blink firmware.
#
# Usage (from the repo root):
#   vivado -mode batch -source scripts/build_cm4_led_demo.tcl -tclargs [mhz] [x87]
#     mhz  CPU clock: 50, 75, 80 or 100. Default 50, the safe first bring-up
#          value. The CPU alone routes at ~77 MHz on this -1 part.
#     x87  0 or 1 (default 0)
#
# Needs nasm (https://www.nasm.us): found via $NASM, PATH or
# %LOCALAPPDATA%/bin/NASM (winget install NASM.NASM).

source [file join [file dirname [file normalize [info script]]] env.tcl]

set cpu_mhz    [expr {[llength $argv] > 0 ? [lindex $argv 0] : 50}]
set enable_x87 [expr {[llength $argv] > 1 && [lindex $argv 1] eq "1"}]

# MMCM settings per CPU clock: {CLKFBOUT_MULT_F CLKOUT0_DIVIDE_F} from the
# 50 MHz oscillator, keeping the VCO in the -1 range (600-1200 MHz).
array set divide {50 {20.0 20.0} 75 {15.0 10.0} 80 {20.0 12.5} 100 {20.0 10.0}}
if {![info exists divide($cpu_mhz)]} {
    error "CPU clock must be one of [lsort -integer [array names divide]] MHz"
}

set suffix [expr {$enable_x87 ? "-x87" : ""}]
set label "cm4-led-demo${suffix}-${cpu_mhz}mhz"
set build_dir [file join $proj_dir build $label]
file mkdir $build_dir
copy_z486_images $cpu_dir $build_dir

# Assemble blink.asm to a 64 KB image, then write one little-endian DWORD per
# line, as the upstream boards/firmware/build.sh does with od.
set asm [file join $cpu_dir boards firmware blink.asm]
set bin [file join $build_dir blink.bin]
# nasm: $NASM, else PATH, else the per-user location winget installs to.
set nasm ""
if {[info exists ::env(NASM)]} {
    set nasm $::env(NASM)
} elseif {[auto_execok nasm] ne ""} {
    set nasm [lindex [auto_execok nasm] 0]
} elseif {[info exists ::env(LOCALAPPDATA)] &&
          [file exists [file join $::env(LOCALAPPDATA) bin NASM nasm.exe]]} {
    set nasm [file join $::env(LOCALAPPDATA) bin NASM nasm.exe]
} else {
    error "nasm not found: install it, put it on PATH or set NASM"
}
if {[catch {exec $nasm -f bin -o $bin $asm} msg]} {
    error "nasm failed: $msg"
}
if {[file size $bin] != 65536} {
    error "firmware image is [file size $bin] bytes, expected 65536"
}
set in [open $bin rb]
set data [read $in]
close $in
set out [open [file join $build_dir blink.hex] w]
fconfigure $out -translation lf
for {set i 0} {$i < 65536} {incr i 4} {
    binary scan $data @${i}iu word
    puts $out [format %08x $word]
}
close $out

read_z486_sources $cpu_dir $build_dir 1
read_verilog -sv [file join $proj_dir rtl cm4_led_demo_top.sv]
read_xdc [file join $proj_dir constraints cm4_carrier.xdc]

cd $build_dir
synth_design -top cm4_led_demo_top -part $part \
    -include_dirs [list $cpu_dir [file join $cpu_dir x87]] \
    -define Z486_XILINX=1 \
    -generic "CPU_MHZ=$cpu_mhz" \
    -generic "CLKFBOUT_MULT=[lindex $divide($cpu_mhz) 0]" \
    -generic "CLKOUT_DIVIDE=[lindex $divide($cpu_mhz) 1]" \
    -generic "ENABLE_X87=$enable_x87"
report_utilization -file [file join $build_dir utilization_synth.rpt]

# Explore directives: default ones missed 75 MHz by 0.19 ns. No post-route
# phys_opt: it crashes Vivado 2026.2 on this CPU (see CLAUDE.md).
opt_design -directive Explore
place_design -directive Explore
phys_opt_design -directive Explore
route_design -directive Explore
write_checkpoint -force [file join $build_dir routed.dcp]

report_timing_summary -delay_type min_max -check_timing_verbose \
    -file [file join $build_dir timing_summary.rpt]
report_utilization -file [file join $build_dir utilization.rpt]
report_clock_utilization -file [file join $build_dir clocks.rpt]
report_drc -file [file join $build_dir drc.rpt]
log_run $proj_dir $build_dir $label

# A bitstream that fails timing may work on the bench and fail later, so
# don't write one unless Z486_ALLOW_TIMING_FAIL is set.
set bit [file join $build_dir cm4_led_demo.bit]
file delete -force $bit
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
if {($wns < 0 || $whs < 0) && ![info exists ::env(Z486_ALLOW_TIMING_FAIL)]} {
    error "timing not met (WNS=$wns WHS=$whs): no bitstream written"
}
write_bitstream -force $bit
