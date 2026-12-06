// Minimal 8N1 UART transmitter and receiver.
// CLKS_PER_BIT = clock frequency / baud rate (e.g. 50 MHz / 115200 = 434).

module uart_tx #(
    parameter int CLKS_PER_BIT = 434
) (
    input  logic       clk,
    input  logic       rst,
    input  logic [7:0] data,
    input  logic       valid,     // accepted when ready is high
    output logic       ready,
    output logic       tx         // idles high
);

logic [$clog2(CLKS_PER_BIT)-1:0] clk_count;
logic [3:0] bit_index;            // 0 = start, 1..8 = data, 9 = stop
logic [8:0] shift;                // {data, start bit}
logic       busy;

assign ready = !busy;

always_ff @(posedge clk) begin
    if (rst) begin
        busy <= 1'b0;
        tx   <= 1'b1;
    end else if (!busy) begin
        tx <= 1'b1;
        if (valid) begin
            shift     <= {data, 1'b0};
            busy      <= 1'b1;
            bit_index <= '0;
            clk_count <= '0;
            tx        <= 1'b0;    // start bit
        end
    end else if (clk_count != CLKS_PER_BIT - 1) begin
        clk_count <= clk_count + 1'b1;
    end else begin
        clk_count <= '0;
        if (bit_index == 4'd9) begin
            busy <= 1'b0;         // stop bit done
        end else begin
            bit_index <= bit_index + 1'b1;
            if (bit_index == 4'd8) begin
                tx <= 1'b1;       // stop bit
            end else begin
                shift <= {1'b1, shift[8:1]};
                tx    <= shift[1];
            end
        end
    end
end

endmodule


module uart_rx #(
    parameter int CLKS_PER_BIT = 434
) (
    input  logic       clk,
    input  logic       rst,
    input  logic       rx,        // asynchronous input
    output logic [7:0] data,
    output logic       valid      // one-cycle pulse per received byte
);

(* ASYNC_REG = "TRUE" *) logic [1:0] rx_sync;
always_ff @(posedge clk) rx_sync <= {rx_sync[0], rx};
wire rx_s = rx_sync[1];

logic [$clog2(CLKS_PER_BIT)-1:0] clk_count;
logic [3:0] bit_index;
logic [7:0] shift;
logic       active;

always_ff @(posedge clk) begin
    valid <= 1'b0;
    if (rst) begin
        active <= 1'b0;
    end else if (!active) begin
        if (!rx_s) begin          // start bit edge: sample mid-bit
            active    <= 1'b1;
            clk_count <= ($clog2(CLKS_PER_BIT))'(CLKS_PER_BIT / 2);
            bit_index <= '0;
        end
    end else if (clk_count != CLKS_PER_BIT - 1) begin
        clk_count <= clk_count + 1'b1;
    end else begin
        clk_count <= '0;
        if (bit_index == 4'd0) begin
            if (rx_s) active <= 1'b0;          // glitch, not a start bit
            else      bit_index <= 4'd1;
        end else if (bit_index <= 4'd8) begin
            shift     <= {rx_s, shift[7:1]};
            bit_index <= bit_index + 1'b1;
        end else begin                          // stop bit
            active <= 1'b0;
            if (rx_s) begin
                data  <= shift;
                valid <= 1'b1;
            end
        end
    end
end

endmodule
