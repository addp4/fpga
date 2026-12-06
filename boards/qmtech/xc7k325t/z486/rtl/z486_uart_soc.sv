// Small z486 system for bring-up, modelled on upstream z486_led_demo_soc but
// with RAM and a serial port:
//
//   Memory, EXT_RAM = 0 (block RAM build):
//            0x00000-0x0FFFF        64 KB RAM (block RAM, byte writes)
//   Memory, EXT_RAM = 1 (DDR3 build):
//            0x00000000-0x07FFFFFF  128 MB RAM on the mem_* port (to
//                                   z486_ddr_axi_bridge mem0), except the
//                                   ROM window below. 128 MB is z486's limit:
//                                   its L1 tags hold 27 address bits
//                                   (PHYS_ADDR_BITS), so higher addresses
//                                   alias in the cache. 0x08000000 up reads
//                                   0xFFFFFFFF.
//   Both:    0xF0000-0xFFFFF        64 KB firmware ROM, also aliased at
//            0xFFFF0000-0xFFFFFFFF  (reset vector)
//            anything else reads as 0xFFFFFFFF, writes are dropped
//   I/O      0x80                   POST/LED latch (write)
//            0x88                   free-running CPU cycle counter (32-bit
//                                   read; not a PC device)
//            0x3F8                  COM1 THR (write) / RBR (read)
//            0x3FD                  COM1 LSR (read): bit0 data ready,
//                                   bit5 THR empty, bit6 transmitter empty
//            other COM1 registers   read 0, writes ignored
//
// The COM1 subset is 16550-compatible for polled I/O, so firmware written for
// it also works on the real PC chipset's UART later.
//
// z486 bus (from z486_led_demo_soc): a request is accepted when valid and
// ready are both high. Writes complete on acceptance. A read returns
// burstcount (0 means 1) sequential 32-bit words, each marked by resp_valid,
// or, for an L1 line fill (line_read), may instead return the whole 16-byte
// line at once on line_din/line_resp_valid. The external RAM port does the
// latter: with LINE_WRAP = 0 (the default) the L1 only issues aligned 4-word
// line fills and single-word reads, which map one-to-one onto the bridge's
// mem0 port.

`include "z486_platform.svh"

module z486_uart_soc #(
    parameter [6:0] CLOCK_RATE_MHZ = 7'd75,
    parameter       ENABLE_X87     = 1'b0,
    parameter       FIRMWARE_HEX   = "firmware.hex",
    parameter int   UART_CLKS_PER_BIT = 651,    // 75 MHz / 115200
    parameter bit   EXT_RAM        = 1'b0
) (
    input  logic         clk,
    input  logic         reset_n,
    output logic [7:0]   post_code,
    output logic         uart_tx,
    input  logic         uart_rx,
    output logic         triple_fault,
    output logic [15:0]  dbg_cs,
    output logic [31:0]  dbg_eip,

    // External RAM (EXT_RAM = 1): z486_ddr_axi_bridge mem0 port, same clock.
    output logic         mem_valid,
    output logic         mem_write,
    output logic [31:0]  mem_addr,
    output logic [31:0]  mem_din,
    output logic [3:0]   mem_be,
    output logic         mem_line_read,
    input  logic         mem_ready,
    input  logic [31:0]  mem_dout,
    input  logic         mem_resp_valid,
    input  logic [127:0] mem_line_dout,
    input  logic         mem_line_resp_valid
);

// ------------------------------------------------------------------ CPU bus
logic [31:2] cpu_addr;
logic  [3:0] cpu_be;
logic  [7:0] cpu_burstcount;
logic [31:0] cpu_din, cpu_dout;
logic        cpu_valid, cpu_ready, cpu_write, cpu_io, cpu_resp_valid, cpu_inta;
logic        cpu_line_read;

wire [31:0] byte_addr = {cpu_addr, 2'b00};
wire rom_window = byte_addr[31:16] == 16'hffff || byte_addr[31:16] == 16'h000f;
wire req_rom  = !cpu_io && rom_window;
wire req_ram  = !EXT_RAM && !cpu_io && (byte_addr[31:16] == 16'h0000);
wire req_ext  = EXT_RAM && !cpu_io && !cpu_inta && !rom_window &&
                byte_addr[31:27] == 5'h00;      // below 128 MB
wire req_post = cpu_io && byte_addr[15:2] == 14'(16'h0080 >> 2) && cpu_be[0];
wire req_cnt  = cpu_io && byte_addr[15:2] == 14'(16'h0088 >> 2);
wire req_com1 = cpu_io && byte_addr[15:3] == 13'(16'h03f8 >> 3);

// Port number of the lowest enabled byte lane.
function automatic logic [1:0] lane(input logic [3:0] be);
    casez (be)
        4'b???1: lane = 2'd0;
        4'b??10: lane = 2'd1;
        4'b?100: lane = 2'd2;
        default: lane = 2'd3;
    endcase
endfunction
wire [15:0] port = {byte_addr[15:2], lane(cpu_be)};
wire [7:0]  wbyte = cpu_dout[8*lane(cpu_be) +: 8];

// ------------------------------------------------------------------ memories
typedef enum logic [1:0] {SRC_NONE, SRC_ROM, SRC_RAM, SRC_IO} src_t;

logic        read_active;      // local read (ROM, block RAM, I/O) in progress
logic        ext_pending;      // external RAM read accepted, no response yet
logic        local_resp_valid;
logic [7:0]  read_beats_left;
logic [13:0] read_word;
src_t        read_src;
logic [31:0] io_rdata;
logic [31:0] rom_q, ram_q;
logic [31:0] cycles;

// Local reads and external reads never overlap, so their responses can share
// the CPU's response path without arbitration.
wire local_ready = !read_active && !ext_pending;
assign cpu_ready = req_ext ? (local_ready && mem_ready) : local_ready;

assign mem_valid     = cpu_valid && req_ext && local_ready;
assign mem_write     = cpu_write;
assign mem_addr      = byte_addr;
assign mem_din       = cpu_dout;
assign mem_be        = cpu_be;
assign mem_line_read = cpu_line_read;

z486_demo_rom #(.INIT_HEX(FIRMWARE_HEX)) rom (
    .clk(clk), .address(read_word), .q(rom_q));

generate if (!EXT_RAM) begin : bram
    `Z486_BLOCK_RAM logic [31:0] ram [0:16383];
    wire ram_we = cpu_valid && cpu_ready && cpu_write && req_ram;
    always_ff @(posedge clk) begin
        for (int b = 0; b < 4; b++)
            if (ram_we && cpu_be[b]) ram[cpu_addr[15:2]][8*b +: 8] <= cpu_dout[8*b +: 8];
        ram_q <= ram[read_word];
    end
end else begin : no_bram
    assign ram_q = 32'hffff_ffff;
end endgenerate

always_comb begin
    if (EXT_RAM && mem_resp_valid)
        cpu_din = mem_dout;
    else case (read_src)
        SRC_ROM: cpu_din = rom_q;
        SRC_RAM: cpu_din = ram_q;
        SRC_IO:  cpu_din = io_rdata;
        default: cpu_din = 32'hffff_ffff;
    endcase
end
assign cpu_resp_valid = local_resp_valid || (EXT_RAM && mem_resp_valid);

// ------------------------------------------------------------------ COM1
logic [7:0] thr;          // byte waiting for the transmitter
logic       thr_full;
logic       tx_ready;
logic [7:0] rbr, rx_data;
logic       rbr_full, rx_valid;
logic       tx_start;

uart_tx #(.CLKS_PER_BIT(UART_CLKS_PER_BIT)) com1_tx (
    .clk(clk), .rst(!reset_n), .data(thr), .valid(tx_start),
    .ready(tx_ready), .tx(uart_tx));

uart_rx #(.CLKS_PER_BIT(UART_CLKS_PER_BIT)) com1_rx (
    .clk(clk), .rst(!reset_n), .rx(uart_rx), .data(rx_data),
    .valid(rx_valid));

assign tx_start = thr_full && tx_ready;

// ------------------------------------------------------------------ control
always_ff @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        local_resp_valid <= 1'b0;
        read_active     <= 1'b0;
        ext_pending     <= 1'b0;
        read_beats_left <= '0;
        read_word       <= '0;
        read_src        <= SRC_NONE;
        io_rdata        <= '0;
        post_code       <= 8'h00;
        thr_full        <= 1'b0;
        rbr_full        <= 1'b0;
        cycles          <= '0;
    end else begin
        local_resp_valid <= 1'b0;
        cycles <= cycles + 1'b1;

        if (tx_start) thr_full <= 1'b0;
        if (rx_valid) begin
            rbr      <= rx_data;
            rbr_full <= 1'b1;
        end

        if (EXT_RAM) begin
            if (mem_valid && mem_ready && !cpu_write)
                ext_pending <= 1'b1;
            else if (mem_resp_valid || mem_line_resp_valid)
                ext_pending <= 1'b0;
        end

        if (cpu_valid && cpu_ready && !req_ext) begin
            if (cpu_write) begin
                if (req_post) post_code <= cpu_dout[7:0];
                if (req_com1 && port == 16'h03f8 && !thr_full) begin
                    thr      <= wbyte;   // dropped if THR is full: poll LSR first
                    thr_full <= 1'b1;
                end
            end else begin
                read_active     <= 1'b1;
                read_beats_left <= (cpu_burstcount == 0) ? 8'd1 : cpu_burstcount;
                read_word       <= cpu_addr[15:2];
                read_src        <= req_rom ? SRC_ROM : req_ram ? SRC_RAM :
                                   (req_com1 || req_cnt) ? SRC_IO : SRC_NONE;
                io_rdata        <= '0;
                if (req_cnt) io_rdata <= cycles;
                if (req_com1) begin
                    case (port)
                        16'h03f8: begin
                            io_rdata <= {4{rbr}};   // same byte in every lane
                            rbr_full <= rx_valid;   // a byte arriving now stays
                        end
                        16'h03fd: io_rdata <= {4{1'b0,
                                               !thr_full && tx_ready,  // TEMT
                                               !thr_full,              // THRE
                                               4'b0000,
                                               rbr_full}};             // DR
                        default:  io_rdata <= '0;
                    endcase
                end
            end
        end

        if (read_active) begin
            local_resp_valid <= 1'b1;
            read_word        <= read_word + 14'd1;
            if (read_beats_left == 8'd1) begin
                read_active     <= 1'b0;
                read_beats_left <= '0;
            end else begin
                read_beats_left <= read_beats_left - 8'd1;
            end
        end
    end
end

// ------------------------------------------------------------------ CPU
z486 #(
    .ENABLE_X87(ENABLE_X87),
    .CLOCK_RATE_MHZ(CLOCK_RATE_MHZ)
) cpu (
    .clk(clk),
    .reset_n(reset_n),
    .device_mmio_enable(1'b0),
    .device_mmio_base('0),
    .addr(cpu_addr),
    .be(cpu_be),
    .burstcount(cpu_burstcount),
    .line_read(cpu_line_read),
    .din(cpu_din),
    .line_din(EXT_RAM ? mem_line_dout : 128'd0),
    .dout(cpu_dout),
    .valid(cpu_valid),
    .ready(cpu_ready),
    .write(cpu_write),
    .io(cpu_io),
    .resp_valid(cpu_resp_valid),
    .line_resp_valid(EXT_RAM && mem_line_resp_valid),
    .intr(1'b0),
    .nmi(1'b0),
    .inta(cpu_inta),
    .x87_ferr(),
    .x87_ignne(1'b0),
    .snoop_addr(32'd0),
    .snoop_valid(1'b0),
    .a20_enable(1'b1),
    .cpu_speed_sel(3'd0),
    .fast_off_req(1'b0),
    .cache_off_req(1'b0),
    .x87_off_req(1'b0),
    .single_step(1'b0),
    .dbg_CS(dbg_cs),
    .dbg_EIP(dbg_eip),
    .dbg_CS_base(),
    .dbg_pe(),
    .dbg_vm(),
    .dbg_x87_state(),
    .triple_fault_reset(triple_fault)
);

endmodule
