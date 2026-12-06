# Debug ILA for cm4_cpu_ddr3_top (built when Z486_ILA is set): watches the
# CPU <-> z486_ddr_axi_bridge handshakes and the bridge's AXI master in the
# CPU clock domain. Generated into build/ip; nothing generated is tracked.
#
#   probe0 [17:0] control bits (see the top level, ila_ctrl)
#   probe1 [31:0] mem_addr
#   probe2 [15:0] bridge request_count[15:0]
#   probe3 [7:0]  bridge response_error_count[7:0]
#   probe4 [0:0]  stuck: no bus progress for 1024 cycles with work pending

proc add_ila {proj_dir} {
    set ip_dir [file join $proj_dir build ip]
    set name ila_bridge
    set xci [file join $ip_dir $name $name.xci]
    if {![file exists $xci]} {
        file mkdir $ip_dir
        create_ip -name ila -vendor xilinx.com -library ip \
            -module_name $name -dir $ip_dir
        set_property -dict [list \
            CONFIG.C_NUM_OF_PROBES  5 \
            CONFIG.C_DATA_DEPTH     8192 \
            CONFIG.C_PROBE0_WIDTH   18 \
            CONFIG.C_PROBE1_WIDTH   32 \
            CONFIG.C_PROBE2_WIDTH   16 \
            CONFIG.C_PROBE3_WIDTH   8 \
            CONFIG.C_PROBE4_WIDTH   1 \
            CONFIG.C_EN_STRG_QUAL   1 \
            CONFIG.C_ADV_TRIGGER    false \
            ] [get_ips $name]
    } else {
        read_ip $xci
    }
    set_property generate_synth_checkpoint false [get_files $xci]
    generate_target all [get_ips $name]
    return $xci
}
