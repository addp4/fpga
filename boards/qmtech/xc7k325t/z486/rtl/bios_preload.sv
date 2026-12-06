// Stages the PC ROM window (0xC0000-0xFFFFF, 256 KB) in DDR3 before the PC
// chipset leaves reset, standing in for MiSTer's HPS / the KV260's ARM host.
// z486-pc's boot FSM then copies that window into guest RAM and the BIOS
// mirror on every reset (system.sv, "Boot loader FSM").
//
//   0xC0000-0xC7FFF  VGA BIOS (boot1.rom, 32 KB), from VGA_HEX
//   0xC8000-0xEFFFF  zeros, so the option-ROM scan finds no stray 55AA
//   0xF0000-0xFFFFF  PC BIOS (boot0.rom, 64 KB), from BIOS_HEX
//
// Hex files hold one 64-bit little-endian word per line (8 ROM bytes). The
// ROM images themselves are not in this repository; the build makes the hex
// files from local copies (see scripts/build_cm4_pc.tcl).
//
// Writes go through z486_ddr_axi_bridge's aux port, whose addresses are
// {byte address, 3'b0} plus a 0x30000000 prefix. aux_busy is sampled in a
// cycle without a request, and the write is pulsed in the next one, as the
// bridge expects of this port.

module bios_preload #(
    parameter VGA_HEX  = "boot1.hex",
    parameter BIOS_HEX = "boot0.hex"
) (
    input  logic        clk,
    input  logic        reset_n,     // hold low until the bridge is out of reset
    output logic        done,

    output logic        aux_we,
    output logic [28:0] aux_addr,
    output logic [63:0] aux_din,
    output logic [7:0]  aux_be,
    input  logic        aux_busy
);

(* rom_style = "block" *) logic [63:0] vga_rom  [0:4095];
(* rom_style = "block" *) logic [63:0] bios_rom [0:8191];
initial begin
    $readmemh(VGA_HEX, vga_rom);
    $readmemh(BIOS_HEX, bios_rom);
end

// 32768 words of 8 bytes cover 0xC0000-0xFFFFF.
logic [14:0] index;
logic [63:0] vga_q, bios_q;
always_ff @(posedge clk) begin
    vga_q  <= vga_rom[index[11:0]];
    bios_q <= bios_rom[index[12:0]];
end

typedef enum logic [2:0] {S_READ, S_DATA, S_CHECK, S_PULSE, S_NEXT, S_DONE} state_t;
state_t state;

localparam logic [28:0] AUX_BASE = 29'((32'h3000_0000 + 32'h000C_0000) >> 3);

assign aux_we   = state == S_PULSE;
assign aux_addr = AUX_BASE + {14'd0, index};
assign aux_be   = 8'hff;
assign done     = state == S_DONE;

always_ff @(posedge clk) begin
    if (!reset_n) begin
        state   <= S_READ;
        index   <= '0;
        aux_din <= '0;
    end else begin
        case (state)
            S_READ:  state <= S_DATA;          // ROM read in flight
            S_DATA: begin
                aux_din <= index < 15'h1000 ? vga_q :      // 0xC0000-0xC7FFF
                           index >= 15'h6000 ? bios_q :    // 0xF0000-0xFFFFF
                           64'd0;
                state   <= S_CHECK;
            end
            S_CHECK: if (!aux_busy) state <= S_PULSE;
            S_PULSE: state <= S_NEXT;
            S_NEXT: begin
                index <= index + 1'b1;
                state <= &index ? S_DONE : S_READ;
            end
            default: state <= S_DONE;
        endcase
    end
end

endmodule
