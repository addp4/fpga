// PMU counter block: event select, filters, counters, shadows, overflow
// sampling. Core-agnostic; an adapter supplies the event vector and context.
// Design and register map: docs/pmu.md.
//
// Every counter is programmable; after reset counter 0 counts cycles and
// counter 1 instructions, so they act as the fixed counters. Counter storage
// is flip-flops with a full-width adder ("FABRIC"); at 75-100 MHz the 48-bit
// carry chain is far from critical.
//
// Pipeline: event select and mode filter registered (stage 1), increment
// computed and added (stage 2). Every counter has the same two-cycle
// latency, so snapshots stay consistent.
//
// Register map (index, 32-bit data):
//   00 R   config {nev[7:0], width[7:0], nctr[7:0], version[7:0]}
//   01 RW  overflow status, one bit per counter; write 1 to clear
//   02 RW  telemetry period in cycles, 0 = off (used by pmu_link)
//   03 RW  telemetry control: [15:0] counters in a frame, [16] send samples
//   04 RW  GCTRL: [0] enable, [1] freeze, [2] clear all (pulse; sampling
//          counters restart their period), [3] snapshot (pulse)
//   05 R   TSC bits 31:0 (register snapshot)
//   06 R   TSC bits 63:32 (register snapshot)
//   07 R   samples: [15:0] lost (saturating, cleared by clear all), [31:16] FIFO level
//   10+2n  counter n bits 31:0  (read: register snapshot; write: live counter)
//   11+2n  counter n bits 47:32
//   30+n   event select n: [7:0] event, [8] en, [9] edge, [10] inv,
//          [13:11] thresh, [18:14] mode mask {cpl3, cpl12, cpl0, v86, real},
//          [19] sample on overflow, [20] interrupt on overflow
//   40+n   sampling period n (writing P != 0 also loads the counter with 2^48-P)

module pmu_core
    import pmu_pkg::*;
#(
    parameter int NCTR       = 10,
    parameter int WIDTH      = 48,
    parameter int SMP_DEPTH  = 512,          // sample FIFO entries
    parameter logic [31:0] TEL_PERIOD_RESET = 32'd0
) (
    input  logic        clk,
    input  logic        rst,

    input  logic [PMU_NEV*PMU_INC_BITS-1:0] ev,   // event i at [i*INC_BITS +: INC_BITS]
    input  logic [4:0]  mode,                     // one-hot {cpl3, cpl12, cpl0, v86, real}
    input  logic [15:0] ctx_cs,
    input  logic [31:0] ctx_eip,
    input  logic [31:0] ctx_cs_base,
    input  logic        run,                      // 0 = frozen with the CPU clock

    // register port: write takes effect at the clock edge; read data is
    // registered (valid the cycle after reg_addr is presented)
    input  logic [7:0]  reg_addr,
    input  logic [31:0] reg_wdata,
    input  logic        reg_we,
    output logic [31:0] reg_rdata,

    // telemetry snapshot
    input  logic        tel_snap,                 // copy counters, TSC, context
    input  logic [3:0]  tel_sel,
    output logic [31:0] tel_value,                // low 32 bits of shadow counter tel_sel
    output logic [31:0] tel_tsc,
    output logic [4:0]  tel_mode,
    output logic [15:0] tel_cs,
    output logic [31:0] tel_eip,
    output logic [31:0] tel_period,
    output logic [15:0] tel_mask,
    output logic        tel_samples,
    output logic        frozen,
    output logic        any_overflow,

    // sample records (14 bytes, byte k at [8k +: 8]); first-word-fall-through
    output logic [111:0] smp_data,
    output logic         smp_valid,
    input  logic         smp_pop,
    output logic [15:0]  smp_level,
    output logic         smp_lost_pulse,          // a record was dropped (FIFO full)

    output logic [63:0] tsc,
    output logic        irq
);

localparam int IB = PMU_INC_BITS;
localparam logic [7:0] VERSION = 8'd1;

// ---------------------------------------------------------------- control
logic        g_enable, g_freeze;
logic [NCTR-1:0] ovf_status;
logic [31:0] evsel  [NCTR];
logic [31:0] period [NCTR];
logic [WIDTH-1:0] cnt  [NCTR];
logic [WIDTH-1:0] shr  [NCTR];     // register snapshot
logic [WIDTH-1:0] sht  [NCTR];     // telemetry snapshot
logic [63:0] tsc_shr;
logic [15:0] smp_lost;

wire counting = g_enable && !g_freeze && run;
assign frozen = !counting;
assign any_overflow = |ovf_status;

wire wr_clear = reg_we && reg_addr == 8'h04 && reg_wdata[2];
wire wr_snap  = reg_we && reg_addr == 8'h04 && reg_wdata[3];

// counter index decoded from register addresses
function automatic logic in_range(input logic [7:0] a, input logic [7:0] base, input int n);
    return a >= base && a < base + 8'(n);
endfunction

// ---------------------------------------------------------------- TSC
always_ff @(posedge clk) begin
    if (rst)          tsc <= '0;
    else if (run)     tsc <= tsc + 1'b1;
end

// ---------------------------------------------------------------- counters
logic [IB-1:0]   sel_r   [NCTR];
logic [NCTR-1:0] mode_ok_r, prev_level, ovf_pulse;

wire [4:0] ctx_mode = mode;

generate
for (genvar i = 0; i < NCTR; i++) begin : g_ctr
    wire [7:0]  es_event  = evsel[i][7:0];
    wire        es_en     = evsel[i][8];
    wire        es_edge   = evsel[i][9];
    wire        es_inv    = evsel[i][10];
    wire [2:0]  es_thresh = evsel[i][13:11];
    wire [4:0]  es_mask   = evsel[i][18:14];
    wire        es_sample = evsel[i][19];

    // stage 1: select and filter
    always_ff @(posedge clk) begin
        sel_r[i]     <= es_event < PMU_NEV ? ev[es_event[5:0]*IB +: IB] : '0;
        mode_ok_r[i] <= |(es_mask & ctx_mode);
    end

    // stage 2: increment and add
    wire       level = sel_r[i] != '0;
    logic [IB-1:0] inc;
    always_comb begin
        if (es_edge)              inc = IB'(level && !prev_level[i]);
        else if (es_inv)          inc = IB'(!level);
        else if (es_thresh != 0)  inc = IB'({1'b0, sel_r[i]} >= es_thresh);
        else                      inc = sel_r[i];
        if (!(es_en && mode_ok_r[i] && counting)) inc = '0;
    end
    wire [WIDTH:0] sum = {1'b0, cnt[i]} + (WIDTH+1)'(inc);
    wire [WIDTH-1:0] reload = -{{(WIDTH-32){1'b0}}, period[i]};
    wire wr_lo  = reg_we && reg_addr == 8'h10 + 8'(2*i);
    wire wr_hi  = reg_we && reg_addr == 8'h11 + 8'(2*i);
    wire wr_per = reg_we && reg_addr == 8'h40 + 8'(i);

    always_ff @(posedge clk) begin
        prev_level[i] <= level;
        ovf_pulse[i]  <= 1'b0;
        if (rst) begin
            cnt[i] <= '0;
        end else if (wr_clear) begin
            // a sampling counter restarts its period
            cnt[i] <= (es_sample && period[i] != 0) ? reload : '0;
        end else if (wr_lo) begin
            cnt[i][31:0] <= reg_wdata;
        end else if (wr_hi) begin
            cnt[i][WIDTH-1:32] <= reg_wdata[WIDTH-33:0];
        end else if (wr_per) begin
            if (reg_wdata != 0) cnt[i] <= -{{(WIDTH-32){1'b0}}, reg_wdata};
        end else if (sum[WIDTH]) begin
            ovf_pulse[i] <= 1'b1;
            cnt[i] <= (es_sample && period[i] != 0) ? reload : sum[WIDTH-1:0];
        end else begin
            cnt[i] <= sum[WIDTH-1:0];
        end
        if (wr_snap) shr[i] <= cnt[i];
        if (tel_snap) sht[i] <= cnt[i];
    end
end
endgenerate

// ---------------------------------------------------------------- registers
function automatic logic [31:0] evsel_reset(input int i);
    // en, all modes; counter 0 cycles, 1 instructions, 2.. board events
    logic [7:0] e;
    case (i)
        0: e = 8'(PMU_EV_CYCLES);
        1: e = 8'(PMU_EV_INSTRUCTIONS);
        2: e = 8'(PMU_EV_MEM_REQUESTS);
        3: e = 8'(PMU_EV_MEM_LINE_READS);
        4: e = 8'(PMU_EV_MEM_WRITES);
        5: e = 8'(PMU_EV_MEM_WAIT_CYCLES);
        6: e = 8'(PMU_EV_MEM_READS_OUTSTANDING);
        7: e = 8'(PMU_EV_DMA_REQUESTS);
        8: e = 8'(PMU_EV_AUX_READS);
        default: e = 8'(PMU_EV_CYCLES);
    endcase
    //      [31:21] irq   sample mask   thresh inv   edge  en           event
    return {11'd0, 1'b0, 1'b0, 5'h1f, 3'd0, 1'b0, 1'b0, 1'(i <= 8), e};
endfunction

always_ff @(posedge clk) begin
    if (rst) begin
        g_enable    <= 1'b1;
        g_freeze    <= 1'b0;
        ovf_status  <= '0;
        tel_period  <= TEL_PERIOD_RESET;
        tel_mask    <= 16'((1 << NCTR) - 1);
        tel_samples <= 1'b0;
        for (int i = 0; i < NCTR; i++) begin
            evsel[i]  <= evsel_reset(i);
            period[i] <= '0;
        end
    end else begin
        ovf_status <= ovf_status | ovf_pulse;
        if (reg_we) begin
            case (reg_addr)
                8'h01: ovf_status <= (ovf_status & ~reg_wdata[NCTR-1:0]) | ovf_pulse;
                8'h02: tel_period <= reg_wdata;
                8'h03: begin tel_mask <= reg_wdata[15:0]; tel_samples <= reg_wdata[16]; end
                8'h04: begin g_enable <= reg_wdata[0]; g_freeze <= reg_wdata[1]; end
                default: ;
            endcase
            for (int i = 0; i < NCTR; i++) begin
                if (reg_addr == 8'h30 + 8'(i)) evsel[i]  <= reg_wdata;
                if (reg_addr == 8'h40 + 8'(i)) period[i] <= reg_wdata;
            end
        end
        if (wr_clear) ovf_status <= '0;
    end
    if (wr_snap) tsc_shr <= tsc;
end

logic [3:0] rd_n;
always_comb rd_n = in_range(reg_addr, 8'h10, 2*NCTR) ? 4'((reg_addr - 8'h10) >> 1)
                 : 4'(reg_addr[3:0]);

always_ff @(posedge clk) begin
    reg_rdata <= '0;
    if (reg_addr == 8'h00)      reg_rdata <= {8'(PMU_NEV), 8'(WIDTH), 8'(NCTR), VERSION};
    else if (reg_addr == 8'h01) reg_rdata <= 32'(ovf_status);
    else if (reg_addr == 8'h02) reg_rdata <= tel_period;
    else if (reg_addr == 8'h03) reg_rdata <= {15'd0, tel_samples, tel_mask};
    else if (reg_addr == 8'h04) reg_rdata <= {30'd0, g_freeze, g_enable};
    else if (reg_addr == 8'h05) reg_rdata <= tsc_shr[31:0];
    else if (reg_addr == 8'h06) reg_rdata <= tsc_shr[63:32];
    else if (reg_addr == 8'h07) reg_rdata <= {smp_level, smp_lost};
    else if (in_range(reg_addr, 8'h10, 2*NCTR))
        reg_rdata <= reg_addr[0] ? 32'(shr[rd_n][WIDTH-1:32]) : shr[rd_n][31:0];
    else if (in_range(reg_addr, 8'h30, NCTR)) reg_rdata <= evsel[rd_n];
    else if (in_range(reg_addr, 8'h40, NCTR)) reg_rdata <= period[rd_n];
end

// ---------------------------------------------------------------- telemetry shadow
always_ff @(posedge clk) begin
    if (tel_snap) begin
        tel_tsc  <= tsc[31:0];
        tel_mode <= ctx_mode;
        tel_cs   <= ctx_cs;
        tel_eip  <= ctx_eip;
    end
end
assign tel_value = tel_sel < NCTR ? sht[tel_sel][31:0] : 32'd0;

// ---------------------------------------------------------------- samples
// One record per cycle: the lowest-numbered counter that overflowed with
// sampling on. Others overflowing in the same cycle are counted as lost.
logic [NCTR-1:0] smp_hit;
always_comb
    for (int i = 0; i < NCTR; i++) smp_hit[i] = ovf_pulse[i] && evsel[i][19];

logic [3:0] smp_idx;
always_comb begin
    smp_idx = '0;
    for (int i = NCTR - 1; i >= 0; i--) if (smp_hit[i]) smp_idx = 4'(i);
end

localparam int AW = $clog2(SMP_DEPTH);
logic [111:0] smp_mem [SMP_DEPTH];
logic [AW-1:0] smp_wr, smp_rd;
logic [AW:0]   smp_count;
wire  smp_push = |smp_hit && smp_count < SMP_DEPTH;
wire  smp_drop = |smp_hit && smp_count == SMP_DEPTH;
wire  smp_take = smp_pop && smp_valid;
wire [111:0] smp_rec = {tsc[15:0], ctx_cs_base, ctx_eip, ctx_cs, 3'd0, ctx_mode, 4'd0, smp_idx};

always_ff @(posedge clk) begin
    if (smp_push) smp_mem[smp_wr] <= smp_rec;
end

// FWFT output register
logic smp_out_valid;
assign smp_valid = smp_out_valid;
wire  ram_has = smp_count != 0;
wire  fill = ram_has && (!smp_out_valid || smp_take);

always_ff @(posedge clk) begin
    if (rst || wr_clear) begin
        smp_wr <= '0; smp_rd <= '0; smp_count <= '0;
        smp_out_valid <= 1'b0;
        smp_lost <= '0;
    end else begin
        if (smp_push) smp_wr <= smp_wr + 1'b1;
        if (fill) begin
            smp_data <= smp_mem[smp_rd];
            smp_rd   <= smp_rd + 1'b1;
            smp_out_valid <= 1'b1;
        end else if (smp_take) begin
            smp_out_valid <= 1'b0;
        end
        smp_count <= smp_count + (AW+1)'(smp_push) - (AW+1)'(fill);
        if ((smp_drop || (|smp_hit && (smp_hit & (smp_hit - 1'b1)) != 0)) && smp_lost != 16'hffff)
            smp_lost <= smp_lost + 1'b1;
    end
end
assign smp_level      = 16'(smp_count) + 16'(smp_out_valid);
assign smp_lost_pulse = smp_drop;

// ---------------------------------------------------------------- interrupt
logic [NCTR-1:0] irq_en;
always_comb for (int i = 0; i < NCTR; i++) irq_en[i] = evsel[i][20];
assign irq = |(ovf_status & irq_en);

endmodule
