// z486 on the CM4 carrier with RAM and a serial console: z486_uart_soc
// running firmware/hello.asm, COM1 on J13 (115200 8N1).
//
// LEDs (active-low):
//   D7 (led[2])  heartbeat, 2^26 CPU clocks per period (0.89 s at 75 MHz)
//   D2 (led[0])  POST code bit 0 (the firmware writes its line count there)
//   D3 (led[1])  blinks fast if the CPU triple-faults; else POST code bit 1

module cm4_cpu_uart_top #(
    parameter [6:0] CPU_MHZ        = 7'd75,
    parameter real  CLKFBOUT_MULT  = 15.0,
    parameter real  CLKOUT_DIVIDE  = 10.0,
    parameter       ENABLE_X87     = 1'b0
) (
    input  logic       clk_in,     // 50 MHz, F22
    output logic [2:0] led,
    output logic       uart_tx,
    input  logic       uart_rx
);

logic clkfb, clkfb_buf, clk_mmcm, cpu_clk, locked;

MMCME2_BASE #(
    .CLKIN1_PERIOD    (20.0),
    .DIVCLK_DIVIDE    (1),
    .CLKFBOUT_MULT_F  (CLKFBOUT_MULT),
    .CLKOUT0_DIVIDE_F (CLKOUT_DIVIDE)
) mmcm (
    .CLKIN1   (clk_in),
    .CLKFBIN  (clkfb_buf),
    .CLKFBOUT (clkfb),
    .CLKOUT0  (clk_mmcm),
    .LOCKED   (locked),
    .RST      (1'b0),
    .PWRDWN   (1'b0),
    .CLKFBOUTB(), .CLKOUT0B(), .CLKOUT1(), .CLKOUT1B(), .CLKOUT2(),
    .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6()
);

BUFG fb_buf  (.I(clkfb),    .O(clkfb_buf));
BUFG cpu_buf (.I(clk_mmcm), .O(cpu_clk));

logic cpu_reset_n;
reset_sync reset_release (.clk(cpu_clk), .arst_n(locked), .reset_n(cpu_reset_n));

logic [7:0] post_code;
logic       triple_fault;

z486_uart_soc #(
    .CLOCK_RATE_MHZ   (CPU_MHZ),
    .ENABLE_X87       (ENABLE_X87),
    .FIRMWARE_HEX     ("hello.hex"),
    .UART_CLKS_PER_BIT((int'(CPU_MHZ) * 1_000_000 + 57_600) / 115_200)
) soc (
    .clk         (cpu_clk),
    .reset_n     (cpu_reset_n),
    .post_code   (post_code),
    .uart_tx     (uart_tx),
    .uart_rx     (uart_rx),
    .triple_fault(triple_fault),
    .dbg_cs      (),
    .dbg_eip     (),
    .mem_valid   (), .mem_write(), .mem_addr(), .mem_din(), .mem_be(),
    .mem_line_read(),
    .mem_ready   (1'b0),
    .mem_dout    (32'd0),
    .mem_resp_valid(1'b0),
    .mem_line_dout(128'd0),
    .mem_line_resp_valid(1'b0)
);

logic [25:0] heartbeat;
logic        fault_seen;
always_ff @(posedge cpu_clk) begin
    heartbeat <= heartbeat + 1'b1;
    if (triple_fault) fault_seen <= 1'b1;
end
initial begin heartbeat = '0; fault_seen = 1'b0; end

wire [2:0] logical = {heartbeat[25],
                      fault_seen ? heartbeat[22] : post_code[1],
                      post_code[0]};
assign led = ~logical;      // active-low

endmodule
