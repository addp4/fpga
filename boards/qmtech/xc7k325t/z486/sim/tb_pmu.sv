// pmu_core + pmu_link with known event patterns. Writes every TX byte to
// tb_pmu_tx.hex and every keyboard byte to tb_pmu_kb.hex; sim/check_tb_pmu.py
// decodes them with tools/pmu/pmu_proto.py and checks the counts.
//
// Event patterns (cycle number c counts from release of reset):
//   0  cycles: 1 every cycle
//   32 mem_requests: 1 when c % 4 == 0
//   35 mem_wait_cycles: 1 for 10 cycles out of every 50 (bursts)
//   36 mem_reads_outstanding: c % 3 (0, 1, 2)
// Context: real mode, CS 1234h, CS base 12340h, EIP = c.
`timescale 1ns/1ps

module tb_pmu;
import pmu_pkg::*;

localparam int NCTR = 10;
localparam int BYTE_CLKS = 20;            // UART byte time in the model
localparam int RUN_CLKS  = 40_000;

logic clk = 0, rst = 1;
always #5 clk = ~clk;

logic [PMU_NEV*PMU_INC_BITS-1:0] ev;
logic [31:0] c;

logic [7:0]  reg_addr; logic [31:0] reg_wdata, reg_rdata; logic reg_we;
logic        tel_snap; logic [3:0] tel_sel; logic [31:0] tel_value, tel_tsc, tel_eip, tel_period;
logic [4:0]  tel_mode; logic [15:0] tel_cs, tel_mask; logic tel_samples, frozen, any_overflow;
logic [111:0] smp_data; logic smp_valid, smp_pop, smp_lost_pulse; logic [15:0] smp_level;
logic [63:0] tsc; logic irq;

logic [7:0] log_data; logic log_valid, log_ready;
logic [7:0] tx_data;  logic tx_valid, tx_ready;
logic [7:0] rx_data;  logic rx_valid;
logic [7:0] kb_data;  logic kb_valid;

pmu_core #(.NCTR(NCTR), .SMP_DEPTH(64)) core (
    .clk, .rst, .ev, .mode(5'b00001), .ctx_cs(16'h1234), .ctx_eip(c), .ctx_cs_base(32'h12340),
    .run(1'b1),
    .reg_addr, .reg_wdata, .reg_we, .reg_rdata,
    .tel_snap, .tel_sel, .tel_value, .tel_tsc, .tel_mode, .tel_cs, .tel_eip,
    .tel_period, .tel_mask, .tel_samples, .frozen, .any_overflow,
    .smp_data, .smp_valid, .smp_pop, .smp_level, .smp_lost_pulse,
    .tsc, .irq);

pmu_link #(.NCTR(NCTR), .RX_TIMEOUT(5000)) link (
    .clk, .rst, .log_data, .log_valid, .log_ready, .tx_data, .tx_valid, .tx_ready,
    .rx_data, .rx_valid, .kb_data, .kb_valid,
    .reg_addr, .reg_wdata, .reg_we, .reg_rdata,
    .tel_snap, .tel_sel, .tel_value, .tel_tsc, .tel_mode, .tel_cs, .tel_eip,
    .tel_period, .tel_mask, .tel_samples, .frozen, .any_overflow,
    .smp_data, .smp_valid, .smp_pop, .smp_level, .smp_lost_pulse);

// ---------------------------------------------------------------- events
always_ff @(posedge clk) begin
    if (rst) c <= '0; else c <= c + 1'b1;
end
always_comb begin
    ev = '0;
    ev[PMU_EV_CYCLES*2 +: 2]                = 2'd1;
    ev[PMU_EV_MEM_REQUESTS*2 +: 2]          = 2'(c % 4 == 0);
    ev[PMU_EV_MEM_WAIT_CYCLES*2 +: 2]       = 2'(c % 50 < 10);
    ev[PMU_EV_MEM_READS_OUTSTANDING*2 +: 2] = 2'(c % 3);
end

// ---------------------------------------------------------------- UART TX model
integer ftx, fkb, busy_cnt = 0;
assign tx_ready = busy_cnt == 0;
always_ff @(posedge clk) begin
    if (tx_valid && tx_ready) begin
        $fwrite(ftx, "%02x\n", tx_data);
        busy_cnt <= BYTE_CLKS;
    end else if (busy_cnt != 0) begin
        busy_cnt <= busy_cnt - 1;
    end
    if (kb_valid) $fwrite(fkb, "%02x\n", kb_data);
end

// ---------------------------------------------------------------- log source
string log_text = "HELLO\n";
int    log_pos = 1000;                    // idle until set to 0
always @(posedge clk) begin
    if (log_valid && log_ready) begin
        log_valid <= 1'b0;
        log_pos   <= log_pos + 1;
    end else if (!log_valid && log_pos < log_text.len()) begin
        log_data  <= log_text[log_pos];
        log_valid <= 1'b1;
    end
end
initial log_valid = 1'b0;   // plain always: the initial block also writes log_pos

// ---------------------------------------------------------------- RX helpers
task automatic rx_byte(input logic [7:0] b);
    @(posedge clk); rx_data <= b; rx_valid <= 1'b1;
    @(posedge clk); rx_valid <= 1'b0;
    repeat (BYTE_CLKS) @(posedge clk);
endtask

function automatic logic [7:0] crc8_step(input logic [7:0] cc, input logic [7:0] d);
    logic [7:0] x;
    x = cc ^ d;
    for (int k = 0; k < 8; k++) x = x[7] ? ((x << 1) ^ 8'h07) : (x << 1);
    return x;
endfunction

task automatic rx_esc(input logic [7:0] b);
    if (b == 8'h00)      begin rx_byte(8'hDB); rx_byte(8'hDC); end
    else if (b == 8'hDB) begin rx_byte(8'hDB); rx_byte(8'hDD); end
    else rx_byte(b);
endtask

task automatic cmd(input logic [7:0] op, input logic [7:0] idx, input logic [31:0] data);
    logic [7:0] body [7];
    logic [7:0] crc;
    body = '{8'h20, op, idx, data[7:0], data[15:8], data[23:16], data[31:24]};
    crc = 8'h00;
    foreach (body[k]) crc = crc8_step(crc, body[k]);
    rx_byte(8'h00);
    foreach (body[k]) rx_esc(body[k]);
    rx_esc(crc);
    rx_byte(8'h00);
endtask

function automatic logic [31:0] evsel(input int e, input bit edge_, input bit sample);
    return 32'(e) | (32'd1 << 8) | (32'(edge_) << 9) | (32'h1f << 14) | (32'(sample) << 19);
endfunction

// ---------------------------------------------------------------- sequence
initial begin
    ftx = $fopen("tb_pmu_tx.hex", "w");
    fkb = $fopen("tb_pmu_kb.hex", "w");
    rx_valid = 1'b0; rx_data = '0;
    repeat (10) @(posedge clk);
    rst <= 1'b0;
    repeat (10) @(posedge clk);

    log_pos = 0;                          // HELLO and a newline through the log path
    rx_byte("a"); rx_byte("b");           // keyboard pass-through
    cmd(8'd2, 8'h00, 32'd0);              // read config -> reply

    cmd(8'd1, 8'h33, evsel(PMU_EV_MEM_WAIT_CYCLES, 1'b1, 1'b0));   // ctr3: burst edges
    cmd(8'd1, 8'h39, evsel(PMU_EV_CYCLES, 1'b0, 1'b1));           // ctr9: cycles, sampled
    cmd(8'd1, 8'h49, 32'd1000);                                    // ctr9 period 1000
    cmd(8'd1, 8'h03, 32'h0001_03ff);      // all counters in frames, samples on
    cmd(8'd1, 8'h04, 32'h0000_0005);      // enable + clear all
    cmd(8'd1, 8'h02, 32'd2000);           // telemetry every 2000 cycles

    repeat (RUN_CLKS) @(posedge clk);
    cmd(8'd1, 8'h02, 32'd0);              // telemetry off
    cmd(8'd1, 8'h04, 32'h0000_0009);      // snapshot (enable stays on)
    cmd(8'd2, 8'h14, 32'd0);              // read counter 2 low (register snapshot)
    repeat (3000) @(posedge clk);         // one read outstanding: wait for the reply
    cmd(8'd2, 8'h30, 32'd0);              // read evsel 0
    // a broken frame (bad crc) must be ignored, then text still reaches the keyboard
    rx_byte(8'h00); rx_byte(8'h20); rx_byte(8'h02); rx_byte(8'h00 + 8'h01); rx_byte(8'h00);
    rx_byte("z");
    repeat (4000) @(posedge clk);
    $fclose(ftx); $fclose(fkb);
    $display("TB DONE");
    $finish;
end

endmodule
