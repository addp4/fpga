// AXI4 memory tester: writes the whole address space in INCR bursts, reads it
// back and compares, forever. Each pass uses a new seed.
//
// Data for each 32-bit word = (word address) XOR seed. Pass 0 has seed 0, so
// every word holds its own address (catches address-line faults and
// aliasing); later seeds add 0x9E3779B9 per pass so every data bit is driven
// both ways.
//
// One burst in flight at a time: simple, and plenty for a correctness test.

module axi_mem_tester #(
    parameter int ADDR_W      = 28,     // byte address; 2^ADDR_W bytes tested
    parameter int DATA_W      = 128,
    parameter int ID_W        = 4,
    parameter int BURST_BEATS = 16
) (
    input  logic                  clk,
    input  logic                  rst,          // synchronous, active high

    output logic [ID_W-1:0]       awid,
    output logic [ADDR_W-1:0]     awaddr,
    output logic [7:0]            awlen,
    output logic [2:0]            awsize,
    output logic [1:0]            awburst,
    output logic                  awlock,
    output logic [3:0]            awcache,
    output logic [2:0]            awprot,
    output logic [3:0]            awqos,
    output logic                  awvalid,
    input  logic                  awready,

    output logic [DATA_W-1:0]     wdata,
    output logic [DATA_W/8-1:0]   wstrb,
    output logic                  wlast,
    output logic                  wvalid,
    input  logic                  wready,

    input  logic [ID_W-1:0]       bid,
    input  logic [1:0]            bresp,
    input  logic                  bvalid,
    output logic                  bready,

    output logic [ID_W-1:0]       arid,
    output logic [ADDR_W-1:0]     araddr,
    output logic [7:0]            arlen,
    output logic [2:0]            arsize,
    output logic [1:0]            arburst,
    output logic                  arlock,
    output logic [3:0]            arcache,
    output logic [2:0]            arprot,
    output logic [3:0]            arqos,
    output logic                  arvalid,
    input  logic                  arready,

    input  logic [ID_W-1:0]       rid,
    input  logic [DATA_W-1:0]     rdata,
    input  logic [1:0]            rresp,
    input  logic                  rlast,
    input  logic                  rvalid,
    output logic                  rready,

    output logic [31:0]           pass_count,     // completed write+read passes
    output logic [31:0]           error_count,    // mismatching beats
    output logic                  data_error,     // sticky: any mismatch
    output logic                  resp_error,     // sticky: SLVERR/DECERR seen
    output logic                  reading,        // 1 during the read half
    output logic [ADDR_W-1:0]     first_err_addr
);

localparam int BEAT_BYTES  = DATA_W / 8;
localparam int BURST_BYTES = BEAT_BYTES * BURST_BEATS;
localparam int WORDS       = DATA_W / 32;
localparam logic [ADDR_W-1:0] LAST_BURST = {ADDR_W{1'b1}} & ~ADDR_W'(BURST_BYTES - 1);
localparam logic [31:0] SEED_STEP = 32'h9E37_79B9;

function automatic logic [DATA_W-1:0] pattern(input logic [ADDR_W-1:0] byte_addr,
                                              input logic [31:0]       seed);
    logic [31:0] wa;
    for (int k = 0; k < WORDS; k++) begin
        wa = 32'(byte_addr >> 2) + 32'(k);
        pattern[k*32 +: 32] = wa ^ seed;
    end
endfunction

typedef enum logic [2:0] {S_AW, S_W, S_B, S_AR, S_R} state_t;
state_t state;

logic [ADDR_W-1:0] burst_addr;
logic [7:0]        beat;
logic [31:0]       seed;
wire  [ADDR_W-1:0] beat_addr = burst_addr + ADDR_W'(beat) * ADDR_W'(BEAT_BYTES);

// Fixed AXI attributes
assign awid    = '0;
assign awaddr  = burst_addr;
assign awlen   = 8'(BURST_BEATS - 1);
assign awsize  = 3'($clog2(BEAT_BYTES));
assign awburst = 2'b01;                 // INCR
assign awlock  = 1'b0;
assign awcache = 4'b0011;
assign awprot  = 3'b000;
assign awqos   = 4'b0000;
assign arid    = '0;
assign araddr  = burst_addr;
assign arlen   = awlen;
assign arsize  = awsize;
assign arburst = awburst;
assign arlock  = 1'b0;
assign arcache = awcache;
assign arprot  = awprot;
assign arqos   = awqos;

assign awvalid = (state == S_AW);
assign wvalid  = (state == S_W);
assign wdata   = pattern(beat_addr, seed);
assign wstrb   = '1;
assign wlast   = (beat == 8'(BURST_BEATS - 1));
assign bready  = (state == S_B);
assign arvalid = (state == S_AR);
assign rready  = (state == S_R);
assign reading = (state == S_AR) || (state == S_R);

// Compare one cycle after capture, to keep the 128-bit compare off the
// AXI handshake path.
logic              chk_valid;
logic [DATA_W-1:0] chk_got, chk_exp;
logic [ADDR_W-1:0] chk_addr;

always_ff @(posedge clk) begin
    if (rst) begin
        state          <= S_AW;
        burst_addr     <= '0;
        beat           <= '0;
        seed           <= '0;
        pass_count     <= '0;
        error_count    <= '0;
        data_error     <= 1'b0;
        resp_error     <= 1'b0;
        first_err_addr <= '0;
        chk_valid      <= 1'b0;
    end else begin
        chk_valid <= 1'b0;

        case (state)
        S_AW: if (awready) begin
            beat  <= '0;
            state <= S_W;
        end
        S_W: if (wready) begin
            if (wlast) state <= S_B;
            else       beat  <= beat + 8'd1;
        end
        S_B: if (bvalid) begin
            if (bresp != 2'b00) resp_error <= 1'b1;
            if (burst_addr == LAST_BURST) begin
                burst_addr <= '0;
                state      <= S_AR;
            end else begin
                burst_addr <= burst_addr + ADDR_W'(BURST_BYTES);
                state      <= S_AW;
            end
        end
        S_AR: if (arready) begin
            beat  <= '0;
            state <= S_R;
        end
        S_R: if (rvalid) begin
            chk_valid <= 1'b1;
            chk_got   <= rdata;
            chk_exp   <= pattern(beat_addr, seed);
            chk_addr  <= beat_addr;
            if (rresp != 2'b00) resp_error <= 1'b1;
            if (rlast) begin
                if (burst_addr == LAST_BURST) begin
                    burst_addr <= '0;
                    pass_count <= pass_count + 32'd1;
                    seed       <= seed + SEED_STEP;
                    state      <= S_AW;
                end else begin
                    burst_addr <= burst_addr + ADDR_W'(BURST_BYTES);
                    state      <= S_AR;
                end
            end else begin
                beat <= beat + 8'd1;
            end
        end
        default: state <= S_AW;
        endcase

        if (chk_valid && chk_got != chk_exp) begin
            error_count <= error_count + 32'd1;
            if (!data_error) first_err_addr <= chk_addr;
            data_error <= 1'b1;
        end
    end
end

endmodule
