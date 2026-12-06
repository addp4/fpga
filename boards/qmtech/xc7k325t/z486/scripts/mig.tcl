# DDR3 memory controller (MIG 7 series) for the CM4 carrier, generated from
# ip/mig_ddr3.prj. Only the .prj is tracked; the generated IP lives in build/.
#
# ip/mig_ddr3.prj is derived from mega65-core-k325t-cm4
# src/vhdl/qmtech-k325t-cm4_mig_ddr3.prj (commit f223aaa, hardware-tested):
# same pins, timing and 400 MHz / 4:1 settings; changed to an AXI4 slave
# (128-bit data, 28-bit address, 4-bit ID), module name mig_ddr3, and XADC
# enabled so the controller does its own temperature compensation.
#
# Interface summary: sys_clk_i = 200 MHz from a BUFG (No Buffer; also the
# IDELAYCTRL reference), sys_rst active low, ui_clk = 100 MHz.
#
# Source this from a build script after env.tcl, with an in-memory project
# open, then call add_mig_ddr3.

proc add_mig_ddr3 {proj_dir} {
    set ip_dir [file join $proj_dir build ip]
    set xci [file join $ip_dir mig_ddr3 mig_ddr3.xci]
    if {![file exists $xci]} {
        file mkdir $ip_dir
        create_ip -name mig_7series -vendor xilinx.com -library ip \
            -module_name mig_ddr3 -dir $ip_dir
        set prj [file join $ip_dir mig_ddr3 mig_ddr3.prj]
        file copy -force [file join $proj_dir ip mig_ddr3.prj] $prj
        set_property CONFIG.XML_INPUT_FILE [file normalize $prj] [get_ips mig_ddr3]
        # Synthesize the IP as part of the design, not as a separate OOC run.
        set_property generate_synth_checkpoint false [get_files $xci]
        generate_target all [get_ips mig_ddr3]
    } else {
        read_ip $xci
        set_property generate_synth_checkpoint false [get_files $xci]
        generate_target all [get_ips mig_ddr3]
    }
    return $xci
}
