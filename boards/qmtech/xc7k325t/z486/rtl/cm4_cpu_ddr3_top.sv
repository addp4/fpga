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
logic calib_cpu, init_calib_complete;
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

// ---------------------------------------------------------------- DDR3
cm4_ddr3_mem ddr (
    .cpu_clk            (cpu_clk),
    .bridge_reset_n     (cpu_reset_n),
    .clk200             (clk200),
    .sys_rst_n          (locked),
    .calib_cpu          (calib_cpu),
    .init_calib_complete(init_calib_complete),
    .mem0_valid(mem_valid), .mem0_write(mem_write), .mem0_addr(mem_addr),
    .mem0_din(mem_din), .mem0_be(mem_be), .mem0_line_read(mem_line_read),
    .mem0_ready(mem_ready), .mem0_dout(mem_dout),
    .mem0_resp_valid(mem_resp_valid), .mem0_line_dout(mem_line_dout),
    .mem0_line_resp_valid(mem_line_resp_valid),
    .mem1_valid(1'b0), .mem1_write(1'b0), .mem1_addr(32'd0), .mem1_din(32'd0),
    .mem1_be(4'd0), .mem1_ready(), .mem1_dout(), .mem1_resp_valid(),
    .aux_rd(1'b0), .aux_we(1'b0), .aux_addr(29'd0), .aux_din(64'd0),
    .aux_be(8'd0), .aux_busy(), .aux_dout(), .aux_dout_ready(),
    .ddr3_dq, .ddr3_dqs_n, .ddr3_dqs_p, .ddr3_addr, .ddr3_ba, .ddr3_ras_n,
    .ddr3_cas_n, .ddr3_we_n, .ddr3_reset_n, .ddr3_ck_p, .ddr3_ck_n,
    .ddr3_cke, .ddr3_dm, .ddr3_odt
);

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
