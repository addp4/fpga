# AXI4 clock converter between the CPU clock (z486_ddr_axi_bridge master) and
# the MIG's 100 MHz ui_clk. Asynchronous mode: 75 and 100 MHz have no integer
# ratio. Generated into build/ip; nothing generated is tracked.
#
# Shape matches the bridge's master after the top level trims it: 28-bit
# address (the MIG's), 128-bit data, 1-bit ID (padded to the MIG's 4 bits).
# The IP brings its own CDC constraints (scoped to the IP).
#
# Source this from a build script after env.tcl, with an in-memory project
# open, then call add_axi_cc.

proc add_axi_cc {proj_dir} {
    set ip_dir [file join $proj_dir build ip]
    set name axi_cc_cpu_mig
    set xci [file join $ip_dir $name $name.xci]
    if {![file exists $xci]} {
        file mkdir $ip_dir
        create_ip -name axi_clock_converter -vendor xilinx.com -library ip \
            -module_name $name -dir $ip_dir
        set_property -dict [list \
            CONFIG.PROTOCOL        AXI4 \
            CONFIG.READ_WRITE_MODE READ_WRITE \
            CONFIG.ADDR_WIDTH      28 \
            CONFIG.DATA_WIDTH      128 \
            CONFIG.ID_WIDTH        1 \
            CONFIG.ACLK_ASYNC      1 \
            ] [get_ips $name]
    } else {
        read_ip $xci
    }
    set_property generate_synth_checkpoint false [get_files $xci]
    generate_target all [get_ips $name]
    return $xci
}
