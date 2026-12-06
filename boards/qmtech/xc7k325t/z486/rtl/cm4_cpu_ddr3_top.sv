// z486 on the CM4 carrier with its RAM in DDR3: z486_uart_soc (EXT_RAM = 1)
// running firmware/ddr3.asm, COM1 on J13 (115200 8N1).
//
//   z486 (cpu_clk) -> z486_uart_soc decode -> z486_ddr_axi_bridge mem0
//   (L2 off) -> AXI clock converter -> MIG mig_ddr3 (ui_clk 100 MHz) -> DDR3
//
// See docs/ddr3_integration.md for the diagram.
//
// Clocks: one MMCM from the 50 MHz oscillator, VCO 600 MHz:
//   CLKOUT0 = CPU clock (600 / CLKOUT_DIVIDE: 75 MHz at 8.0)
//   CLKOUT1 = 200 MHz MIG system and IDELAY reference clock
// The CPU is held in reset until the MIG finishes calibration.
//
// LEDs (active-low):
//   D7 (led[2])  blinks fast (~6 Hz) while DDR3 calibrates; afterwards a
//                heartbeat, 2^26 CPU clocks per period (0.89 s at 75 MHz)
//   D2 (led[0])  POST code bit 0
//   D3 (led[1])  blinks fast if the CPU triple-faults; else POST code bit 1

module cm4_cpu_ddr3_top #(
    parameter [6:0] CPU_MHZ       = 7'd75,
    parameter real  CLKOUT_DIVIDE = 8.0,
    parameter       ENABLE_X87    = 1'b0
) (
    input  logic        clk_in,     // 50 MHz, F22
    output logic [2:0]  led,
    output logic        uart_tx,
    input  logic        uart_rx,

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

// ---------------------------------------------------------------- clocks
logic clkfb, clkfb_buf, cpu_mmcm, clk200_mmcm, cpu_clk, clk200, locked;

MMCME2_BASE #(
    .CLKIN1_PERIOD    (20.0),
    .DIVCLK_DIVIDE    (1),
    .CLKFBOUT_MULT_F  (12.0),          // VCO 600 MHz
    .CLKOUT0_DIVIDE_F (CLKOUT_DIVIDE), // CPU
    .CLKOUT1_DIVIDE   (3)              // 200 MHz
) mmcm (
    .CLKIN1   (clk_in),
    .CLKFBIN  (clkfb_buf),
    .CLKFBOUT (clkfb),
    .CLKOUT0  (cpu_mmcm),
    .CLKOUT1  (clk200_mmcm),
    .LOCKED   (locked),
    .RST      (1'b0),
    .PWRDWN   (1'b0),
    .CLKFBOUTB(), .CLKOUT0B(), .CLKOUT1B(), .CLKOUT2(), .CLKOUT2B(),
    .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6()
);

BUFG fb_buf  (.I(clkfb),       .O(clkfb_buf));
BUFG cpu_buf (.I(cpu_mmcm),    .O(cpu_clk));
BUFG ref_buf (.I(clk200_mmcm), .O(clk200));

// ---------------------------------------------------------------- resets
logic ui_clk, ui_clk_sync_rst, init_calib_complete;
logic ui_aresetn;
always_ff @(posedge ui_clk)
    ui_aresetn <= !ui_clk_sync_rst;

// Calibration status crosses from ui_clk with Xilinx's CDC macro, which
// carries its own constraint on the first flop (no project-level exception).
logic calib_cpu;
xpm_cdc_single #(.DEST_SYNC_FF(3), .SRC_INPUT_REG(0)) calib_to_cpu (
    .src_clk(1'b0), .src_in(init_calib_complete),
    .dest_clk(cpu_clk), .dest_out(calib_cpu));

logic cpu_reset_n;
reset_sync reset_release (.clk(cpu_clk), .arst_n(locked && calib_cpu),
                          .reset_n(cpu_reset_n));

// ---------------------------------------------------------------- SoC
logic [7:0]   post_code;
logic         triple_fault;
logic         mem_valid, mem_write, mem_line_read, mem_ready;
logic [31:0]  mem_addr, mem_din, mem_dout;
logic [3:0]   mem_be;
logic         mem_resp_valid, mem_line_resp_valid;
logic [127:0] mem_line_dout;

z486_uart_soc #(
    .CLOCK_RATE_MHZ   (CPU_MHZ),
    .ENABLE_X87       (ENABLE_X87),
    .FIRMWARE_HEX     ("ddr3.hex"),
    .UART_CLKS_PER_BIT((int'(CPU_MHZ) * 1_000_000 + 57_600) / 115_200),
    .EXT_RAM          (1'b1)
) soc (
    .clk         (cpu_clk),
    .reset_n     (cpu_reset_n),
    .post_code   (post_code),
    .uart_tx     (uart_tx),
    .uart_rx     (uart_rx),
    .triple_fault(triple_fault),
    .dbg_cs      (),
    .dbg_eip     (),
    .mem_valid, .mem_write, .mem_addr, .mem_din, .mem_be, .mem_line_read,
    .mem_ready, .mem_dout, .mem_resp_valid, .mem_line_dout,
    .mem_line_resp_valid
);

// ---------------------------------------------------------------- bridge
// Bridge AXI master (cpu_clk): 40-bit address, 1-bit ID.
logic [0:0]   b_awid, b_bid, b_arid, b_rid;
logic [39:0]  b_awaddr, b_araddr;
logic [7:0]   b_awlen, b_arlen;
logic [2:0]   b_awsize, b_arsize, b_awprot, b_arprot;
logic [1:0]   b_awburst, b_arburst, b_bresp, b_rresp;
logic         b_awlock, b_arlock;
logic [3:0]   b_awcache, b_arcache, b_awqos, b_arqos;
logic         b_awvalid, b_awready, b_wvalid, b_wready, b_wlast;
logic         b_bvalid, b_bready, b_arvalid, b_arready, b_rvalid, b_rready, b_rlast;
logic [127:0] b_wdata, b_rdata;
logic [15:0]  b_wstrb;

logic [31:0]  br_request_count, br_error_count;
logic         br_idle;
z486_ddr_axi_bridge #(
    .L2_SIZE_KIB      (64),
    .L2_ENABLE        (0),
    .WRITE_OUTSTANDING(8)
) bridge (
    .aclk            (cpu_clk),
    .aresetn         (cpu_reset_n),
    .memory_base     (40'd0),
    .cache_invalidate(1'b0),
    .cache_ready     (),
    .cache_hits      (), .cache_misses(), .cache_fill_beats(),
    .mem0_valid      (mem_valid),
    .mem0_write      (mem_write),
    .mem0_addr       (mem_addr),
    .mem0_din        (mem_din),
    .mem0_be         (mem_be),
    .mem0_line_read  (mem_line_read),
    .mem0_ready      (mem_ready),
    .mem0_dout       (mem_dout),
    .mem0_resp_valid (mem_resp_valid),
    .mem0_line_dout  (mem_line_dout),
    .mem0_line_resp_valid(mem_line_resp_valid),
    .mem1_valid      (1'b0),
    .mem1_write      (1'b0),
    .mem1_addr       (32'd0),
    .mem1_din        (32'd0),
    .mem1_be         (4'd0),
    .mem1_ready      (),
    .mem1_dout       (),
    .mem1_resp_valid (),
    .aux_rd          (1'b0),
    .aux_we          (1'b0),
    .aux_addr        (29'd0),
    .aux_din         (64'd0),
    .aux_be          (8'd0),
    .aux_busy        (),
    .aux_dout        (),
    .aux_dout_ready  (),
    .request_count   (br_request_count), .read_beat_count(), .stall_cycle_count(),
    .response_error_count(br_error_count),
    .m_axi_awid(b_awid), .m_axi_awaddr(b_awaddr), .m_axi_awlen(b_awlen),
    .m_axi_awsize(b_awsize), .m_axi_awburst(b_awburst), .m_axi_awlock(b_awlock),
    .m_axi_awcache(b_awcache), .m_axi_awprot(b_awprot), .m_axi_awqos(b_awqos),
    .m_axi_awvalid(b_awvalid), .m_axi_awready(b_awready),
    .m_axi_wdata(b_wdata), .m_axi_wstrb(b_wstrb), .m_axi_wlast(b_wlast),
    .m_axi_wvalid(b_wvalid), .m_axi_wready(b_wready),
    .m_axi_bid(b_bid), .m_axi_bresp(b_bresp), .m_axi_bvalid(b_bvalid),
    .m_axi_bready(b_bready),
    .m_axi_arid(b_arid), .m_axi_araddr(b_araddr), .m_axi_arlen(b_arlen),
    .m_axi_arsize(b_arsize), .m_axi_arburst(b_arburst), .m_axi_arlock(b_arlock),
    .m_axi_arcache(b_arcache), .m_axi_arprot(b_arprot), .m_axi_arqos(b_arqos),
    .m_axi_arvalid(b_arvalid), .m_axi_arready(b_arready),
    .m_axi_rid(b_rid), .m_axi_rdata(b_rdata), .m_axi_rresp(b_rresp),
    .m_axi_rlast(b_rlast), .m_axi_rvalid(b_rvalid), .m_axi_rready(b_rready),
    .idle(br_idle)
);

// The bridge issues single beats (len 0) of 4 or 16 bytes. The MIG is built
// without narrow-burst support, so every beat goes out full width at a
// 16-byte-aligned address: write strobes already pick the bytes, and the
// bridge picks the read lane itself. The upper address bits are dropped:
// the MIG decodes 28 (256 MB), so RAM aliases above that.
wire [27:0] cc_awaddr = {b_awaddr[27:4], 4'h0};
wire [27:0] cc_araddr = {b_araddr[27:4], 4'h0};

// ---------------------------------------------------------------- CDC
logic [0:0]   m_awid, m_bid, m_arid, m_rid;
logic [27:0]  m_awaddr, m_araddr;
logic [7:0]   m_awlen, m_arlen;
logic [2:0]   m_awsize, m_arsize, m_awprot, m_arprot;
logic [1:0]   m_awburst, m_arburst, m_bresp, m_rresp;
logic [0:0]   m_awlock, m_arlock;
logic [3:0]   m_awcache, m_arcache, m_awqos, m_arqos;
logic         m_awvalid, m_awready, m_wvalid, m_wready, m_wlast;
logic         m_bvalid, m_bready, m_arvalid, m_arready, m_rvalid, m_rready, m_rlast;
logic [127:0] m_wdata, m_rdata;
logic [15:0]  m_wstrb;
logic [3:0]   mig_bid, mig_rid;

axi_cc_cpu_mig cdc (
    .s_axi_aclk    (cpu_clk),
    .s_axi_aresetn (cpu_reset_n),
    .s_axi_awid    (b_awid),
    .s_axi_awaddr  (cc_awaddr),
    .s_axi_awlen   (b_awlen),
    .s_axi_awsize  (3'd4),
    .s_axi_awburst (b_awburst),
    .s_axi_awlock  (b_awlock),
    .s_axi_awcache (b_awcache),
    .s_axi_awprot  (b_awprot),
    .s_axi_awregion(4'd0),
    .s_axi_awqos   (b_awqos),
    .s_axi_awvalid (b_awvalid),
    .s_axi_awready (b_awready),
    .s_axi_wdata   (b_wdata),
    .s_axi_wstrb   (b_wstrb),
    .s_axi_wlast   (b_wlast),
    .s_axi_wvalid  (b_wvalid),
    .s_axi_wready  (b_wready),
    .s_axi_bid     (b_bid),
    .s_axi_bresp   (b_bresp),
    .s_axi_bvalid  (b_bvalid),
    .s_axi_bready  (b_bready),
    .s_axi_arid    (b_arid),
    .s_axi_araddr  (cc_araddr),
    .s_axi_arlen   (b_arlen),
    .s_axi_arsize  (3'd4),
    .s_axi_arburst (b_arburst),
    .s_axi_arlock  (b_arlock),
    .s_axi_arcache (b_arcache),
    .s_axi_arprot  (b_arprot),
    .s_axi_arregion(4'd0),
    .s_axi_arqos   (b_arqos),
    .s_axi_arvalid (b_arvalid),
    .s_axi_arready (b_arready),
    .s_axi_rid     (b_rid),
    .s_axi_rdata   (b_rdata),
    .s_axi_rresp   (b_rresp),
    .s_axi_rlast   (b_rlast),
    .s_axi_rvalid  (b_rvalid),
    .s_axi_rready  (b_rready),
    .m_axi_aclk    (ui_clk),
    .m_axi_aresetn (ui_aresetn),
    .m_axi_awid    (m_awid),
    .m_axi_awaddr  (m_awaddr),
    .m_axi_awlen   (m_awlen),
    .m_axi_awsize  (m_awsize),
    .m_axi_awburst (m_awburst),
    .m_axi_awlock  (m_awlock),
    .m_axi_awcache (m_awcache),
    .m_axi_awprot  (m_awprot),
    .m_axi_awregion(),
    .m_axi_awqos   (m_awqos),
    .m_axi_awvalid (m_awvalid),
    .m_axi_awready (m_awready),
    .m_axi_wdata   (m_wdata),
    .m_axi_wstrb   (m_wstrb),
    .m_axi_wlast   (m_wlast),
    .m_axi_wvalid  (m_wvalid),
    .m_axi_wready  (m_wready),
    .m_axi_bid     (m_bid),
    .m_axi_bresp   (m_bresp),
    .m_axi_bvalid  (m_bvalid),
    .m_axi_bready  (m_bready),
    .m_axi_arid    (m_arid),
    .m_axi_araddr  (m_araddr),
    .m_axi_arlen   (m_arlen),
    .m_axi_arsize  (m_arsize),
    .m_axi_arburst (m_arburst),
    .m_axi_arlock  (m_arlock),
    .m_axi_arcache (m_arcache),
    .m_axi_arprot  (m_arprot),
    .m_axi_arregion(),
    .m_axi_arqos   (m_arqos),
    .m_axi_arvalid (m_arvalid),
    .m_axi_arready (m_arready),
    .m_axi_rid     (m_rid),
    .m_axi_rdata   (m_rdata),
    .m_axi_rresp   (m_rresp),
    .m_axi_rlast   (m_rlast),
    .m_axi_rvalid  (m_rvalid),
    .m_axi_rready  (m_rready)
);

assign m_bid = mig_bid[0:0];
assign m_rid = mig_rid[0:0];

// ---------------------------------------------------------------- MIG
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
    .aresetn            (ui_aresetn),
    .app_sr_req         (1'b0),
    .app_ref_req        (1'b0),
    .app_zq_req         (1'b0),
    .app_sr_active      (),
    .app_ref_ack        (),
    .app_zq_ack         (),
    .s_axi_awid         ({3'b000, m_awid}),
    .s_axi_awaddr       (m_awaddr),
    .s_axi_awlen        (m_awlen),
    .s_axi_awsize       (m_awsize),
    .s_axi_awburst      (m_awburst),
    .s_axi_awlock       (m_awlock),
    .s_axi_awcache      (m_awcache),
    .s_axi_awprot       (m_awprot),
    .s_axi_awqos        (m_awqos),
    .s_axi_awvalid      (m_awvalid),
    .s_axi_awready      (m_awready),
    .s_axi_wdata        (m_wdata),
    .s_axi_wstrb        (m_wstrb),
    .s_axi_wlast        (m_wlast),
    .s_axi_wvalid       (m_wvalid),
    .s_axi_wready       (m_wready),
    .s_axi_bid          (mig_bid),
    .s_axi_bresp        (m_bresp),
    .s_axi_bvalid       (m_bvalid),
    .s_axi_bready       (m_bready),
    .s_axi_arid         ({3'b000, m_arid}),
    .s_axi_araddr       (m_araddr),
    .s_axi_arlen        (m_arlen),
    .s_axi_arsize       (m_arsize),
    .s_axi_arburst      (m_arburst),
    .s_axi_arlock       (m_arlock),
    .s_axi_arcache      (m_arcache),
    .s_axi_arprot       (m_arprot),
    .s_axi_arqos        (m_arqos),
    .s_axi_arvalid      (m_arvalid),
    .s_axi_arready      (m_arready),
    .s_axi_rid          (mig_rid),
    .s_axi_rdata        (m_rdata),
    .s_axi_rresp        (m_rresp),
    .s_axi_rlast        (m_rlast),
    .s_axi_rvalid       (m_rvalid),
    .s_axi_rready       (m_rready),
    .sys_clk_i          (clk200),
    .sys_rst            (locked)       // active low
);

// ---------------------------------------------------------------- debug
// Optional ILA (build with Z486_ILA set). "stuck" rises after 1024 CPU
// clocks without bus progress (a request accepted or a response returned)
// while a request is waiting or the bridge is busy.
`ifdef Z486_DEBUG_ILA
logic [10:0] stall_cycles;
logic        stuck;
wire bus_progress = (mem_valid && mem_ready) || mem_resp_valid || mem_line_resp_valid;
always_ff @(posedge cpu_clk) begin
    if (!cpu_reset_n || bus_progress || !(mem_valid || !br_idle))
        stall_cycles <= '0;
    else if (!stall_cycles[10])
        stall_cycles <= stall_cycles + 1'b1;
end
assign stuck = stall_cycles[10];

wire [17:0] ila_ctrl = {
    stuck,                      // 17
    br_idle,                    // 16
    b_rready, b_rvalid,         // 15 14
    b_arready, b_arvalid,       // 13 12
    b_bready, b_bvalid,         // 11 10  (bready = writes outstanding)
    b_wready, b_wvalid,         // 9 8
    b_awready, b_awvalid,       // 7 6
    mem_line_resp_valid,        // 5
    mem_resp_valid,             // 4
    mem_line_read,              // 3
    mem_ready,                  // 2
    mem_write,                  // 1
    mem_valid};                 // 0

ila_bridge ila (
    .clk   (cpu_clk),
    .probe0(ila_ctrl),
    .probe1(mem_addr),
    .probe2(br_request_count[15:0]),
    .probe3(br_error_count[7:0]),
    .probe4(stuck)
);
`endif

// ---------------------------------------------------------------- LEDs
logic [25:0] heartbeat;
logic        fault_seen;
always_ff @(posedge cpu_clk) begin
    heartbeat <= heartbeat + 1'b1;
    if (triple_fault) fault_seen <= 1'b1;
end
initial begin heartbeat = '0; fault_seen = 1'b0; end

logic [24:0] blink;                    // bit 24: ~6 Hz at 200 MHz
always_ff @(posedge clk200)
    blink <= blink + 1'b1;
logic calib_200;
xpm_cdc_single #(.DEST_SYNC_FF(2), .SRC_INPUT_REG(0)) calib_to_200 (
    .src_clk(1'b0), .src_in(init_calib_complete),
    .dest_clk(clk200), .dest_out(calib_200));

wire [2:0] logical = {calib_200 ? heartbeat[25] : blink[24],
                      fault_seen ? heartbeat[22] : post_code[1],
                      post_code[0]};
assign led = ~logical;      // active-low

endmodule
