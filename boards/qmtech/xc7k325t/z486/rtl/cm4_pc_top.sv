// z486 PC (z486-pc system.sv from z486_MiSTer) on the QMTech XC7K325T CM4
// carrier, first bring-up: BIOS POST with no video, disk or keyboard yet.
//
//   system.sv ext_mem0 (CPU) / ext_mem1 (DMA) / ddram (ROM staging, VGA fb)
//   -> cm4_ddr3_mem (z486_ddr_axi_bridge, AXI clock converter, MIG) -> DDR3
//
// bios_preload writes the ROM window into DDR3 first; then system.sv leaves
// reset and its boot FSM copies it into RAM, as on MiSTer and the KV260.
//
// J13 TX carries the BIOS debug log: system.sv's dbg_uart_byte stream (BIOS
// writes to I/O port 0x402, plus its watchdog messages) and each new POST
// code as "<xx>", through a FIFO, at 115200 8N1. COM1 itself is not
// implemented in system.sv yet. This BIOS build prints its own messages
// (panics included) only to the screen, through INT 10h.
//
// A keyless PS/2 keyboard (ps2_kbd_responder) answers the BIOS's keyboard
// commands; without one, keyboard_init panics.
//
// Clocks: one MMCM from the 50 MHz oscillator, VCO 600 MHz:
//   CLKOUT0  PC clock (600 / CLKOUT_DIVIDE: 75 MHz at 8.0)
//   CLKOUT1  200 MHz MIG system and IDELAY reference clock
//   CLKOUT2  25 MHz audio clock (sound is not wired out yet)
//
// LEDs (active-low):
//   D7 (led[2])  blinks fast (~6 Hz) while DDR3 calibrates; afterwards a
//                heartbeat, 2^26 PC clocks per period
//   D2 (led[0])  on once the BIOS image is staged and copied (bios_loaded)
//   D3 (led[1])  toggles on every POST code write (port 0x80)

module cm4_pc_top #(
    parameter int   SYS_FREQ      = 75_000_000,
    parameter real  CLKOUT_DIVIDE = 8.0,
    parameter       ENABLE_X87    = 1'b0
) (
    input  logic        clk_in,     // 50 MHz, F22
    output logic [2:0]  led,
    output logic        uart_tx,
    input  logic        uart_rx,

    // J12: SD card Pmod (Digilent order), native 4-bit bus
    output logic        sd_clk,
    inout  wire         sd_cmd,
    inout  wire  [3:0]  sd_dat,
    input  logic        sd_cd_n,

    inout  wire  [15:0] ddr3_dq,
    inout  wire  [1:0]  ddr3_dqs_n,
    inout  wire  [1:0]  ddr3_dqs_p,
    output wire  [13:0] ddr3_addr,
    output wire  [2:0]  ddr3_ba,
    output wire         ddr3_ras_n,
    output wire         ddr3_cas_n,
    output wire         ddr3_we_n,
    output wire         ddr3_reset_n,
    output wire  [0:0]  ddr3_ck_p,
    output wire  [0:0]  ddr3_ck_n,
    output wire  [0:0]  ddr3_cke,
    output wire  [1:0]  ddr3_dm,
    output wire  [0:0]  ddr3_odt
);

// ---------------------------------------------------------------- clocks
logic clkfb, clkfb_buf, sys_mmcm, clk200_mmcm, audio_mmcm;
logic clk_sys, clk200, clk_audio, locked;

MMCME2_BASE #(
    .CLKIN1_PERIOD    (20.0),
    .DIVCLK_DIVIDE    (1),
    .CLKFBOUT_MULT_F  (12.0),          // VCO 600 MHz
    .CLKOUT0_DIVIDE_F (CLKOUT_DIVIDE), // PC
    .CLKOUT1_DIVIDE   (3),             // 200 MHz
    .CLKOUT2_DIVIDE   (24)             // 25 MHz
) mmcm (
    .CLKIN1   (clk_in),
    .CLKFBIN  (clkfb_buf),
    .CLKFBOUT (clkfb),
    .CLKOUT0  (sys_mmcm),
    .CLKOUT1  (clk200_mmcm),
    .CLKOUT2  (audio_mmcm),
    .LOCKED   (locked),
    .RST      (1'b0),
    .PWRDWN   (1'b0),
    .CLKFBOUTB(), .CLKOUT0B(), .CLKOUT1B(), .CLKOUT2B(),
    .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6()
);

BUFG fb_buf    (.I(clkfb),       .O(clkfb_buf));
BUFG sys_buf   (.I(sys_mmcm),    .O(clk_sys));
BUFG ref_buf   (.I(clk200_mmcm), .O(clk200));
BUFG audio_buf (.I(audio_mmcm),  .O(clk_audio));

// ---------------------------------------------------------------- resets
// bridge_reset_n: DDR3 calibrated (the bridge and preloader run).
// pc_reset:       also held until the ROM window is staged.
logic calib_cpu, init_calib_complete;
logic bridge_reset_n;
// Async assert, synchronous release, as the demo reset_sync (not read here;
// opl3 has its own module of that name).
logic [2:0] bridge_release;
always_ff @(posedge clk_sys or negedge locked)
    if (!locked) bridge_release <= '0;
    else         bridge_release <= {bridge_release[1:0], calib_cpu};
assign bridge_reset_n = bridge_release[2];

logic preload_done, disk_ready;
logic pc_reset;
always_ff @(posedge clk_sys)
    pc_reset <= !(bridge_reset_n && preload_done && disk_ready);
initial pc_reset = 1'b1;

// ---------------------------------------------------------------- memory
logic         mem0_valid, mem0_write, mem0_line_read, mem0_ready;
logic [31:0]  mem0_addr, mem0_din, mem0_dout;
logic [3:0]   mem0_be;
logic         mem0_resp_valid, mem0_line_resp_valid;
logic [127:0] mem0_line_dout;
logic         mem1_valid, mem1_write, mem1_ready, mem1_resp_valid;
logic [31:0]  mem1_addr, mem1_din, mem1_dout;
logic [3:0]   mem1_be;

// aux: the preloader until it is done, then system.sv's ddram port
logic         pc_aux_rd, pc_aux_we, pre_aux_we, aux_busy, aux_dout_ready;
logic [28:0]  pc_aux_addr, pre_aux_addr;
logic [63:0]  pc_aux_din, pre_aux_din, aux_dout;
logic [7:0]   pc_aux_be, pre_aux_be;

bios_preload #(.VGA_HEX("boot1.hex"), .BIOS_HEX("boot0.hex")) preload (
    .clk(clk_sys), .reset_n(bridge_reset_n), .done(preload_done),
    .aux_we(pre_aux_we), .aux_addr(pre_aux_addr), .aux_din(pre_aux_din),
    .aux_be(pre_aux_be), .aux_busy(aux_busy));

cm4_ddr3_mem ddr (
    .cpu_clk            (clk_sys),
    .bridge_reset_n     (bridge_reset_n),
    .clk200             (clk200),
    .sys_rst_n          (locked),
    .calib_cpu          (calib_cpu),
    .init_calib_complete(init_calib_complete),
    .mem0_valid, .mem0_write, .mem0_addr, .mem0_din, .mem0_be, .mem0_line_read,
    .mem0_ready, .mem0_dout, .mem0_resp_valid, .mem0_line_dout,
    .mem0_line_resp_valid,
    .mem1_valid, .mem1_write, .mem1_addr, .mem1_din, .mem1_be,
    .mem1_ready, .mem1_dout, .mem1_resp_valid,
    .aux_rd   (preload_done && pc_aux_rd),
    .aux_we   (preload_done ? pc_aux_we   : pre_aux_we),
    .aux_addr (preload_done ? pc_aux_addr : pre_aux_addr),
    .aux_din  (preload_done ? pc_aux_din  : pre_aux_din),
    .aux_be   (preload_done ? pc_aux_be   : pre_aux_be),
    .aux_busy, .aux_dout, .aux_dout_ready,
    .ddr3_dq, .ddr3_dqs_n, .ddr3_dqs_p, .ddr3_addr, .ddr3_ba, .ddr3_ras_n,
    .ddr3_cas_n, .ddr3_we_n, .ddr3_reset_n, .ddr3_ck_p, .ddr3_ck_n,
    .ddr3_cke, .ddr3_dm, .ddr3_odt
);

// ---------------------------------------------------------------- disk
// SD card on J12 as the primary master hard disk: driver_sd in the 25 MHz
// domain (sd_block_dev), the ATA host on system.sv's management bus.
logic [15:0] mgmt_address, mgmt_writedata, mgmt_readdata;
logic        mgmt_read, mgmt_write;
logic [2:0]  ide0_request;
logic        disk_present;
logic [31:0] disk_sectors;
logic        sd_init_done, sd_init_ok, sd_cmd_valid, sd_cmd_write, sd_busy;
logic        sd_done, sd_error, sd_buf_we;
logic [31:0] sd_cmd_lba, sd_buf_wdata, sd_buf_rdata;
logic [4:0]  sd_cmd_count;
logic [10:0] sd_buf_addr;
logic        ev_cmd, ev_sd_error;
logic [7:0]  ev_cmd_code;
logic        card_present_n;

xpm_cdc_single #(.DEST_SYNC_FF(3), .SRC_INPUT_REG(0)) cd_sync (
    .src_clk(1'b0), .src_in(sd_cd_n), .dest_clk(clk_sys), .dest_out(card_present_n));

sd_block_dev sd_dev (
    .clk(clk_sys), .clk_sd(clk_audio), .sd_reset_n(locked),
    .init_done(sd_init_done), .init_ok(sd_init_ok),
    .cmd_valid(sd_cmd_valid), .cmd_write(sd_cmd_write), .cmd_lba(sd_cmd_lba),
    .cmd_count(sd_cmd_count), .busy(sd_busy), .done(sd_done), .error(sd_error),
    .buf_addr(sd_buf_addr), .buf_wdata(sd_buf_wdata), .buf_we(sd_buf_we),
    .buf_rdata(sd_buf_rdata),
    .sd_clk, .sd_cmd, .sd_dat);

ata_sd_host ata (
    .clk(clk_sys), .por(!bridge_reset_n), .pc_reset,
    .card_present(!card_present_n),
    .disk_ready, .disk_present, .disk_sectors,
    .sd_init_done, .sd_init_ok, .sd_cmd_valid, .sd_cmd_write, .sd_cmd_lba,
    .sd_cmd_count, .sd_busy, .sd_done, .sd_error,
    .buf_addr(sd_buf_addr), .buf_wdata(sd_buf_wdata), .buf_we(sd_buf_we),
    .buf_rdata(sd_buf_rdata),
    .mgmt_address, .mgmt_read, .mgmt_write, .mgmt_writedata, .mgmt_readdata,
    .ide_request(ide0_request),
    .ev_cmd, .ev_cmd_code, .ev_sd_error);

// ---------------------------------------------------------------- PC
logic [7:0] dbg_uart_byte, post_code;
logic       dbg_uart_we, post_write, bios_loaded;
logic       kbclk_to_pc, kbdat_to_pc, kbclk_from_pc, kbdat_from_pc;

ps2_kbd_responder #(.SYS_FREQ(SYS_FREQ)) keyboard (
    .clk(clk_sys), .reset(pc_reset),
    .kbclk_to_pc, .kbdat_to_pc, .kbclk_from_pc, .kbdat_from_pc,
    .key_data(8'd0), .key_we(1'b0));

system #(
    .SYS_FREQ        (SYS_FREQ),
    .DCACHE_SET_BITS (7),
    .ICACHE_SET_BITS (7),
    .ENABLE_X87      (ENABLE_X87),
    .ENABLE_CMS      (1'b0),
    .VGA_USE_URAM    (1'b0),
    .ENABLE_VOODOO   (1'b0)
) pc (
    .clk_sys            (clk_sys),
    .reset              (pc_reset),
    .hps_apply_reset    (1'b0),
    .software_reset     (),
    .clock_rate         (28'(SYS_FREQ)),
    .fdd_request        (),
    .ide0_request       (ide0_request),
    .ide1_request       (),
    .floppy_wp          (2'b00),
    .joystick_dis       (2'b11),
    .joystick_dig_1     (14'd0),
    .joystick_dig_2     (14'd0),
    .joystick_ana_1     (16'd0),
    .joystick_ana_2     (16'd0),
    .joystick_mode      (3'd0),
    .joystick_timed     (2'd0),
    .mgmt_address       (mgmt_address),
    .mgmt_read          (mgmt_read),
    .mgmt_readdata      (mgmt_readdata),
    .mgmt_write         (mgmt_write),
    .mgmt_writedata     (mgmt_writedata),

    .ext_mem_busy       (1'b0),
    .ext_mem0_addr      (mem0_addr),
    .ext_mem0_din       (mem0_din),
    .ext_mem0_dout      (mem0_dout),
    .ext_mem0_resp_valid(mem0_resp_valid),
    .ext_mem0_line_dout (mem0_line_dout),
    .ext_mem0_line_resp_valid(mem0_line_resp_valid),
    .ext_mem0_be        (mem0_be),
    .ext_mem0_burstcount(),
    .ext_mem0_line_read (mem0_line_read),
    .ext_mem0_ready     (mem0_ready),
    .ext_mem0_valid     (mem0_valid),
    .ext_mem0_write     (mem0_write),
    .ext_mem1_addr      (mem1_addr),
    .ext_mem1_din       (mem1_din),
    .ext_mem1_dout      (mem1_dout),
    .ext_mem1_resp_valid(mem1_resp_valid),
    .ext_mem1_be        (mem1_be),
    .ext_mem1_burstcount(),
    .ext_mem1_ready     (mem1_ready),
    .ext_mem1_valid     (mem1_valid),
    .ext_mem1_write     (mem1_write),

    .ddram_busy         (aux_busy || !preload_done),
    .ddram_burstcnt     (),
    .ddram_addr         (pc_aux_addr),
    .ddram_dout         (aux_dout),
    .ddram_dout_ready   (preload_done && aux_dout_ready),
    .ddram_rd           (pc_aux_rd),
    .ddram_din          (pc_aux_din),
    .ddram_be           (pc_aux_be),
    .ddram_we           (pc_aux_we),

    .sd_clk             (),
    .sd_cmd             (),
    .sd_dat             (),

    .ioctl_download     (1'b0),
    .ioctl_index        (16'd0),
    .ioctl_wr           (1'b0),
    .ioctl_addr         (27'd0),
    .ioctl_dout         (16'd0),
    .ioctl_wait         (),
    .img_mounted        (1'b0),
    .img_readonly       (1'b0),
    .img_size           (64'd0),
    .img_lba            (),
    .img_blk_cnt        (),
    .img_rd             (),
    .img_wr             (),
    .img_ack            (1'b0),
    .img_buff_addr      (),
    .img_buff_din       (16'd0),
    .img_buff_dout      (),
    .img_buff_wr        (),

    .ps2_mouseclk_in    (1'b1),
    .ps2_mousedat_in    (1'b1),
    .ps2_mouseclk_out   (),
    .ps2_mousedat_out   (),
    .ps2_kbclk_in       (kbclk_to_pc),
    .ps2_kbdat_in       (kbdat_to_pc),
    .ps2_kbclk_out      (kbclk_from_pc),
    .ps2_kbdat_out      (kbdat_from_pc),
    .mouse_data         (8'd0),
    .mouse_data_valid   (1'b0),
    .mouse_host_cmd     (),
    .mouse_host_cmd_clear(1'b0),

    .dbg_uart_byte      (dbg_uart_byte),
    .dbg_uart_we        (dbg_uart_we),
    .mpu_uart_tx        (),
    .dbg_sd_avm_address (), .dbg_sd_avm_writedata(), .dbg_sd_avm_write(),
    .dbg_sd_avm_wait    (), .dbg_sd_avm_accept(),
    .dbg_mm_addr        (), .dbg_mm_din(), .dbg_mm_dout(), .dbg_mm_valid(),
    .dbg_mm_write       (), .dbg_mm_ready(), .dbg_mm_resp_valid(),
    .dbg_mem_address    (), .dbg_mem_din(), .dbg_mem_dout(), .dbg_mem_valid(),
    .dbg_mem_we         (), .dbg_mem_ready(), .dbg_mem_resp_valid(),
    .dbg_avm_address    (), .dbg_avm_readdata(), .dbg_avm_ready(),
    .dbg_avm_resp_valid (), .dbg_cpu_din_z(),

    .bootcfg            (6'd0),
    .ram_size           (2'd3),        // 128 MB, the z486 limit
    .uma_ram            (1'b0),
    .cpu_speed_osd      (3'd0),
    .fast_off           (1'b0),
    .cache_off          (1'b0),
    .x87_off            (1'b0),
    .syscfg             (),

    .video_ce           (), .video_blank_n(), .video_hsync(), .video_vsync(),
    .video_r            (), .video_g(), .video_b(),
    .video_f60          (1'b0),
    .video_border       (1'b0),
    .video_scanline_req (1'b0),
    .video_scanline_ready(),
    .video_scanline_frame_start(1'b0),
    .video_scanline_y   (11'd0),
    .video_scanline_width(), .video_scanline_height(),
    .video_native_frames(), .video_scanline_done(),
    .video_start_addr   (), .video_width(), .video_height(), .video_stride(),
    .video_flags        (), .video_off(),
    .video_pal_a        (), .video_pal_d(), .video_pal_we(),

    .clk_audio          (clk_audio),
    .sample_cms_l       (), .sample_cms_r(),
    .sample_sb_l        (), .sample_sb_r(),
    .sample_opl_l       (), .sample_opl_r(),
    .sound_fm_mode      (1'b1),
    .sound_cms_en       (1'b0),
    .speaker_out        (),
    .sbp                (),
    .vol_master_l       (), .vol_master_r(), .vol_voice_l(), .vol_voice_r(),
    .vol_cd_l           (), .vol_cd_r(), .vol_midi_l(), .vol_midi_r(),
    .vol_line_l         (), .vol_line_r(), .vol_spk(), .vol_en(),

    .debug_boot_stage   (),
    .debug_sd_error     (),
    .debug_bios_loaded  (bios_loaded),
    .debug_vga_bios_sig_bad(),
    .debug_vga_bios_sig_checked(),
    .debug_first_instruction(),
    .debug_post_code    (post_code),
    .debug_post_write   (post_write),
    .cpu_pe             (),
    .cpu_vm             (),
    .cpu_cs             (),
    .cpu_eip            (),
    .cpu_cs_base        (),

    .zsst_host_req_valid(),
    .zsst_host_req_ready(1'b0),
    .zsst_host_address  (),
    .zsst_host_writedata(),
    .zsst_host_byteenable(),
    .zsst_host_write    (),
    .zsst_host_rsp_valid(1'b0),
    .zsst_host_rsp_ready(),
    .zsst_host_readdata (32'd0),
    .zsst_host_error    (1'b0),
    .zsst_memory_enable (),
    .zsst_init_enable   ()
);

// ---------------------------------------------------------------- debug log
// Banner on every PC reset, then the BIOS debug bytes. 4 KB FIFO; bytes that
// arrive while it is full are dropped (the BIOS runs far faster than 115200).
localparam int BANNER_LEN = 30;
localparam logic [8*30-1:0] BANNER_TEXT =
    {8'h0d, 8'h0a, "z486 PC on QMTech XC7K325T", 8'h0d, 8'h0a};
function automatic logic [7:0] banner_rom(input logic [5:0] i);
    return BANNER_TEXT[8*(29 - i) +: 8];
endfunction

logic [7:0]  fifo [0:4095];
logic [11:0] fifo_wr, fifo_rd;
logic [12:0] fifo_count;
logic [7:0]  tx_data;
logic        tx_valid, tx_ready;
logic [5:0]  banner_index;
logic        pc_reset_q;

wire        banner_active = banner_index < BANNER_LEN;
wire [7:0]  banner_char   = banner_rom(banner_index);
// POST codes (port 0x80): each new value is logged as "<xx>". Only changes
// are logged; the BIOS rewrites the same code in its polling loops.
logic [7:0] post_last, post_latched;
logic [2:0] post_index;              // 0 idle, 1..4 = '<', hi, lo, '>'
function automatic logic [7:0] hex_char(input logic [3:0] n);
    return n < 4'd10 ? 8'h30 + 8'(n) : 8'h57 + 8'(n);   // 0-9, a-f
endfunction
wire [7:0] post_char = post_index == 3'd1 ? "<" :
                       post_index == 3'd2 ? hex_char(post_latched[7:4]) :
                       post_index == 3'd3 ? hex_char(post_latched[3:0]) : ">";
wire        post_active = post_index != 3'd0;

// Disk messages: the probe result after each banner ("[SD nnnnnnnn]" with
// the disk size in sectors, "[SD none]" or "[SD init error]"), "{cc}" for
// each ATA command other than read/write sectors, "{!}" for an SD error.
// One message at a time; events that arrive while one prints are dropped.
logic [8*16-1:0] msg;                // next character in the top byte
logic [4:0]      msg_len;
wire             msg_active = msg_len != 0;
wire [7:0]       msg_char   = msg[8*16-1 -: 8];

function automatic logic [8*8-1:0] hex32(input logic [31:0] v);
    logic [8*8-1:0] s;
    for (int i = 0; i < 8; i++) s[8*(7-i) +: 8] = hex_char(v[4*(7-i) +: 4]);
    return s;
endfunction

// Priority: banner, BIOS debug byte, POST printer, disk messages (the
// printers wait their turn).
wire        enqueue_src = banner_active || dbg_uart_we || post_active || msg_active;
wire        enqueue = enqueue_src && fifo_count < 13'd4096;
wire [7:0]  enqueue_byte  = banner_active ? banner_char :
                            dbg_uart_we   ? dbg_uart_byte :
                            post_active   ? post_char : msg_char;
wire        post_step = post_active && !banner_active && !dbg_uart_we;
wire        msg_step  = msg_active && !post_active && !banner_active && !dbg_uart_we;

always_ff @(posedge clk_sys) begin
    if (msg_step) begin
        msg     <= msg << 8;
        msg_len <= msg_len - 1'b1;
    end else if (!msg_active) begin
        if (pc_reset_q && !pc_reset) begin
            if (disk_present) begin
                msg     <= {"[SD ", hex32(disk_sectors), "]", 8'h0d, 8'h0a, 8'd0};
                msg_len <= 5'd15;
            end else if (sd_init_done && !sd_init_ok && !card_present_n) begin
                msg     <= {"[SD init error]", 8'h0d};
                msg_len <= 5'd16;
            end else begin
                msg     <= {"[SD none]", 8'h0d, 8'h0a, 40'd0};
                msg_len <= 5'd11;
            end
        end else if (ev_cmd) begin
            msg     <= {"{", hex_char(ev_cmd_code[7:4]), hex_char(ev_cmd_code[3:0]), "}", 96'd0};
            msg_len <= 5'd4;
        end else if (ev_sd_error) begin
            msg     <= {"{!}", 104'd0};
            msg_len <= 5'd3;
        end
    end
end
initial msg_len = '0;

always_ff @(posedge clk_sys) begin
    if (pc_reset) begin
        post_index <= 3'd0;
        post_last  <= 8'hff;
    end else if (post_step) begin
        post_index <= post_index == 3'd4 ? 3'd0 : post_index + 1'b1;
    end else if (!post_active && post_write && post_code != post_last) begin
        post_last    <= post_code;
        post_latched <= post_code;
        post_index   <= 3'd1;
    end
end
wire        dequeue = fifo_count != 0 && !tx_valid;

always_ff @(posedge clk_sys) begin
    pc_reset_q <= pc_reset;
    if (enqueue) begin
        fifo[fifo_wr] <= enqueue_byte;
        fifo_wr <= fifo_wr + 1'b1;
    end
    if (pc_reset_q && !pc_reset)
        banner_index <= '0;
    else if (enqueue && banner_active)
        banner_index <= banner_index + 1'b1;

    if (dequeue) begin
        tx_data <= fifo[fifo_rd];
        fifo_rd <= fifo_rd + 1'b1;
        tx_valid <= 1'b1;
    end else if (tx_valid && tx_ready) begin
        tx_valid <= 1'b0;
    end

    case ({enqueue, dequeue})
        2'b10: fifo_count <= fifo_count + 1'b1;
        2'b01: fifo_count <= fifo_count - 1'b1;
        default: ;
    endcase
end
initial begin
    fifo_wr = '0; fifo_rd = '0; fifo_count = '0; tx_valid = 1'b0;
    banner_index = 6'(BANNER_LEN);   // the first banner follows reset release
    pc_reset_q = 1'b1;
end

uart_tx #(.CLKS_PER_BIT((SYS_FREQ + 57_600) / 115_200)) debug_tx (
    .clk(clk_sys), .rst(1'b0), .data(tx_data), .valid(tx_valid),
    .ready(tx_ready), .tx(uart_tx));

// ---------------------------------------------------------------- LEDs
logic [25:0] heartbeat;
logic        post_toggle;
always_ff @(posedge clk_sys) begin
    heartbeat <= heartbeat + 1'b1;
    if (post_write) post_toggle <= !post_toggle;
end
initial begin heartbeat = '0; post_toggle = 1'b0; end

logic [24:0] blink;                    // bit 24: ~6 Hz at 200 MHz
always_ff @(posedge clk200)
    blink <= blink + 1'b1;
logic calib_200;
xpm_cdc_single #(.DEST_SYNC_FF(2), .SRC_INPUT_REG(0)) calib_to_200 (
    .src_clk(1'b0), .src_in(init_calib_complete),
    .dest_clk(clk200), .dest_out(calib_200));

wire [2:0] logical = {calib_200 ? heartbeat[25] : blink[24],
                      post_toggle,
                      bios_loaded};
assign led = ~logical;      // active-low

endmodule
