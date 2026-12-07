// Testbench: uart_keyboard turns ASCII into PS/2 set-2 sequences. Feeds a
// mix of keys (letters, shifted symbols, Enter, LF, Ctrl-C, an arrow, a lone
// ESC, DEL), with key_ready dropping for a while, and checks the byte stream.
//
// Run (from this folder): see run_tb_kbd.sh

`timescale 1ns/1ps
module tb_uart_keyboard;

logic clk = 0;
always #5 clk = !clk;

logic       reset = 1;
logic [7:0] rx_data;
logic       rx_valid = 0;
logic       key_ready = 1;
logic [7:0] key_data;
logic       key_we;

uart_keyboard #(.ESC_WAIT(200)) dut (.*);

logic [7:0] got [$];
always @(posedge clk) if (key_we) got.push_back(key_data);

task send(input logic [7:0] c);
    @(posedge clk); rx_data <= c; rx_valid <= 1;
    @(posedge clk); rx_valid <= 0;
endtask

logic [7:0] exp [$] = '{
    8'h1C, 8'hF0, 8'h1C,                          // a
    8'h12, 8'h1A, 8'hF0, 8'h1A, 8'hF0, 8'h12,     // Z
    8'h12, 8'h16, 8'hF0, 8'h16, 8'hF0, 8'h12,     // !
    8'h5A, 8'hF0, 8'h5A,                          // CR (LF dropped)
    8'h14, 8'h21, 8'hF0, 8'h21, 8'hF0, 8'h14,     // Ctrl-C
    8'hE0, 8'h75, 8'hE0, 8'hF0, 8'h75,            // ESC [ A = up
    8'h76, 8'hF0, 8'h76,                          // lone ESC
    8'h66, 8'hF0, 8'h66,                          // DEL = Backspace
    8'h4E, 8'hF0, 8'h4E                           // -
};

initial begin
    int errors;
    errors = 0;
    repeat (5) @(posedge clk);
    reset <= 0;
    // a burst, as pasted text arrives
    send("a"); send("Z"); send("!"); send(8'h0D); send(8'h0A); send(8'h03);
    send(8'h1B); send("["); send("A");
    // device busy for a while: nothing may be sent
    key_ready <= 0;
    repeat (100) @(posedge clk);
    if (got.size() == 0) begin $display("FAIL: nothing sent before busy"); errors++; end
    begin
        int n_before;
        n_before = got.size();
        repeat (200) @(posedge clk);
        if (got.size() != n_before) begin $display("FAIL: sent while busy"); errors++; end
    end
    key_ready <= 1;
    repeat (200) @(posedge clk);
    send(8'h1B);                       // lone ESC: waits ESC_WAIT
    repeat (400) @(posedge clk);
    send(8'h7F); send("-");
    repeat (200) @(posedge clk);

    if (got.size() != exp.size()) begin
        $display("FAIL: %0d bytes, expected %0d", got.size(), exp.size());
        errors++;
    end
    for (int i = 0; i < exp.size() && i < got.size(); i++)
        if (got[i] !== exp[i]) begin
            $display("FAIL byte %0d: got %02x expected %02x", i, got[i], exp[i]);
            errors++;
        end
    if (errors == 0) $display("PASS");
    else             $display("%0d errors", errors);
    $finish;
end

endmodule
