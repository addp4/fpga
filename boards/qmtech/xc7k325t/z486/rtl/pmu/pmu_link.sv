// PMU host link over a byte stream (the debug UART). Design: docs/pmu.md.
//
// TX: shares the UART with the plain-text debug log. PMU frames are sent
// whole, wrapped as 0x00 <escaped payload + crc8> 0x00, with 0x00 -> DB DC
// and DB -> DB DD inside. Log text never contains 0x00, so the host shows
// bytes outside delimiters as the log. Priority between frames and log
// bytes, decided between frames: reply > counters > log > samples.
//
// RX: a byte 0x00 opens a command frame (same escaping); anything else goes
// on to the keyboard. A frame that doesn't close within RX_TIMEOUT cycles is
// dropped. Command (8 bytes before escaping):
//   20h, op, index, data[7:0], data[15:8], data[23:16], data[31:24], crc8
//   op 1 = write register, op 2 = read register (answered with a reply)
// One read may be outstanding: the host waits for its reply (which can sit
// behind a counters frame) before the next read, or the newer read's reply
// replaces the older one.
//
// Frames (raw, little-endian; crc8 = poly 07h, init 0, over all bytes before it):
//   reply    12h seq index data[4]                              crc
//   counters 10h seq flags mask[2] tsc[4] {value[4] per mask bit} mode cs[2] eip[4] crc
//            flags: [0] frozen [1] overflow [2] samples lost [3] tick missed
//   samples  11h seq n {14-byte record}*n                       crc

module pmu_link #(
    parameter int NCTR       = 10,
    parameter int RX_TIMEOUT = 750_000,
    parameter int SMP_PER_FRAME = 8     // bounds how long a sample frame holds the UART
) (
    input  logic        clk,
    input  logic        rst,

    input  logic [7:0]  log_data,
    input  logic        log_valid,
    output logic        log_ready,

    output logic [7:0]  tx_data,
    output logic        tx_valid,
    input  logic        tx_ready,

    input  logic [7:0]  rx_data,
    input  logic        rx_valid,
    output logic [7:0]  kb_data,
    output logic        kb_valid,

    output logic [7:0]  reg_addr,
    output logic [31:0] reg_wdata,
    output logic        reg_we,
    input  logic [31:0] reg_rdata,

    output logic        tel_snap,
    output logic [3:0]  tel_sel,
    input  logic [31:0] tel_value,
    input  logic [31:0] tel_tsc,
    input  logic [4:0]  tel_mode,
    input  logic [15:0] tel_cs,
    input  logic [31:0] tel_eip,
    input  logic [31:0] tel_period,
    input  logic [15:0] tel_mask,
    input  logic        tel_samples,
    input  logic        frozen,
    input  logic        any_overflow,

    input  logic [111:0] smp_data,
    input  logic         smp_valid,
    output logic         smp_pop,
    input  logic [15:0]  smp_level,
    input  logic         smp_lost_pulse
);

function automatic logic [7:0] crc8_step(input logic [7:0] c, input logic [7:0] d);
    logic [7:0] x;
    x = c ^ d;
    for (int k = 0; k < 8; k++) x = x[7] ? ((x << 1) ^ 8'h07) : (x << 1);
    return x;
endfunction

// ================================================================ RX
typedef enum logic {R_PASS, R_FRAME} rstate_t;
rstate_t     rstate;
logic [7:0]  rbuf [8];
logic [3:0]  rlen;
logic        resc, cmd_go;
logic [$clog2(RX_TIMEOUT+1)-1:0] rtimer;

wire [7:0] rx_unesc = !resc ? rx_data :
                      rx_data == 8'hDC ? 8'h00 :
                      rx_data == 8'hDD ? 8'hDB : rx_data;

always_ff @(posedge clk) begin
    kb_valid <= 1'b0;
    cmd_go   <= 1'b0;
    if (rst) begin
        rstate <= R_PASS;
    end else begin
        if (rstate == R_FRAME) begin
            rtimer <= rtimer + 1'b1;
            if (rtimer == RX_TIMEOUT) rstate <= R_PASS;
        end
        if (rx_valid) begin
            if (rstate == R_PASS) begin
                if (rx_data == 8'h00) begin
                    rstate <= R_FRAME;
                    rlen   <= '0;
                    resc   <= 1'b0;
                    rtimer <= '0;
                end else begin
                    kb_data  <= rx_data;
                    kb_valid <= 1'b1;
                end
            end else begin
                rtimer <= '0;
                if (rx_data == 8'h00) begin
                    // a repeated opening delimiter keeps the frame open
                    if (rlen != 0) begin
                        rstate <= R_PASS;
                        cmd_go <= rlen == 4'd8;
                    end
                end else if (rx_data == 8'hDB && !resc) begin
                    resc <= 1'b1;
                end else begin
                    resc <= 1'b0;
                    if (rlen < 4'd8) rbuf[rlen[2:0]] <= rx_unesc;
                    if (rlen != 4'hf) rlen <= rlen + 1'b1;
                end
            end
        end
    end
end

logic [7:0] cmd_crc;
always_comb begin
    cmd_crc = 8'h00;
    for (int k = 0; k < 7; k++) cmd_crc = crc8_step(cmd_crc, rbuf[k]);
end
wire cmd_ok = cmd_go && rbuf[0] == 8'h20 && cmd_crc == rbuf[7];

logic        rd_p1, rd_p2, reply_pending, reply_taken;
logic [7:0]  reply_idx;
logic [31:0] reply_data;

always_ff @(posedge clk) begin
    reg_we <= 1'b0;
    rd_p1  <= 1'b0;
    rd_p2  <= rd_p1;
    if (rst) begin
        reply_pending <= 1'b0;
        reg_addr      <= '0;
    end else begin
        if (cmd_ok) begin
            reg_addr  <= rbuf[2];
            reg_wdata <= {rbuf[6], rbuf[5], rbuf[4], rbuf[3]};
            reg_we    <= rbuf[1] == 8'd1;
            rd_p1     <= rbuf[1] == 8'd2;
        end
        if (rd_p2) begin
            reply_idx     <= reg_addr;
            reply_data    <= reg_rdata;
            reply_pending <= 1'b1;
        end else if (reply_taken) begin
            reply_pending <= 1'b0;
        end
    end
end

// ================================================================ tick
logic [31:0] tcount;
logic        tick_pending, tick_taken, tick_missed, smp_lost_flag;

always_ff @(posedge clk) begin
    if (rst || tel_period == 0) begin
        tcount       <= '0;
        tick_pending <= 1'b0;
        tick_missed  <= 1'b0;
    end else begin
        if (tcount >= tel_period - 1) begin
            tcount       <= '0;
            tick_pending <= 1'b1;
            if (tick_pending && !tick_taken) tick_missed <= 1'b1;
        end else begin
            tcount <= tcount + 1'b1;
            if (tick_taken) tick_pending <= 1'b0;
        end
        if (tick_taken) tick_missed <= 1'b0;
    end
end

// ================================================================ TX
typedef enum logic [1:0] {T_IDLE, T_BODY, T_END} tstate_t;
typedef enum logic [2:0] {F_HDR, F_CTR, F_CTX, F_REC, F_CRC} field_t;
typedef enum logic [1:0] {K_REPLY, K_CNT, K_SMP} kind_t;

tstate_t     tstate;
field_t      field;
kind_t       kind;
logic [111:0] fv;
logic [3:0]  fbytes;              // bytes left in the current field
logic [7:0]  crc, seq, esc_byte;
logic        esc_pend;
logic [3:0]  ci;                  // counter being sent
logic        tsc_phase;           // the TSC pseudo-field is being sent
logic [4:0]  nrec;                // sample records left

// next counter with its mask bit set, at or after `from`; NCTR if none
function automatic logic [3:0] next_ctr(input logic [15:0] m, input logic [4:0] from);
    logic [3:0] r;
    r = 4'(NCTR);
    for (int i = NCTR - 1; i >= 0; i--) if (m[i] && i >= from) r = 4'(i);
    return r;
endfunction

logic [3:0] ctr_next;
assign ctr_next = tsc_phase ? next_ctr(tel_mask, 5'd0) : next_ctr(tel_mask, 5'(ci) + 5'd1);
// tel_value follows tel_sel combinationally: the counter the loader takes next
assign tel_sel = ctr_next;

wire        can_emit = !tx_valid;
wire        start_reply = tstate == T_IDLE && can_emit && reply_pending;
wire        start_cnt   = tstate == T_IDLE && can_emit && !reply_pending && tick_pending;
assign      log_ready   = tstate == T_IDLE && can_emit && !reply_pending && !tick_pending;
wire        start_smp   = tstate == T_IDLE && can_emit && !reply_pending && !tick_pending &&
                          !log_valid && tel_samples && smp_valid;
wire [4:0]  smp_n = smp_level > 16'(SMP_PER_FRAME) ? 5'(SMP_PER_FRAME) : 5'(smp_level);

assign reply_taken = start_reply;
assign tick_taken  = start_cnt;
assign tel_snap    = start_cnt;

wire [7:0] raw = field == F_CRC ? crc : fv[7:0];
wire       last_of_field = fbytes == 4'd1;

always_ff @(posedge clk) begin
    smp_pop <= 1'b0;
    if (rst) begin
        tstate        <= T_IDLE;
        tx_valid      <= 1'b0;
        seq           <= '0;
        esc_pend      <= 1'b0;
        smp_lost_flag <= 1'b0;
    end else begin
        if (smp_lost_pulse) smp_lost_flag <= 1'b1;
        if (tx_valid && tx_ready) tx_valid <= 1'b0;

        case (tstate)
        T_IDLE: if (can_emit) begin
            if (start_reply || start_cnt || start_smp) begin
                tx_data  <= 8'h00;           // opening delimiter
                tx_valid <= 1'b1;
                tstate   <= T_BODY;
                field    <= F_HDR;
                crc      <= 8'h00;
                seq      <= seq + 1'b1;
                if (start_reply) begin
                    kind   <= K_REPLY;
                    fv     <= 112'({reply_data, reply_idx, seq, 8'h12});
                    fbytes <= 4'd7;
                end else if (start_cnt) begin
                    kind   <= K_CNT;
                    // tel_snap captures counters, TSC and context this cycle;
                    // the TSC field is loaded after the header
                    fv     <= 112'({tel_mask, 4'd0, tick_missed, smp_lost_flag,
                                    any_overflow, frozen, seq, 8'h10});
                    fbytes <= 4'd5;
                    smp_lost_flag <= 1'b0;
                end else begin
                    kind   <= K_SMP;
                    fv     <= 112'({3'd0, smp_n, seq, 8'h11});
                    fbytes <= 4'd3;
                    nrec   <= smp_n;
                end
            end else if (log_valid) begin
                tx_data  <= log_data;
                tx_valid <= 1'b1;
            end
        end

        T_BODY: if (can_emit) begin
            if (esc_pend) begin
                tx_data  <= esc_byte;
                tx_valid <= 1'b1;
                esc_pend <= 1'b0;
            end else begin
                tx_valid <= 1'b1;
                if (raw == 8'h00 || raw == 8'hDB) begin
                    tx_data  <= 8'hDB;
                    esc_byte <= raw == 8'h00 ? 8'hDC : 8'hDD;
                    esc_pend <= 1'b1;
                end else begin
                    tx_data <= raw;
                end
                if (field != F_CRC) crc <= crc8_step(crc, raw);
                fv     <= fv >> 8;
                fbytes <= fbytes - 1'b1;

                if (last_of_field) begin
                    // load the next field
                    case (field)
                    F_HDR: begin
                        if (kind == K_REPLY) begin
                            begin field <= F_CRC; fbytes <= 4'd1; end
                        end else if (kind == K_CNT) begin
                            // TSC goes out as a pseudo-field before the counters
                            field  <= F_CTR;
                            fv     <= 112'(tel_tsc);
                            fbytes <= 4'd4;
                            tsc_phase <= 1'b1;
                        end else begin
                            if (nrec != 0) begin
                                field   <= F_REC;
                                fv      <= smp_data;
                                fbytes  <= 4'd14;
                                smp_pop <= 1'b1;
                                nrec    <= nrec - 1'b1;
                            end else begin field <= F_CRC; fbytes <= 4'd1; end
                        end
                    end
                    F_CTR: begin
                        tsc_phase <= 1'b0;
                        if (ctr_next < 4'(NCTR)) begin
                            fv     <= 112'(tel_value);
                            fbytes <= 4'd4;
                            ci     <= ctr_next;
                        end else begin
                            field  <= F_CTX;
                            fv     <= 112'({tel_eip, tel_cs, 3'd0, tel_mode});
                            fbytes <= 4'd7;
                        end
                    end
                    F_CTX: begin field <= F_CRC; fbytes <= 4'd1; end
                    F_REC: begin
                        if (nrec != 0) begin
                            fv      <= smp_data;
                            fbytes  <= 4'd14;
                            smp_pop <= 1'b1;
                            nrec    <= nrec - 1'b1;
                        end else begin field <= F_CRC; fbytes <= 4'd1; end
                    end
                    F_CRC: tstate <= T_END;
                    default: ;
                    endcase
                end
            end
        end

        T_END: if (can_emit) begin
            tx_valid <= 1'b1;
            if (esc_pend) begin
                tx_data  <= esc_byte;
                esc_pend <= 1'b0;
            end else begin
                tx_data <= 8'h00;            // closing delimiter
                tstate  <= T_IDLE;
            end
        end
        default: tstate <= T_IDLE;
        endcase
    end
end

endmodule
