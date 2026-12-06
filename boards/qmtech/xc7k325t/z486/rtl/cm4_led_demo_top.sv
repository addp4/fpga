// First hardware test on the QMTech XC7K325T CM4 carrier: the z486 CPU runs
// the upstream x86 LED-blink firmware from block RAM (z486_led_demo_soc).
// No DDR3, video or I/O yet.
//
// 50 MHz oscillator -> MMCM (VCO = 50 * CLKFBOUT_MULT MHz)
//                   -> CPU clock = VCO / CLKOUT_DIVIDE.
//
// LEDs (only three on the carrier):
//   led[0], led[1]  bits 0 and 1 of the value the firmware writes to port 0x80;
//                   blink.asm alternates 0x55/0xAA, so these two blink in turn.
//                   Before the first write they show 0x81 (led[0] on only).
//   led[2]          heartbeat: bit 25 of a CPU-clock counter, so a period of
//                   2^26 cycles (0.89 s at 75 MHz, 1.34 s at 50 MHz)
// On the carrier: led[2] = D7; led[0], led[1] = D2, D3.
// Polarity is not yet verified against the carrier schematic: if the LEDs
// look inverted, flip LED_ACTIVE_LOW.

module cm4_led_demo_top #(
    parameter [6:0] CPU_MHZ        = 7'd50,
    parameter real  CLKFBOUT_MULT  = 20.0,
    parameter real  CLKOUT_DIVIDE  = 20.0,
    parameter       ENABLE_X87     = 1'b0,
    parameter       LED_ACTIVE_LOW = 1'b0
) (
    input  logic       clk_in,     // 50 MHz, pin F22
    output logic [2:0] led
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
reset_sync reset_release (
    .clk    (cpu_clk),
    .arst_n (locked),
    .reset_n(cpu_reset_n)
);

logic [7:0] logical_led;
z486_led_demo_soc #(
    .CLOCK_RATE_MHZ(CPU_MHZ),
    .ENABLE_X87    (ENABLE_X87),
    .FIRMWARE_HEX  ("blink.hex")
) demo (
    .clk            (cpu_clk),
    .reset_n        (cpu_reset_n),
    .led            (logical_led),
    .firmware_seen  (),
    .led_write_pulse(),
    .led_write_data (),
    .triple_fault   (),
    .dbg_cs         (),
    .dbg_eip        ()
);

logic [25:0] heartbeat;
always_ff @(posedge cpu_clk)
    heartbeat <= heartbeat + 1'b1;

wire [2:0] logical = {heartbeat[25], logical_led[1:0]};
assign led = LED_ACTIVE_LOW ? ~logical : logical;

endmodule
