# Shared settings for every build script. Source this first.
#
# CPU sources come from the z486 CPU repo checked out as a submodule of
# z486_MiSTer. Our fork (z486_k325t, branch k325t: PMU event port and later
# CPU changes) is preferred; pc_top needs its cpu_perf_ev port. Override with
# the Z486_CPU_DIR environment variable to try another checkout.

set proj_dir [file normalize [file join [file dirname [info script]] ..]]

if {[info exists ::env(Z486_CPU_DIR)]} {
    set cpu_dir [file normalize $::env(Z486_CPU_DIR)]
} else {
    # Look for a checkout beside this repo or any parent folder
    # (D:/git/z486_k325t next to D:/git/fpga), the fork first.
    set cpu_dir ""
    foreach repo {z486_k325t z486_MiSTer} {
        set dir $proj_dir
        while {1} {
            set try [file join $dir $repo src z486]
            if {[file exists [file join $try z486.sv]]} { set cpu_dir $try; break }
            set parent [file dirname $dir]
            if {$parent eq $dir} break
            set dir $parent
        }
        if {$cpu_dir ne ""} break
    }
}
if {![file exists [file join $cpu_dir z486.sv]]} {
    error "z486 CPU sources not found at $cpu_dir (set Z486_CPU_DIR)"
}

# QMTech XC7K325T boards: core board and CM4 carrier both use -1 speed grade.
set part xc7k325tffg676-1
# Z486_PART overrides it for fit and timing studies on other parts (OOC only).
if {[info exists ::env(Z486_PART)]} { set part $::env(Z486_PART) }

# Windows Vivado defaults to 2 threads; synth_design uses at most 4 of these.
set_param general.maxThreads 8

# Read the z486 CPU RTL in manifest order. boards/common/* entries are the
# demo SoC; pass include_demo 1 to keep them.
#
# Vivado workaround: a file that sets `default_nettype none and declares ports
# as "input logic" (no net type) is an error under IEEE 1800, which Vivado
# enforces and Quartus/Verilator don't. Such files are read from a copy in
# <build_dir>/patched_rtl with only the `default_nettype none line removed.
proc read_z486_sources {cpu_dir build_dir {include_demo 0}} {
    set patch_dir [file join $build_dir patched_rtl]
    set manifest [open [file join $cpu_dir boards common rtl_sources.f] r]
    while {[gets $manifest line] >= 0} {
        set line [string trim $line]
        if {$line eq "" || [string match "#*" $line]} { continue }
        if {!$include_demo && [string match "boards/common/*" $line]} { continue }
        set src [file join $cpu_dir $line]
        set f [open $src r]
        set text [read $f]
        close $f
        if {[regexp -line {^\s*`default_nettype\s+none\s*$} $text]} {
            file mkdir $patch_dir
            set dst [file join $patch_dir [file tail $src]]
            regsub -all -line {^\s*`default_nettype\s+none\s*$} $text \
                {// `default_nettype none removed for Vivado (z486_k325t env.tcl)} text
            set f [open $dst w]
            fconfigure $f -translation lf
            puts -nonewline $f $text
            close $f
            puts "INFO: z486_k325t: read $line from patched copy (default_nettype none removed)"
            set src $dst
        }
        read_verilog -sv $src
    }
    close $manifest
}

# Microcode and PLA images are loaded by $readmemh relative to the run dir.
proc copy_z486_images {cpu_dir build_dir} {
    foreach image [list \
            [file join $cpu_dir ucode.hex] \
            [file join $cpu_dir pla_entry_rom.hex] \
            [file join $cpu_dir pla_group_entry.hex] \
            [file join $cpu_dir x87 x87_ucode.mem]] {
        file copy -force $image [file join $build_dir [file tail $image]]
    }
}

# Assemble a 16-bit x86 firmware source to a 64 KB image (<name>.bin) and a
# hex file for $readmemh (<name>.hex, one little-endian DWORD per line, as
# upstream boards/firmware/build.sh makes with od). Extra nasm arguments
# (e.g. -DLOOP_DELAY=100) can follow.
# nasm is found via $NASM, PATH, or the per-user location winget installs to.
proc build_firmware {asm build_dir name args} {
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
    set bin [file join $build_dir $name.bin]
    if {[catch {exec $nasm -f bin {*}$args -o $bin $asm} msg]} {
        error "nasm failed: $msg"
    }
    if {[file size $bin] != 65536} {
        error "firmware image is [file size $bin] bytes, expected 65536"
    }
    set in [open $bin rb]
    set data [read $in]
    close $in
    set out [open [file join $build_dir $name.hex] w]
    fconfigure $out -translation lf
    for {set i 0} {$i < 65536} {incr i 4} {
        binary scan $data @${i}iu word
        puts $out [format %08x $word]
    }
    close $out
}

# Append one line per run to reports/runs.log so progress survives sessions.
proc log_run {proj_dir build_dir label} {
    set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
    set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
    # Commit of the repo, with -dirty if this project folder has uncommitted
    # changes (runs.log itself excluded, since every run appends to it).
    set commit "nogit"
    catch {
        set commit [string trim [exec git -C $proj_dir rev-parse --short HEAD]]
        set changes [exec git -C $proj_dir status --porcelain -- . ":(exclude)reports/runs.log"]
        if {[string trim $changes] ne ""} { append commit "-dirty" }
    }
    set log [open [file join $proj_dir reports runs.log] a]
    fconfigure $log -translation lf
    puts $log [format "%s  %-28s vivado=%s commit=%s WNS=%s WHS=%s dir=%s" \
        [clock format [clock seconds] -format "%Y-%m-%d %H:%M"] $label \
        [version -short] $commit $wns $whs [file tail $build_dir]]
    close $log
}
