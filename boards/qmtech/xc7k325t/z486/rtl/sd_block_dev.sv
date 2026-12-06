// SD card block device for the ATA host: z486_MiSTer's native 4-bit SD driver
// (src/soc/driver_sd, from ao486) in its own clock domain, an 8 KB sector
// buffer shared with the PC clock domain, and XPM handshakes between them.
//
// driver_sd toggles the SD clock every clk_sd cycle, so clk_sd = 25 MHz gives
// a 12.5 MHz SD clock (ao486 ran it at 15 MHz). It initializes the card by
// itself after reset (SDHC/SDXC only), with no slow identification phase.
//
// PC side (clk): the card's init result, then commands of 1-16 sectors:
//   cmd_valid (while !busy) with cmd_write, cmd_lba, cmd_count
//   -> done pulse, error. Sector n of a command sits at buffer words
//   n*128 .. n*128+127 (32-bit, little-endian bytes).

module sd_block_dev (
    input  logic        clk,          // PC clock
    input  logic        clk_sd,       // 25 MHz
    input  logic        sd_reset_n,   // async; clk_sd domain is synchronized here

    // card status (clk domain)
    output logic        init_done,    // driver_sd finished its init attempt
    output logic        init_ok,      // ... successfully (valid once init_done)

    // commands (clk domain)
    input  logic        cmd_valid,
    input  logic        cmd_write,
    input  logic [31:0] cmd_lba,
    input  logic [4:0]  cmd_count,    // 1..16
    output logic        busy,
    output logic        done,         // one-cycle pulse
    output logic        error,        // with done

    // sector buffer, clk domain port (1-cycle read latency)
    input  logic [10:0] buf_addr,
    input  logic [31:0] buf_wdata,
    input  logic        buf_we,
    output logic [31:0] buf_rdata,

    // SD card pins
    output logic        sd_clk,
    inout  wire         sd_cmd,
    inout  wire  [3:0]  sd_dat
);

// ---------------------------------------------------------------- resets
logic [2:0] sd_rst_pipe;
always_ff @(posedge clk_sd or negedge sd_reset_n)
    if (!sd_reset_n) sd_rst_pipe <= '0;
    else             sd_rst_pipe <= {sd_rst_pipe[1:0], 1'b1};
wire rst_n_sd = sd_rst_pipe[2];

// ---------------------------------------------------------------- buffer
(* ram_style = "block" *) logic [31:0] sector_buf [0:2047];

logic [10:0] a_addr;
logic [31:0] a_wdata, a_rdata;
logic        a_we;
always_ff @(posedge clk_sd) begin
    if (a_we) sector_buf[a_addr] <= a_wdata;
    a_rdata <= sector_buf[a_addr];
end
always_ff @(posedge clk) begin
    if (buf_we) sector_buf[buf_addr] <= buf_wdata;
    buf_rdata <= sector_buf[buf_addr];
end

// ---------------------------------------------------------------- driver_sd
logic [1:0]  avs_address;
logic        avs_write;
logic [31:0] avs_writedata, avs_readdata;
logic [31:0] avm_address, avm_writedata;
logic        avm_read, avm_write, avm_readdatavalid;

driver_sd sd (
    .clk               (clk_sd),
    .rst_n             (rst_n_sd),
    .avs_address       (avs_address),
    .avs_read          (1'b0),
    .avs_readdata      (avs_readdata),
    .avs_write         (avs_write),
    .avs_writedata     (avs_writedata),
    .avm_address       (avm_address),
    .avm_waitrequest   (1'b0),
    .avm_read          (avm_read),
    .avm_readdata      (a_rdata),
    .avm_readdatavalid (avm_readdatavalid),
    .avm_write         (avm_write),
    .avm_writedata     (avm_writedata),
    .sd_clk            (sd_clk),
    .sd_cmd            (sd_cmd),
    .sd_dat            (sd_dat)
);

// DMA goes to the buffer: byte address -> word index; reads answer next cycle.
assign a_addr  = avm_address[12:2];
assign a_wdata = avm_writedata;
assign a_we    = avm_write;
always_ff @(posedge clk_sd) avm_readdatavalid <= avm_read;

// ---------------------------------------------------------------- command CDC
logic        cmd_send, cmd_rcv;
logic        cmd_req_sd, cmd_ack_sd;
logic [37:0] cmd_sd;

xpm_cdc_handshake #(
    .DEST_EXT_HSK (1), .DEST_SYNC_FF (3), .SRC_SYNC_FF (3), .WIDTH (38)
) cmd_cdc (
    .src_clk  (clk),    .src_in  ({cmd_write, cmd_count, cmd_lba}),
    .src_send (cmd_send), .src_rcv (cmd_rcv),
    .dest_clk (clk_sd), .dest_out (cmd_sd),
    .dest_req (cmd_req_sd), .dest_ack (cmd_ack_sd));

logic rsp_send_sd, rsp_rcv_sd, rsp_error_sd;
logic rsp_req;
logic rsp_error;
xpm_cdc_handshake #(
    .DEST_EXT_HSK (0), .DEST_SYNC_FF (3), .SRC_SYNC_FF (3), .WIDTH (1)
) rsp_cdc (
    .src_clk  (clk_sd), .src_in  (rsp_error_sd),
    .src_send (rsp_send_sd), .src_rcv (rsp_rcv_sd),
    .dest_clk (clk),    .dest_out (rsp_error),
    .dest_req (rsp_req), .dest_ack (1'b0));

logic [1:0] init_sd;          // {done, ok}, each set once
logic [1:0] init_sync;
xpm_cdc_array_single #(.DEST_SYNC_FF (3), .SRC_INPUT_REG (1), .WIDTH (2)) init_cdc (
    .src_clk (clk_sd), .src_in (init_sd), .dest_clk (clk), .dest_out (init_sync));

// init_ok is set a cycle before init_done in the SD domain; the PC side
// waits a few cycles after done before trusting ok.
logic [3:0] done_age;
always_ff @(posedge clk) begin
    if (!init_sync[1]) done_age <= '0;
    else if (!done_age[3]) done_age <= done_age + 1'b1;
end
assign init_done = done_age[3];
assign init_ok   = init_sync[0];

// PC side of the command handshake.
logic busy_r;
assign busy = busy_r || cmd_rcv;
always_ff @(posedge clk) begin
    if (cmd_valid && !busy) begin
        busy_r   <= 1'b1;
        cmd_send <= 1'b1;
    end
    if (cmd_send && cmd_rcv) cmd_send <= 1'b0;
    done  <= rsp_req;
    error <= rsp_req ? rsp_error : error;
    if (rsp_req) busy_r <= 1'b0;
end
initial begin busy_r = 1'b0; cmd_send = 1'b0; done = 1'b0; error = 1'b0; end

// ---------------------------------------------------------------- SD-side sequencer
// driver_sd status (register 0): 0 init, 1 init error, 2 idle, 3 read,
// 4 write, 5 error.
typedef enum logic [2:0] {Q_INIT, Q_IDLE, Q_REGS, Q_START, Q_WAIT, Q_RESP} q_state_t;
q_state_t q;
logic [1:0]  reg_index;
logic [2:0]  settle;
logic [37:0] cmd_hold;

always_ff @(posedge clk_sd or negedge rst_n_sd) begin
    if (!rst_n_sd) begin
        q            <= Q_INIT;
        init_sd      <= 2'b00;
        avs_address  <= 2'd0;
        avs_write    <= 1'b0;
        avs_writedata<= '0;
        cmd_ack_sd   <= 1'b0;
        rsp_send_sd  <= 1'b0;
        rsp_error_sd <= 1'b0;
        reg_index    <= '0;
        settle       <= '0;
        cmd_hold     <= '0;
    end else begin
        avs_write <= 1'b0;
        if (!cmd_req_sd) cmd_ack_sd <= 1'b0;
        if (rsp_send_sd && rsp_rcv_sd) rsp_send_sd <= 1'b0;

        case (q)
            Q_INIT: begin                         // wait for driver_sd's own init
                avs_address <= 2'd0;
                if (avs_readdata[2:0] == 3'd2) begin
                    init_sd <= 2'b01;
                    q <= Q_IDLE;
                end else if (avs_readdata[2:0] == 3'd1) begin
                    q <= Q_IDLE;
                end
            end
            Q_IDLE: begin
                init_sd[1] <= 1'b1;
                if (cmd_req_sd && !cmd_ack_sd && !rsp_send_sd && !rsp_rcv_sd) begin
                    cmd_hold   <= cmd_sd;
                    cmd_ack_sd <= 1'b1;
                    reg_index  <= 2'd0;
                    q          <= Q_REGS;
                end
            end
            Q_REGS: begin                         // base 0, lba, count
                avs_address   <= reg_index;
                avs_write     <= 1'b1;
                avs_writedata <= reg_index == 2'd0 ? 32'd0 :
                                 reg_index == 2'd1 ? cmd_hold[31:0] :
                                                     {27'd0, cmd_hold[36:32]};
                reg_index <= reg_index + 1'b1;
                if (reg_index == 2'd2) q <= Q_START;
            end
            Q_START: begin
                avs_address   <= 2'd3;
                avs_write     <= 1'b1;
                avs_writedata <= cmd_hold[37] ? 32'd3 : 32'd2;
                settle        <= '0;
                q             <= Q_WAIT;
            end
            Q_WAIT: begin
                avs_address <= 2'd0;
                if (settle != 3'd7) settle <= settle + 1'b1;
                else if (avs_readdata[2:0] == 3'd2 || avs_readdata[2:0] == 3'd5 ||
                         avs_readdata[2:0] == 3'd1) begin
                    rsp_error_sd <= avs_readdata[2:0] != 3'd2;
                    q <= Q_RESP;
                end
            end
            Q_RESP: if (!rsp_rcv_sd) begin
                rsp_send_sd <= 1'b1;
                q <= Q_IDLE;
            end
            default: q <= Q_IDLE;
        endcase
    end
end

endmodule
