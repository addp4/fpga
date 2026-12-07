// Keys from a serial terminal: ASCII bytes from the debug UART become PS/2
// set-2 make/break sequences for ps2_kbd_responder's key port.
//
//   printable ASCII   the US-layout key, with Shift where needed
//   CR                Enter (LF is ignored, so CR LF gives one Enter)
//   BS, DEL           Backspace
//   TAB               Tab
//   Ctrl-A..Ctrl-Z    Ctrl + letter (Ctrl-C, Ctrl-Z ...), except the codes
//                     above (Ctrl-H, Ctrl-I, Ctrl-J, Ctrl-M)
//   ESC [ A/B/C/D     arrow keys (VT100 cursor keys)
//   ESC               Escape, if no '[' follows within ESC_WAIT clocks
//
// Each key is sent as a whole: [Shift/Ctrl make] [E0] code, [E0] F0 code,
// [F0 Ctrl] [F0 Shift], at most 6 bytes, pushed one per clock while the PS/2
// device is idle (key_ready), so its 32-byte FIFO never overflows. A 16-byte
// FIFO in front absorbs pasted text; bytes beyond that are dropped.

module uart_keyboard #(
    parameter int ESC_WAIT = 1_500_000      // 20 ms at 75 MHz
) (
    input  logic       clk,
    input  logic       reset,
    input  logic [7:0] rx_data,
    input  logic       rx_valid,
    input  logic       key_ready,
    output logic [7:0] key_data,
    output logic       key_we
);

// ---------------------------------------------------------------- input FIFO
logic [7:0] fifo [0:15];
logic [3:0] wr, rd;
logic [4:0] count;
logic       pop;
wire        have = count != 0;
wire  [7:0] head = fifo[rd];

always_ff @(posedge clk) begin
    if (reset) begin
        wr <= '0; rd <= '0; count <= '0;
    end else begin
        if (rx_valid && count != 5'd16) begin
            fifo[wr] <= rx_data;
            wr <= wr + 1'b1;
        end
        if (pop) rd <= rd + 1'b1;
        case ({rx_valid && count != 5'd16, pop})
            2'b10: count <= count + 1'b1;
            2'b01: count <= count - 1'b1;
            default: ;
        endcase
    end
end

// ---------------------------------------------------------------- key map
// {valid, shift, code}
function automatic logic [9:0] ascii_key(input logic [7:0] c_in);
    logic s;
    logic [7:0] k, c;
    // Upper case: the lower-case key with Shift.
    s = c_in >= "A" && c_in <= "Z";
    c = s ? c_in + 8'h20 : c_in;
    k = 8'h00;
    case (c)
        "a": k = 8'h1C; "b": k = 8'h32; "c": k = 8'h21; "d": k = 8'h23;
        "e": k = 8'h24; "f": k = 8'h2B; "g": k = 8'h34; "h": k = 8'h33;
        "i": k = 8'h43; "j": k = 8'h3B; "k": k = 8'h42; "l": k = 8'h4B;
        "m": k = 8'h3A; "n": k = 8'h31; "o": k = 8'h44; "p": k = 8'h4D;
        "q": k = 8'h15; "r": k = 8'h2D; "s": k = 8'h1B; "t": k = 8'h2C;
        "u": k = 8'h3C; "v": k = 8'h2A; "w": k = 8'h1D; "x": k = 8'h22;
        "y": k = 8'h35; "z": k = 8'h1A;
        "1": k = 8'h16; "2": k = 8'h1E; "3": k = 8'h26; "4": k = 8'h25;
        "5": k = 8'h2E; "6": k = 8'h36; "7": k = 8'h3D; "8": k = 8'h3E;
        "9": k = 8'h46; "0": k = 8'h45;
        "`": k = 8'h0E; "-": k = 8'h4E; "=": k = 8'h55; "[": k = 8'h54;
        "]": k = 8'h5B; "\\": k = 8'h5D; ";": k = 8'h4C; "'": k = 8'h52;
        ",": k = 8'h41; ".": k = 8'h49; "/": k = 8'h4A; " ": k = 8'h29;
        "~": begin s = 1; k = 8'h0E; end   "!": begin s = 1; k = 8'h16; end
        "@": begin s = 1; k = 8'h1E; end   "#": begin s = 1; k = 8'h26; end
        "$": begin s = 1; k = 8'h25; end   "%": begin s = 1; k = 8'h2E; end
        "^": begin s = 1; k = 8'h36; end   "&": begin s = 1; k = 8'h3D; end
        "*": begin s = 1; k = 8'h3E; end   "(": begin s = 1; k = 8'h46; end
        ")": begin s = 1; k = 8'h45; end   "_": begin s = 1; k = 8'h4E; end
        "+": begin s = 1; k = 8'h55; end   "{": begin s = 1; k = 8'h54; end
        "}": begin s = 1; k = 8'h5B; end   "|": begin s = 1; k = 8'h5D; end
        ":": begin s = 1; k = 8'h4C; end   "\"": begin s = 1; k = 8'h52; end
        "<": begin s = 1; k = 8'h41; end   ">": begin s = 1; k = 8'h49; end
        "?": begin s = 1; k = 8'h4A; end
        8'h0D: k = 8'h5A;                  // Enter
        8'h08, 8'h7F: k = 8'h66;           // Backspace
        8'h09: k = 8'h0D;                  // Tab
        8'h1B: k = 8'h76;                  // Escape
        default: ;
    endcase
    return {k != 8'h00, s, k};
endfunction

// ---------------------------------------------------------------- sequencer
typedef enum logic [1:0] {S_IDLE, S_ESC, S_ESC_BRACKET, S_SEND} state_t;
state_t state;

logic [63:0] seq;            // next byte in [63:56]
logic [3:0]  seq_len;
logic [$clog2(ESC_WAIT+1)-1:0] esc_timer;

// Builds the byte sequence for one key into seq/seq_len.
task automatic build(input logic shift, input logic ctrl, input logic ext,
                     input logic [7:0] code);
    logic [63:0] s;
    logic [3:0]  n;
    s = '0; n = '0;
    if (shift) begin s[63 - 8*n -: 8] = 8'h12; n = n + 1'b1; end
    if (ctrl)  begin s[63 - 8*n -: 8] = 8'h14; n = n + 1'b1; end
    if (ext)   begin s[63 - 8*n -: 8] = 8'hE0; n = n + 1'b1; end
    s[63 - 8*n -: 8] = code;  n = n + 1'b1;
    if (ext)   begin s[63 - 8*n -: 8] = 8'hE0; n = n + 1'b1; end
    s[63 - 8*n -: 8] = 8'hF0; n = n + 1'b1;
    s[63 - 8*n -: 8] = code;  n = n + 1'b1;
    if (ctrl)  begin s[63 - 8*n -: 8] = 8'hF0; n = n + 1'b1;
                     s[63 - 8*n -: 8] = 8'h14; n = n + 1'b1; end
    if (shift) begin s[63 - 8*n -: 8] = 8'hF0; n = n + 1'b1;
                     s[63 - 8*n -: 8] = 8'h12; n = n + 1'b1; end
    seq     <= s;
    seq_len <= n;
endtask

// A key's sequence goes out in one burst, started only when the device is
// idle; the device FIFO is 32 bytes and a key is at most 6.
logic sending;

always_ff @(posedge clk) begin
    pop    <= 1'b0;
    key_we <= 1'b0;
    if (reset) begin
        state   <= S_IDLE;
        seq_len <= '0;
        sending <= 1'b0;
    end else begin
        case (state)
        S_IDLE:
            if (have && !pop) begin
                logic [9:0] m;
                m = ascii_key(head);
                pop <= 1'b1;
                if (head == 8'h1B) begin
                    state     <= S_ESC;
                    esc_timer <= '0;
                end else if (m[9]) begin
                    build(m[8], 1'b0, 1'b0, m[7:0]);
                    state <= S_SEND;
                end else if (head >= 8'h01 && head <= 8'h1A && head != 8'h0A) begin
                    logic [9:0] l;
                    l = ascii_key(head + 8'h60);   // Ctrl-letter
                    build(1'b0, 1'b1, 1'b0, l[7:0]);
                    state <= S_SEND;
                end
                // anything else (LF, other control or 8-bit codes): dropped
            end
        S_ESC:
            if (have && !pop) begin
                if (head == "[") begin
                    pop   <= 1'b1;
                    state <= S_ESC_BRACKET;
                end else begin
                    build(1'b0, 1'b0, 1'b0, 8'h76);   // plain Escape
                    state <= S_SEND;
                end
            end else if (esc_timer == ($bits(esc_timer))'(ESC_WAIT)) begin
                build(1'b0, 1'b0, 1'b0, 8'h76);
                state <= S_SEND;
            end else begin
                esc_timer <= esc_timer + 1'b1;
            end
        S_ESC_BRACKET:
            if (have && !pop) begin
                pop <= 1'b1;
                case (head)
                    "A": begin build(1'b0, 1'b0, 1'b1, 8'h75); state <= S_SEND; end  // up
                    "B": begin build(1'b0, 1'b0, 1'b1, 8'h72); state <= S_SEND; end  // down
                    "C": begin build(1'b0, 1'b0, 1'b1, 8'h74); state <= S_SEND; end  // right
                    "D": begin build(1'b0, 1'b0, 1'b1, 8'h6B); state <= S_SEND; end  // left
                    default: state <= S_IDLE;                                        // ignored
                endcase
            end
        S_SEND:
            if (!sending) begin
                if (key_ready) sending <= 1'b1;
            end else if (seq_len != 0) begin
                key_data <= seq[63:56];
                key_we   <= 1'b1;
                seq      <= seq << 8;
                seq_len  <= seq_len - 1'b1;
            end else begin
                sending <= 1'b0;
                state   <= S_IDLE;
            end
        default: state <= S_IDLE;
        endcase
    end
end

endmodule
