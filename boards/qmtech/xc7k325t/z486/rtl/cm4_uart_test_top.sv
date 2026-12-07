// UART wiring test for the CM4 carrier, no CPU: 115200 8N1 on J13.
// Prints "z486 K325T uart test NNNNNNNN\r\n" once a second (NNNNNNNN = line
// count in hex) and echoes every received byte straight back.
//
// LEDs (active-low on this board; read by blinking):
//   D7 (led[2])  heartbeat, ~1.5 Hz from the 50 MHz oscillator
//   D2 (led[0])  changes state on every byte received
//   D3 (led[1])  changes state on every banner line sent

`ifdef Z486_CORE_DB
`define Z486_LEDS 2
`else
`define Z486_LEDS 3
`endif

module cm4_uart_test_top (
    input  logic       clk_in,        // 50 MHz, F22
    output logic [`Z486_LEDS-1:0] led,   // core board: D3 = heartbeat, D2 = rx
    output logic       uart_tx,
    input  logic       uart_rx
);

localparam int CLK_HZ = 50_000_000;
localparam int BAUD   = 115_200;
localparam int CPB    = (CLK_HZ + BAUD / 2) / BAUD;   // 434

// Power-on reset: hold for 16 cycles after configuration.
logic [3:0] por = '0;
logic rst;
always_ff @(posedge clk_in) begin
    if (!(&por)) por <= por + 1'b1;
    rst <= !(&por);
end

logic [7:0] tx_data, rx_data;
logic       tx_valid, tx_ready, rx_valid;

uart_tx #(.CLKS_PER_BIT(CPB)) tx_i (
    .clk(clk_in), .rst, .data(tx_data), .valid(tx_valid), .ready(tx_ready),
    .tx(uart_tx));

uart_rx #(.CLKS_PER_BIT(CPB)) rx_i (
    .clk(clk_in), .rst, .rx(uart_rx), .data(rx_data), .valid(rx_valid));

// ------------------------------------------------------------ banner text
localparam int BLEN = 21;             // length of BANNER
localparam logic [8*BLEN-1:0] BANNER = "z486 K325T uart test ";  // first char in MSBs
localparam int LINE_LEN = BLEN + 8 + 2;

logic [31:0] line_count;

function automatic logic [7:0] hex(input logic [3:0] n);
    return (n < 4'd10) ? 8'h30 + 8'(n) : 8'h41 + 8'(n) - 8'd10;
endfunction

function automatic logic [7:0] line_char(input int i, input logic [31:0] n);
    if (i < BLEN)            return BANNER[8*(BLEN-1-i) +: 8];
    else if (i < BLEN + 8)   return hex(n[4*(BLEN+7-i) +: 4]);
    else if (i == BLEN + 8)  return 8'h0D;
    else                     return 8'h0A;
endfunction

// ------------------------------------------------------------ sequencing
logic [25:0] second;                  // counts to 50,000,000
logic        line_active;
logic [5:0]  line_index;
logic        echo_pending;
logic [7:0]  echo_byte;

always_ff @(posedge clk_in) begin
    if (rst) begin
        second       <= '0;
        line_active  <= 1'b0;
        line_index   <= '0;
        line_count   <= '0;
        echo_pending <= 1'b0;
        tx_valid     <= 1'b0;
    end else begin
        tx_valid <= 1'b0;

        if (second == 26'(CLK_HZ - 1)) begin
            second <= '0;
            if (!line_active) begin
                line_active <= 1'b1;
                line_index  <= '0;
            end
        end else begin
            second <= second + 1'b1;
        end

        if (rx_valid) begin
            echo_pending <= 1'b1;
            echo_byte    <= rx_data;
        end

        // One byte per idle transmitter; echo goes first.
        if (tx_ready && !tx_valid) begin
            if (echo_pending && !rx_valid) begin
                tx_data      <= echo_byte;
                tx_valid     <= 1'b1;
                echo_pending <= 1'b0;
            end else if (line_active) begin
                tx_data  <= line_char(int'(line_index), line_count);
                tx_valid <= 1'b1;
                if (int'(line_index) == LINE_LEN - 1) begin
                    line_active <= 1'b0;
                    line_count  <= line_count + 1'b1;
                end else begin
                    line_index <= line_index + 1'b1;
                end
            end
        end
    end
end

// ------------------------------------------------------------ LEDs
logic [24:0] beat;
logic        rx_toggle, line_toggle;
always_ff @(posedge clk_in) begin
    beat <= beat + 1'b1;
    if (rx_valid) rx_toggle <= !rx_toggle;
    line_toggle <= line_count[0];
end
initial begin rx_toggle = 1'b0; line_toggle = 1'b0; beat = '0; end

`ifdef Z486_CORE_DB
assign led = ~{beat[24], rx_toggle};                // active-low
`else
assign led = ~{beat[24], line_toggle, rx_toggle};   // active-low
`endif

endmodule
