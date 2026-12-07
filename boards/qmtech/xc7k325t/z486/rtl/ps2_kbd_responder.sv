// A PS/2 keyboard with no keys: answers the host's commands so the BIOS's
// keyboard_init passes (rombios panics with "Keyboard error" when the reset
// command 0xFF gets no 0xFA/0xAA). The replies follow z486_MiSTer's Verilator
// model (verilator/main.cpp, handle_kbd_host_cmd). The PS/2 line itself is
// z486_ps2_device from the chipset (src/common/ps2_device.v), wired to
// system.sv's ps2_kb* ports the way z486_mister_sim.sv wires it.
//
// key_data/key_we push scancode bytes (set 2) from a key source; key_ready is
// high while the device has nothing queued (its FIFO is 32 bytes and a host
// command clears it), so a source can push a whole key at once.

module ps2_kbd_responder #(
    parameter int SYS_FREQ = 75_000_000
) (
    input  logic       clk,
    input  logic       reset,

    // to system.sv
    output logic       kbclk_to_pc,     // system ps2_kbclk_in
    output logic       kbdat_to_pc,     // system ps2_kbdat_in
    input  logic       kbclk_from_pc,   // system ps2_kbclk_out
    input  logic       kbdat_from_pc,   // system ps2_kbdat_out

    input  logic [7:0] key_data,
    input  logic       key_we,
    output logic       key_ready
);

// PS/2 bit clock: ~12.5 kHz, as in the simulation top.
localparam int PS2DIV = SYS_FREQ / 25_000;
logic [$clog2(PS2DIV+1)-1:0] div;
logic ps2_clk;
always_ff @(posedge clk) begin
    if (div == PS2DIV[$bits(div)-1:0]) begin
        div <= '0;
        ps2_clk <= !ps2_clk;
    end else begin
        div <= div + 1'b1;
    end
end
initial begin div = '0; ps2_clk = 1'b0; end

logic [8:0] host_data;       // [8] valid
logic       host_rd;
logic [7:0] dev_wdata;
logic       dev_we;
logic       tx_empty;

z486_ps2_device kbd (
    .clk_sys     (clk),
    .reset       (reset),
    .wdata       (dev_wdata),
    .we          (dev_we),
    .ps2_clk     (ps2_clk),
    .ps2_clk_out (kbclk_to_pc),
    .ps2_dat_out (kbdat_to_pc),
    .tx_empty    (tx_empty),
    .ps2_clk_in  (kbclk_from_pc),
    .ps2_dat_in  (kbdat_from_pc),
    .rdata       (host_data),
    .rd          (host_rd)
);

// Replies are queued up to three bytes deep, then fed to the device's FIFO
// one per clock, after any pending key byte.
logic [23:0] reply;          // next byte in [7:0]
logic [1:0]  reply_len;
logic        pending_arg;
logic [7:0]  pending_cmd;
logic [1:0]  scan_set;

assign key_ready = tx_empty && reply_len == 0 && !dev_we && !pending_arg;

always_ff @(posedge clk) begin
    host_rd <= 1'b0;
    dev_we  <= 1'b0;

    if (reset) begin
        reply_len   <= '0;
        pending_arg <= 1'b0;
        pending_cmd <= '0;
        scan_set    <= 2'd2;
    end else if (key_we) begin
        dev_wdata <= key_data;
        dev_we    <= 1'b1;
    end else if (reply_len != 0) begin
        dev_wdata <= reply[7:0];
        dev_we    <= 1'b1;
        reply     <= reply >> 8;
        reply_len <= reply_len - 1'b1;
    end else if (host_data[8] && !host_rd) begin
        host_rd <= 1'b1;                  // clears host_data[8]
        if (!pending_arg) begin
            pending_cmd <= host_data[7:0];
            case (host_data[7:0])
                8'hFF: begin scan_set <= 2'd2; reply <= {8'h00, 8'hAA, 8'hFA}; reply_len <= 2'd2; end
                8'hF2: begin reply <= {8'h83, 8'hAB, 8'hFA}; reply_len <= 2'd3; end
                8'hF0, 8'hF3, 8'hED: begin
                    reply <= {16'h0, 8'hFA}; reply_len <= 2'd1; pending_arg <= 1'b1;
                end
                8'hF6: begin scan_set <= 2'd2; reply <= {16'h0, 8'hFA}; reply_len <= 2'd1; end
                8'hF4, 8'hF5, 8'hFA: begin reply <= {16'h0, 8'hFA}; reply_len <= 2'd1; end
                8'hEE: begin reply <= {16'h0, 8'hEE}; reply_len <= 2'd1; end
                default: begin reply <= {16'h0, 8'hFE}; reply_len <= 2'd1; end
            endcase
        end else begin
            pending_arg <= 1'b0;
            case (pending_cmd)
                8'hF0:
                    if (host_data[7:0] == 8'h00) begin
                        reply <= {8'h0, 6'h0, scan_set, 8'hFA}; reply_len <= 2'd2;
                    end else if (host_data[7:0] <= 8'h03) begin
                        scan_set <= host_data[1:0];
                        reply <= {16'h0, 8'hFA}; reply_len <= 2'd1;
                    end else begin
                        reply <= {16'h0, 8'hFE}; reply_len <= 2'd1;
                    end
                default: begin reply <= {16'h0, 8'hFA}; reply_len <= 2'd1; end
            endcase
        end
    end
end

endmodule
