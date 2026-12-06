// DDR3 bring-up on the QMTech XC7K325T CM4 carrier: MIG (AXI4, 128-bit,
// ui_clk 100 MHz) plus axi_mem_tester sweeping all 256 MB. No CPU.
//
// Clocks: 50 MHz oscillator -> MMCM -> 200 MHz (MIG system + IDELAY
// reference clock). The MIG makes ui_clk = 100 MHz from it.
//
// LEDs are read by blinking, not by on/off, so their polarity doesn't matter:
//   D7 (led[2])  blinks fast (~6 Hz) while DDR3 calibrates; steady once
//                calibration is complete
//   D2 (led[0])  changes state at the end of every full 256 MB write+read
//                pass (about once per second)
//   D3 (led[1])  steady = no errors so far; blinks fast (~6 Hz) after any
//                data mismatch or AXI error response

module cm4_ddr3_test_top (
    input  logic        clk_in,          // 50 MHz, F22
    output logic [2:0]  led,

    inout  wire  [15:0] ddr3_dq,
    inout  wire  [1:0]  ddr3_dqs_n,
    inout  wire  [1:0]  ddr3_dqs_p,
    output wire  [13:0] ddr3_addr,
    output wire  [2:0]  ddr3_ba,
    output wire         ddr3_ras_n,
    output wire         ddr3_cas_n,
    output wire         ddr3_we_n,
    output wire         ddr3_reset_n,
    output wire  [0:0]  ddr3_ck_p,
    output wire  [0:0]  ddr3_ck_n,
    output wire  [0:0]  ddr3_cke,
    output wire  [1:0]  ddr3_dm,
    output wire  [0:0]  ddr3_odt
);

// ---------------------------------------------------------------- 200 MHz
logic clkfb, clkfb_buf, clk200_mmcm, clk200, locked;

MMCME2_BASE #(
    .CLKIN1_PERIOD    (20.0),
    .DIVCLK_DIVIDE    (1),
    .CLKFBOUT_MULT_F  (20.0),          // VCO 1000 MHz
    .CLKOUT0_DIVIDE_F (5.0)            // 200 MHz
) mmcm (
    .CLKIN1   (clk_in),
    .CLKFBIN  (clkfb_buf),
    .CLKFBOUT (clkfb),
    .CLKOUT0  (clk200_mmcm),
    .LOCKED   (locked),
    .RST      (1'b0),
    .PWRDWN   (1'b0),
    .CLKFBOUTB(), .CLKOUT0B(), .CLKOUT1(), .CLKOUT1B(), .CLKOUT2(),
    .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6()
);

BUFG fb_buf  (.I(clkfb),       .O(clkfb_buf));
BUFG clk_buf (.I(clk200_mmcm), .O(clk200));

// ---------------------------------------------------------------- MIG
logic ui_clk, ui_clk_sync_rst, init_calib_complete;
logic aresetn;

localparam int ADDR_W = 28, DATA_W = 128, ID_W = 4;

logic [ID_W-1:0]     awid, bid, arid, rid;
logic [ADDR_W-1:0]   awaddr, araddr;
logic [7:0]          awlen, arlen;
logic [2:0]          awsize, arsize, awprot, arprot;
logic [1:0]          awburst, arburst, bresp, rresp;
logic                awlock, arlock;
logic [3:0]          awcache, arcache, awqos, arqos;
logic                awvalid, awready, wvalid, wready, wlast;
logic                bvalid, bready, arvalid, arready, rvalid, rready, rlast;
logic [DATA_W-1:0]   wdata, rdata;
logic [DATA_W/8-1:0] wstrb;

always_ff @(posedge ui_clk)
    aresetn <= !ui_clk_sync_rst;

mig_ddr3 mig (
    .ddr3_addr          (ddr3_addr),
    .ddr3_ba            (ddr3_ba),
    .ddr3_cas_n         (ddr3_cas_n),
    .ddr3_ck_n          (ddr3_ck_n),
    .ddr3_ck_p          (ddr3_ck_p),
    .ddr3_cke           (ddr3_cke),
    .ddr3_ras_n         (ddr3_ras_n),
    .ddr3_reset_n       (ddr3_reset_n),
    .ddr3_we_n          (ddr3_we_n),
    .ddr3_dq            (ddr3_dq),
    .ddr3_dqs_n         (ddr3_dqs_n),
    .ddr3_dqs_p         (ddr3_dqs_p),
    .ddr3_dm            (ddr3_dm),
    .ddr3_odt           (ddr3_odt),
    .init_calib_complete(init_calib_complete),
    .ui_clk             (ui_clk),
    .ui_clk_sync_rst    (ui_clk_sync_rst),
    .mmcm_locked        (),
    .aresetn            (aresetn),
    .app_sr_req         (1'b0),
    .app_ref_req        (1'b0),
    .app_zq_req         (1'b0),
    .app_sr_active      (),
    .app_ref_ack        (),
    .app_zq_ack         (),
    .s_axi_awid         (awid),
    .s_axi_awaddr       (awaddr),
    .s_axi_awlen        (awlen),
    .s_axi_awsize       (awsize),
    .s_axi_awburst      (awburst),
    .s_axi_awlock       (awlock),
    .s_axi_awcache      (awcache),
    .s_axi_awprot       (awprot),
    .s_axi_awqos        (awqos),
    .s_axi_awvalid      (awvalid),
    .s_axi_awready      (awready),
    .s_axi_wdata        (wdata),
    .s_axi_wstrb        (wstrb),
    .s_axi_wlast        (wlast),
    .s_axi_wvalid       (wvalid),
    .s_axi_wready       (wready),
    .s_axi_bid          (bid),
    .s_axi_bresp        (bresp),
    .s_axi_bvalid       (bvalid),
    .s_axi_bready       (bready),
    .s_axi_arid         (arid),
    .s_axi_araddr       (araddr),
    .s_axi_arlen        (arlen),
    .s_axi_arsize       (arsize),
    .s_axi_arburst      (arburst),
    .s_axi_arlock       (arlock),
    .s_axi_arcache      (arcache),
    .s_axi_arprot       (arprot),
    .s_axi_arqos        (arqos),
    .s_axi_arvalid      (arvalid),
    .s_axi_arready      (arready),
    .s_axi_rid          (rid),
    .s_axi_rdata        (rdata),
    .s_axi_rresp        (rresp),
    .s_axi_rlast        (rlast),
    .s_axi_rvalid       (rvalid),
    .s_axi_rready       (rready),
    .sys_clk_i          (clk200),
    .sys_rst            (locked)       // active low
);

// ---------------------------------------------------------------- tester
logic        tester_rst;
logic [31:0] pass_count, error_count;
logic        data_error, resp_error, reading;
logic [ADDR_W-1:0] first_err_addr;

always_ff @(posedge ui_clk)
    tester_rst <= ui_clk_sync_rst || !init_calib_complete;

axi_mem_tester #(
    .ADDR_W(ADDR_W), .DATA_W(DATA_W), .ID_W(ID_W), .BURST_BEATS(16)
) tester (
    .clk(ui_clk), .rst(tester_rst),
    .awid, .awaddr, .awlen, .awsize, .awburst, .awlock, .awcache, .awprot,
    .awqos, .awvalid, .awready,
    .wdata, .wstrb, .wlast, .wvalid, .wready,
    .bid, .bresp, .bvalid, .bready,
    .arid, .araddr, .arlen, .arsize, .arburst, .arlock, .arcache, .arprot,
    .arqos, .arvalid, .arready,
    .rid, .rdata, .rresp, .rlast, .rvalid, .rready,
    .pass_count, .error_count, .data_error, .resp_error, .reading,
    .first_err_addr
);

// ---------------------------------------------------------------- LEDs
// Status bits cross from ui_clk into clk200 through two-flop synchronizers,
// so the LEDs keep working even if the MIG never produces ui_clk.
(* ASYNC_REG = "TRUE" *) logic [1:0] calib_s, pass_s, err_s;
always_ff @(posedge clk200) begin
    calib_s <= {calib_s[0], init_calib_complete};
    pass_s  <= {pass_s[0],  pass_count[0]};
    err_s   <= {err_s[0],   data_error || resp_error};
end

logic [24:0] blink;                    // bit 24: ~6 Hz at 200 MHz
always_ff @(posedge clk200)
    blink <= blink + 1'b1;

assign led[2] = calib_s[1] ? 1'b1 : blink[24];
assign led[0] = pass_s[1];
assign led[1] = err_s[1]   ? blink[24] : 1'b1;

endmodule
