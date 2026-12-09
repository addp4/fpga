# Bitstream for the z486-pc chipset (z486_MiSTer src/system.sv) on a QMTech
# XC7K325T board, with its RAM in DDR3 through z486_XL's bridge, the BIOS staged
# into DDR3 at configuration (rtl/bios_preload.sv), the BIOS debug log on a
# UART, and an SD card as the IDE hard disk.
#   cm4   CM4 carrier: log on J13, SD card Pmod on J12, no video
#   core  core board + RP2040 daughterboard: log on core-board U5 pins 5/6
#         (FT232RL; daughterboard Pmod B), SD socket and VGA on the
#         daughterboard
#
# Usage (from the project folder):
#   vivado -mode batch -source scripts/build_pc.tcl -tclargs [mhz] [x87] [board]
#     mhz    50, 75, 80 or 100 (default 75)
#     x87    0 or 1 (default 0)
#     board  cm4 or core (default cm4)
#   Z486_DEBUG_BAUD  debug UART baud rate (default 1000000; 3000000, the
#                    FT232RL's maximum, once RX has a resistor divider)
#
# BIOS images are not in this repository. They are read from Z486_ROM_DIR, or
# from z486_MiSTer/verilator (boot0.rom = 64 KB PC BIOS, boot1.rom = 32 KB VGA
# BIOS), and turned into hex files in the build folder.

source [file join [file dirname [file normalize [info script]]] env.tcl]
source [file join $proj_dir scripts mig.tcl]
source [file join $proj_dir scripts axi_cc.tcl]

set cpu_mhz    [expr {[llength $argv] > 0 ? [lindex $argv 0] : 75}]
set enable_x87 [expr {[llength $argv] > 1 && [lindex $argv 1] eq "1"}]
set board      [expr {[llength $argv] > 2 ? [lindex $argv 2] : "cm4"}]
if {$board ni {cm4 core}} { error "board must be cm4 or core" }

array set divide {50 12.0 75 8.0 80 7.5 100 6.0}
if {![info exists divide($cpu_mhz)]} {
    error "CPU clock must be one of [lsort -integer [array names divide]] MHz"
}

# Chipset sources: the parent of the CPU folder (z486_MiSTer/src).
set pc_src [file dirname $cpu_dir]
if {![file exists [file join $pc_src system.sv]]} {
    error "system.sv not found in $pc_src"
}
if {[info exists ::env(Z486_ROM_DIR)]} {
    set rom_dir [file normalize $::env(Z486_ROM_DIR)]
} else {
    set rom_dir [file join [file dirname $pc_src] verilator]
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

set label "${board}-pc[expr {$enable_x87 ? {-x87} : {}}]-${cpu_mhz}mhz"
set build_dir [file join $proj_dir build $label]
file mkdir $build_dir
copy_z486_images $cpu_dir $build_dir

# ROM image -> hex, one 64-bit little-endian word per line.
# patches: list of {offset original_hex new_hex}, applied only when the
# original bytes match.
proc rom_to_hex64 {rom hex size {patches {}}} {
    if {![file exists $rom]} { error "BIOS image $rom not found (set Z486_ROM_DIR)" }
    if {[file size $rom] != $size} {
        error "$rom is [file size $rom] bytes, expected $size"
    }
    set in [open $rom rb]
    set data [read $in]
    close $in
    foreach p $patches {
        lassign $p offset old new
        set offset [expr {$offset + 0}]
        set old_bin [binary format H* $old]
        set new_bin [binary format H* $new]
        if {[string range $data $offset [expr {$offset + [string length $old_bin] - 1}]] ne $old_bin} {
            puts "WARNING: z486_k325t: [file tail $rom] patch at [format %04X $offset] skipped: bytes differ"
            continue
        }
        set data [string replace $data $offset [expr {$offset + [string length $new_bin] - 1}] $new_bin]
        puts "INFO: z486_k325t: [file tail $rom] patched at [format %04X $offset]"
    }
    set out [open $hex w]
    fconfigure $out -translation lf
    for {set i 0} {$i < $size} {incr i 8} {
        binary scan $data @${i}iuiu lo hi
        puts $out [format %08x%08x $hi $lo]
    }
    close $out
}
rom_to_hex64 [file join $rom_dir boot1.rom] [file join $build_dir boot1.hex] 32768
# Debug console, until there is video: the Bochs BIOS prints all its messages
# (panics included) through one teletype helper at F000:0673, which calls
# INT 10h. The patch makes it write the character to I/O port 0x402 instead
# (system.sv's debug port, logged on J13). Z486_BIOS_NOPATCH leaves it alone.
#   push bp / mov bp,sp / push bx / mov ah,0Eh / mov al,[bp+4] / xor bx,bx /
#   int 10h / pop bx / pop bp / ret
# becomes
#   push bp / mov bp,sp / push dx / mov al,[bp+4] / mov dx,0402h / out dx,al /
#   pop dx / pop bp / ret / nop / nop
set debug_baud 1000000
if {[info exists ::env(Z486_DEBUG_BAUD)]} { set debug_baud $::env(Z486_DEBUG_BAUD) }
puts "Debug UART: $debug_baud baud"

set bios_patches {}
if {![info exists ::env(Z486_BIOS_NOPATCH)]} {
    lappend bios_patches {0x0673 5589e553b40e8a460431dbcd105b5dc3 5589e5528a4604ba0204ee5a5dc39090}
}
rom_to_hex64 [file join $rom_dir boot0.rom] [file join $build_dir boot0.hex] 65536 $bios_patches

# Chipset files, as z486_XL's KV260 build collects them, minus the CPU (read
# from its manifest), Voodoo, simulation models, SDRAM backends and
# ide_hps.v (a second 'ide' module; backend.qip uses ide.v). Packages
# go first; `default_nettype none is removed the same way as for the CPU.
proc collect_pc_tree {dir} {
    set out {}
    foreach path [lsort [glob -nocomplain -directory $dir *]] {
        set tail [file tail $path]
        if {[file isdirectory $path]} {
            if {[lsearch -exact {.Xil boards scripts tests zsst z486 voodoo} $tail] < 0} {
                lappend out {*}[collect_pc_tree $path]
            }
        } elseif {[lsearch -exact {sdram_sim.v saa1099.sv ide_hps.v sdram.v sdram_x2_wrapper.sv split_sdram_backend.sv} $tail] >= 0} {
            continue
        } elseif {[file extension $path] in {.sv .v}} {
            lappend out $path
        }
    }
    return $out
}
proc read_patched {src build_dir} {
    set f [open $src r]
    set text [read $f]
    close $f
    if {[regexp -line {^\s*`default_nettype\s+none\s*$} $text]} {
        set patch_dir [file join $build_dir patched_pc]
        file mkdir $patch_dir
        set dst [file join $patch_dir [file tail $src]]
        regsub -all -line {^\s*`default_nettype\s+none\s*$} $text \
            {// `default_nettype none removed for Vivado (z486_k325t)} text
        set f [open $dst w]
        fconfigure $f -translation lf
        puts -nonewline $f $text
        close $f
        set src $dst
    }
    read_verilog -sv $src
}

create_project -in_memory -part $part
add_mig_ddr3 $proj_dir
add_axi_cc $proj_dir
read_z486_sources $cpu_dir $build_dir 0

set pc_files [collect_pc_tree $pc_src]
set pkgs [lsearch -all -inline -glob $pc_files *_pkg.sv]
set rest [lsearch -all -inline -not -glob $pc_files *_pkg.sv]
foreach src [concat $pkgs $rest] { read_patched $src $build_dir }

read_verilog -sv [list \
    $bridge_src \
    [file join $proj_dir rtl uart.sv] \
    [file join $proj_dir rtl pmu pmu_pkg.sv] \
    [file join $proj_dir rtl pmu pmu_core.sv] \
    [file join $proj_dir rtl pmu pmu_link.sv] \
    [file join $proj_dir rtl pmu pmu_board_events.sv] \
    [file join $proj_dir rtl cm4_ddr3_mem.sv] \
    [file join $proj_dir rtl bios_preload.sv] \
    [file join $proj_dir rtl ps2_kbd_responder.sv] \
    [file join $proj_dir rtl uart_keyboard.sv] \
    [file join $proj_dir rtl sd_block_dev.sv] \
    [file join $proj_dir rtl ata_sd_host.sv] \
    [file join $proj_dir rtl pc_top.sv]]
set defines [list Z486_XILINX=1]
if {$board eq "cm4"} {
    read_xdc [file join $proj_dir constraints cm4_carrier.xdc]
    read_xdc [file join $proj_dir constraints cm4_uart_j13.xdc]
    read_xdc [file join $proj_dir constraints cm4_sd_j12.xdc]
} else {
    lappend defines Z486_CORE_DB=1
    read_xdc [file join $proj_dir constraints core_board.xdc]
    read_xdc [file join $proj_dir constraints core_uart_u5.xdc]
    read_xdc [file join $proj_dir constraints db_sd.xdc]
    read_xdc [file join $proj_dir constraints db_vga.xdc]
}

cd $build_dir
synth_design -top pc_top -part $part \
    -include_dirs [list $pc_src $cpu_dir [file join $cpu_dir x87]] \
    -verilog_define $defines \
    -generic "SYS_FREQ=[expr {$cpu_mhz * 1000000}]" \
    -generic "CLKOUT_DIVIDE=$divide($cpu_mhz)" \
    -generic "ENABLE_X87=$enable_x87" \
    -generic "DEBUG_BAUD=$debug_baud"
report_utilization -file [file join $build_dir utilization_synth.rpt]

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

set bit [file join $build_dir pc.bit]
file delete -force $bit
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
if {($wns < 0 || $whs < 0) && ![info exists ::env(Z486_ALLOW_TIMING_FAIL)]} {
    error "timing not met (WNS=$wns WHS=$whs): no bitstream written"
}
write_bitstream -force $bit
