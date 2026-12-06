// ATA host for system.sv's IDE0, backed by an SD card through sd_block_dev:
// the job Main_MiSTer's ide.cpp does in software on MiSTer, done in RTL.
// The whole card is one hard disk (master on the primary channel). Write a
// raw disk image to the card (dd, Win32DiskImager).
//
// Command handling follows z486_MiSTer's Verilator model of the MiSTer host
// (verilator/ide_hps.cpp, HpsIde), which drives the same ide.v:
//   0xEC IDENTIFY, 0x20/0x21 READ SECTORS, 0x30/0x31 WRITE SECTORS,
//   0x91 INITIALIZE DEVICE PARAMETERS, 0x10-0x1F RECALIBRATE,
//   0x40 READ VERIFY; anything else is aborted (error 0x04), as there.
//
// Probe, once after por: wait for the card's init, read sector 0 and take
// the disk size from the MBR (largest partition end; 504 MB if there is no
// valid MBR, since driver_sd cannot read the card's capacity). Geometry is
// 16 heads, 63 sectors, as the model's default. disk_ready then lets the PC
// leave reset.
//
// ide.v management port (mgmt address 0xF0xx = IDE0):
//   0-5   taskfile registers (read: command; write: result, see SET_REGS)
//   6     drive present / enable
//   15    sector data FIFO, 16-bit words, auto-incrementing
//   ide_request: 4 = new command, 5 = data block taken / given, 6 = reset

module ata_sd_host (
    input  logic        clk,
    input  logic        por,          // probe reset (bridge level)
    input  logic        pc_reset,     // ATA engine reset (follows the PC)
    input  logic        card_present,

    output logic        disk_ready,   // probe finished (card or not)
    output logic        disk_present,
    output logic [31:0] disk_sectors,

    // sd_block_dev, PC-clock side
    input  logic        sd_init_done,
    input  logic        sd_init_ok,
    output logic        sd_cmd_valid,
    output logic        sd_cmd_write,
    output logic [31:0] sd_cmd_lba,
    output logic [4:0]  sd_cmd_count,
    input  logic        sd_busy,
    input  logic        sd_done,
    input  logic        sd_error,
    output logic [10:0] buf_addr,
    output logic [31:0] buf_wdata,
    output logic        buf_we,
    input  logic [31:0] buf_rdata,

    // system.sv management bus and IDE0 request
    output logic [15:0] mgmt_address,
    output logic        mgmt_read,
    output logic        mgmt_write,
    output logic [15:0] mgmt_writedata,
    input  logic [15:0] mgmt_readdata,
    input  logic [2:0]  ide_request,

    // debug events: a non-read/write command, an SD error
    output logic        ev_cmd,
    output logic [7:0]  ev_cmd_code,
    output logic        ev_sd_error
);

localparam logic [7:0] ST_RDY = 8'h40, ST_DSC = 8'h10, ST_DRQ = 8'h08,
                       ST_IRQ = 8'h04, ST_END = 8'h02, ST_ERR = 8'h01;
localparam logic [31:0] DEFAULT_SECTORS = 32'd1032192;   // 1024 x 16 x 63
localparam int PROBE_TIMEOUT = 300_000_000;             // 4 s at 75 MHz

// ---------------------------------------------------------------- mgmt bus engine
// WR: one write pulse. RD: hold the address, sample the registered readdata.
// RDBUF: sample the data FIFO word at its current position, then pulse a
// read to advance it. Each op leaves the bus idle long enough for ide.v's
// pointer update and its two-stage read path.
typedef enum logic [1:0] {B_WR, B_RD, B_RDBUF} bus_op_t;
logic       bus_go, bus_busy, bus_done;
bus_op_t    bus_op;
logic [7:0] bus_reg;               // address low byte
logic [15:0] bus_wdata, bus_rdata;
logic [3:0] bus_t;
logic       bus_pulsed;

always_ff @(posedge clk) begin
    mgmt_read  <= 1'b0;
    mgmt_write <= 1'b0;
    bus_done   <= 1'b0;
    if (por) begin
        bus_busy <= 1'b0;
    end else if (bus_go && !bus_busy) begin
        bus_busy       <= 1'b1;
        bus_t          <= '0;
        bus_pulsed     <= 1'b0;
        mgmt_address   <= {8'hF0, bus_reg};
        mgmt_writedata <= bus_wdata;
        if (bus_op == B_WR) begin
            mgmt_write <= 1'b1;
            bus_pulsed <= 1'b1;
        end
    end else if (bus_busy) begin
        bus_t <= bus_t + 1'b1;
        if (bus_op == B_RDBUF && !bus_pulsed && bus_t == 4'd5) begin
            bus_rdata  <= mgmt_readdata;
            mgmt_read  <= 1'b1;
            bus_pulsed <= 1'b1;
            bus_t      <= '0;
        end else if (bus_op == B_RD && bus_t == 4'd5) begin
            bus_rdata <= mgmt_readdata;
            bus_busy  <= 1'b0;
            bus_done  <= 1'b1;
        end else if (bus_pulsed && bus_t == 4'd7) begin
            bus_busy <= 1'b0;
            bus_done <= 1'b1;
        end
    end
end
initial begin
    bus_busy = 1'b0; mgmt_read = 1'b0; mgmt_write = 1'b0;
    mgmt_address = 16'hF000; mgmt_writedata = '0;
end

// ---------------------------------------------------------------- IDENTIFY data
logic [15:0] heads, spt, cylinders;    // heads 1-16, spt 1-255

localparam logic [8*20-1:0] SERIAL = "AOHD0000            ";
localparam logic [8*8-1:0]  FWREV  = "        ";
localparam logic [8*40-1:0] MODEL  = "z486 SD card                            ";

function automatic logic [15:0] str_word(input logic [8*40-1:0] s, input logic [7:0] i);
    // s left-aligned; ATA strings put the first character of a pair high
    logic [8*40-1:0] t;
    t = s << (16 * i);              // (a variable part-select crashes xelab)
    return t[8*40-1 -: 16];
endfunction

function automatic logic [15:0] id_word(input logic [7:0] w);
    logic [15:0] v;
    v = 16'h0000;
    case (w)
        8'd0:  v = 16'h0040;
        8'd1:  v = cylinders;
        8'd3:  v = heads;
        8'd4:  v = 16'(512 * spt);
        8'd5:  v = 16'd512;
        8'd6:  v = spt;
        8'd20: v = 16'd3;
        8'd21: v = 16'd512;
        8'd22: v = 16'd4;
        8'd47: v = 16'h8020;
        8'd48: v = 16'h0001;
        8'd49: v = 16'h0200;
        8'd50: v = 16'h4001;
        8'd51: v = 16'h0200;
        8'd52: v = 16'h0200;
        8'd53: v = 16'h0007;
        8'd54: v = cylinders;
        8'd55: v = heads;
        8'd56: v = spt;
        8'd57: v = disk_sectors[15:0];
        8'd58: v = disk_sectors[31:16];
        8'd59: v = 16'h0110;
        8'd60: v = disk_sectors[15:0];
        8'd61: v = disk_sectors[31:16];
        8'd65, 8'd66, 8'd67, 8'd68: v = 16'd120;
        8'd80: v = 16'h007E;
        8'd82: v = 16'h4200;
        8'd83: v = 16'h7000;
        8'd84: v = 16'h4000;
        8'd85: v = 16'h4200;
        8'd86: v = 16'h7000;
        8'd87: v = 16'h4000;
        8'd93: v = 16'h630B;
        8'd100: v = disk_sectors[15:0];
        8'd101: v = disk_sectors[31:16];
        default: begin
            if (w >= 8'd10 && w <= 8'd19) v = str_word({SERIAL, 160'd0}, w - 8'd10);
            if (w >= 8'd23 && w <= 8'd26) v = str_word({FWREV, 256'd0}, w - 8'd23);
            if (w >= 8'd27 && w <= 8'd46) v = str_word(MODEL, w - 8'd27);
        end
    endcase
    return v;
endfunction

// ---------------------------------------------------------------- cylinder divider
// cylinders = min(disk_sectors / (heads * spt), 65535), restoring division.
logic        div_go, div_busy;
logic [31:0] div_q, div_n;
logic [12:0] div_d;
logic [12:0] div_r;
logic [5:0]  div_i;
always_ff @(posedge clk) begin
    if (div_go) begin
        div_busy <= 1'b1;
        div_n    <= disk_sectors;
        div_d    <= 13'(heads * spt);
        div_r    <= '0;
        div_q    <= '0;
        div_i    <= 6'd32;
    end else if (div_busy) begin
        if (div_i == 0) begin
            div_busy  <= 1'b0;
            cylinders <= |div_q[31:16] ? 16'hFFFF : div_q[15:0];
        end else begin
            logic [13:0] trial;
            trial = {div_r, div_n[31]} - {1'b0, div_d};
            div_n <= div_n << 1;
            if (!trial[13]) begin
                div_r <= trial[12:0];
                div_q <= {div_q[30:0], 1'b1};
            end else begin
                div_r <= {div_r[11:0], div_n[31]};
                div_q <= {div_q[30:0], 1'b0};
            end
            div_i <= div_i - 1'b1;
        end
    end
end
initial div_busy = 1'b0;

// ---------------------------------------------------------------- main FSM
typedef enum logic [5:0] {
    P_WAIT, P_READ, P_READ_W, P_MBR_A, P_MBR_B, P_MBR_C, P_GEOM, P_GEOM_W, P_READY,
    A_INITIAL, A_INITIAL_W, A_IDLE, A_GETCMD, A_GETCMD_W, A_RESETDRV, A_RESETDRV_W,
    A_DOCMD, A_GEOM_W, A_SETREGS, A_SETREGS_W,
    A_SENDID, A_SENDID_W,
    A_RD_LBA1, A_RD_LBA2, A_RD_CHECK, A_RD_SD, A_RD_SD_W, A_RD_REGS,
    A_RD_SEND_A, A_RD_SEND_B, A_RD_SEND_C, A_RD_SEND_W, A_RD_WAITREQ,
    A_WR_REGS, A_WR_WAITREQ, A_WR_RECV, A_WR_RECV_W, A_WR_LBA1, A_WR_LBA2,
    A_WR_SD, A_WR_SD_W
} state_t;
state_t state, next_after_regs;

// taskfile as the model keeps it
logic [7:0]  r_io_size, r_error, r_status, r_cmd;
logic [15:0] r_count, r_sector;
logic [31:0] r_cyl;
logic [3:0]  r_head;
logic        r_drv, r_lba;
logic        irq_pending;

logic [8:0]  cnt;                 // word / register counter
logic [15:0] getcmd [0:5];
logic [31:0] lba, chs_t;
logic [31:0] ra_lba;              // read-ahead window
logic [4:0]  ra_cnt;
logic [3:0]  slot;
logic [15:0] half_lo;
logic [31:0] probe_timer;
logic [31:0] best_end, part_val;
logic [2:0]  part_i;              // entry 0-3, then the signature
logic [1:0]  part_h;              // halfword within the entry's 8 bytes
logic        sig_ok;
logic        geom_dirty;

wire [4:0] ra_take = r_count > 16'd16 ? 5'd16 : r_count[4:0];

// next sector's taskfile address (model's put_lba(get_lba() + 1))
task advance_address();
    if (r_lba) begin
        {r_head, r_cyl[15:0], r_sector[7:0]} <= {r_head, r_cyl[15:0], r_sector[7:0]} + 1'b1;
    end else if (r_sector[7:0] >= spt[7:0]) begin
        r_sector <= 16'd1;
        if ({12'd0, r_head} + 16'd1 >= heads) begin
            r_head <= '0;
            r_cyl  <= r_cyl + 1'b1;
        end else begin
            r_head <= r_head + 1'b1;
        end
    end else begin
        r_sector <= r_sector + 1'b1;
    end
endtask

// halfword w of the sector buffer (16-bit units)
function automatic logic [10:0] half_addr(input logic [3:0] s, input logic [7:0] w);
    return {s, w[7:1]};
endfunction

always_ff @(posedge clk) begin
    bus_go       <= 1'b0;
    div_go       <= 1'b0;
    sd_cmd_valid <= 1'b0;
    buf_we       <= 1'b0;
    ev_cmd       <= 1'b0;
    ev_sd_error  <= 1'b0;

    if (por) begin
        state        <= P_WAIT;
        disk_ready   <= 1'b0;
        disk_present <= 1'b0;
        disk_sectors <= DEFAULT_SECTORS;
        heads        <= 16'd16;
        spt          <= 16'd63;
        probe_timer  <= '0;
        ra_cnt       <= '0;
    end else if (pc_reset && disk_ready) begin
        // the PC is in reset: start over as the model does after reset
        state       <= A_INITIAL;
        r_io_size   <= 8'd0;
        r_error     <= 8'd0;
        r_count     <= 16'd1;
        r_sector    <= 16'd1;
        r_cyl       <= '0;
        r_head      <= '0;
        r_drv       <= 1'b0;
        r_lba       <= 1'b0;
        r_status    <= ST_RDY;
        heads       <= 16'd16;
        spt         <= 16'd63;
        ra_cnt      <= '0;
        geom_dirty  <= 1'b1;
    end else begin
        case (state)
            // ------------------------------------------------ probe
            P_WAIT: begin
                probe_timer <= probe_timer + 1'b1;
                if (!card_present || probe_timer == PROBE_TIMEOUT) begin
                    state <= P_READY;
                end else if (sd_init_done) begin
                    if (sd_init_ok) state <= P_READ;
                    else            state <= P_READY;
                end
            end
            P_READ: if (!sd_busy) begin
                sd_cmd_write <= 1'b0;
                sd_cmd_lba   <= 32'd0;
                sd_cmd_count <= 5'd1;
                sd_cmd_valid <= 1'b1;
                state        <= P_READ_W;
            end
            P_READ_W: if (sd_done) begin
                if (sd_error) begin
                    ev_sd_error <= 1'b1;
                    state <= P_READY;
                end else begin
                    disk_present <= 1'b1;
                    best_end <= '0;
                    part_i   <= '0;
                    part_h   <= '0;
                    state    <= P_MBR_A;
                end
            end
            // Partition entry i: start LBA at bytes 454+16i, size at 458+16i,
            // i.e. halfwords 227+8i .. 230+8i. Signature 0xAA55 at halfword 255.
            P_MBR_A: begin
                buf_addr <= part_i == 3'd4 ? half_addr(4'd0, 8'd255)
                                           : half_addr(4'd0, 8'(227 + 8 * part_i + part_h));
                state <= P_MBR_B;
            end
            P_MBR_B: state <= P_MBR_C;                // buffer read latency
            P_MBR_C: begin
                logic [7:0]  hw;
                logic [15:0] h;
                hw = part_i == 3'd4 ? 8'd255 : 8'(227 + 8 * part_i + part_h);
                h  = hw[0] ? buf_rdata[31:16] : buf_rdata[15:0];
                if (part_i == 3'd4) begin
                    sig_ok <= h == 16'hAA55;
                    state  <= P_GEOM;
                end else begin
                    case (part_h)
                        2'd0: part_val[15:0]  <= h;
                        2'd1: part_val[31:16] <= h;
                        2'd2: part_val        <= part_val + {16'd0, h};
                        2'd3: begin
                            if (part_val + {h, 16'd0} > best_end)
                                best_end <= part_val + {h, 16'd0};
                        end
                    endcase
                    part_h <= part_h + 1'b1;
                    if (part_h == 2'd3) part_i <= part_i + 1'b1;
                    state <= P_MBR_A;
                end
            end
            P_GEOM: begin
                if (sig_ok && best_end != 0) disk_sectors <= best_end;
                state <= P_GEOM_W;
            end
            P_GEOM_W: begin
                if (!div_busy && !div_go) begin
                    div_go <= 1'b1;
                    state  <= P_READY;
                end
            end
            P_READY: if (!div_busy && !div_go) disk_ready <= 1'b1;

            // ------------------------------------------------ ATA
            A_INITIAL: if (geom_dirty) begin
                if (!div_busy) begin                // cylinders for 16 x 63
                    div_go     <= 1'b1;
                    geom_dirty <= 1'b0;
                end
            end else if (!bus_busy && !div_busy && !div_go) begin
                bus_op    <= B_WR;
                bus_reg   <= 8'd6;
                bus_wdata <= disk_present ? 16'h0009 : 16'h0008;
                bus_go    <= 1'b1;
                state     <= A_INITIAL_W;
            end
            A_INITIAL_W: if (bus_done) state <= A_IDLE;

            A_IDLE: if (!bus_busy) begin
                if (ide_request == 3'd4) begin
                    cnt   <= '0;
                    state <= A_GETCMD;
                end else if (ide_request == 3'd6) begin
                    bus_op  <= B_RD;
                    bus_reg <= 8'd5;
                    bus_go  <= 1'b1;
                    state   <= A_RESETDRV_W;
                end
            end
            A_GETCMD: begin
                bus_op  <= B_RD;
                bus_reg <= cnt[7:0];
                bus_go  <= 1'b1;
                state   <= A_GETCMD_W;
            end
            A_GETCMD_W: if (bus_done) begin
                getcmd[cnt[2:0]] <= bus_rdata;
                if (cnt == 9'd5) state <= A_DOCMD;
                else begin
                    cnt   <= cnt + 1'b1;
                    state <= A_GETCMD;
                end
            end
            A_RESETDRV_W: if (bus_done) begin
                r_drv    <= bus_rdata[4];
                r_lba    <= bus_rdata[6];
                r_head   <= '0;
                r_error  <= 8'd0;
                r_sector <= 16'd1;
                r_count  <= 16'd1;
                r_cyl    <= (disk_present && !bus_rdata[4]) ? 32'h0000 : 32'hFFFF;
                r_status <= ST_RDY;
                next_after_regs <= A_IDLE;
                cnt      <= '0;
                state    <= A_SETREGS;
            end

            A_DOCMD: begin
                // taskfile, HOB bytes masked off as the model does
                logic [7:0] c;
                logic       d;
                c = getcmd[5][15:8];
                d = getcmd[5][4];
                r_cmd    <= c;
                r_count  <= {8'd0, getcmd[1][7:0]};
                r_sector <= {8'd0, getcmd[1][15:8]};
                r_cyl    <= {16'd0, getcmd[2]};
                r_head   <= getcmd[5][3:0];
                r_drv    <= d;
                r_lba    <= getcmd[5][6];
                cnt      <= '0;
                next_after_regs <= A_IDLE;
                if (c != 8'h20 && c != 8'h21 && c != 8'h30 && c != 8'h31) begin
                    ev_cmd      <= 1'b1;
                    ev_cmd_code <= c;
                end
                if (!disk_present || d) begin
                    r_error  <= 8'h04;
                    r_status <= ST_RDY | ST_ERR | ST_IRQ;
                    state    <= A_SETREGS;
                end else begin
                    if ((c == 8'h20 || c == 8'h21 || c == 8'h30 || c == 8'h31) &&
                        getcmd[1][7:0] == 8'd0)
                        r_count <= 16'd256;
                    case (c)
                        8'hEC: begin
                            r_io_size <= 8'd1;
                            r_error   <= 8'd0;
                            r_count   <= 16'd1;
                            r_sector  <= 16'd1;
                            r_cyl     <= '0;
                            r_head    <= '0;
                            r_lba     <= 1'b0;
                            r_status  <= ST_RDY | ST_DRQ | ST_IRQ | ST_END;
                            state     <= A_SENDID;
                        end
                        8'h20, 8'h21: state <= A_RD_LBA1;
                        8'h30, 8'h31: begin
                            irq_pending <= 1'b0;
                            state       <= A_WR_REGS;
                        end
                        8'h91: begin
                            heads    <= {12'd0, getcmd[5][3:0]} + 16'd1;
                            spt      <= getcmd[1][7:0] == 0 ? 16'd63 : {8'd0, getcmd[1][7:0]};
                            r_status <= ST_RDY | ST_IRQ;
                            state    <= A_GEOM_W;
                        end
                        8'h40: begin
                            r_status <= ST_RDY | ST_IRQ;
                            state    <= A_SETREGS;
                        end
                        default: begin
                            if (c[7:4] == 4'h1) begin
                                r_status <= ST_RDY | ST_IRQ;
                                r_cyl    <= '0;
                            end else begin
                                r_error  <= 8'h04;
                                r_status <= ST_RDY | ST_ERR | ST_IRQ;
                            end
                            state <= A_SETREGS;
                        end
                    endcase
                end
            end
            A_GEOM_W: if (!div_busy && !div_go) begin
                div_go <= 1'b1;
                state  <= A_SETREGS;
            end

            // write the taskfile back: six words, then the next state
            A_SETREGS: if (!bus_busy && !div_busy && !div_go) begin
                logic [7:0] st;
                st = r_status[3] ? r_status : (r_status | ST_DSC);
                bus_op  <= B_WR;
                bus_reg <= cnt[7:0];
                case (cnt[2:0])
                    3'd0: bus_wdata <= {r_error, r_io_size};
                    3'd1: bus_wdata <= {r_sector[7:0], r_count[7:0]};
                    3'd2: bus_wdata <= r_cyl[15:0];
                    3'd3: bus_wdata <= r_cyl[31:16];
                    3'd4: bus_wdata <= 16'd0;
                    default: bus_wdata <= {st, r_lba ? 8'hE0 : 8'hA0} | {11'd0, r_drv, r_head};
                endcase
                bus_go <= 1'b1;
                state  <= A_SETREGS_W;
            end
            A_SETREGS_W: if (bus_done) begin
                if (cnt == 9'd5) begin
                    if (r_status[3] == 1'b0) r_status <= r_status | ST_DSC;
                    cnt   <= '0;
                    state <= next_after_regs;
                end else begin
                    cnt   <= cnt + 1'b1;
                    state <= A_SETREGS;
                end
            end

            A_SENDID: begin
                bus_op    <= B_WR;
                bus_reg   <= 8'hFF;
                bus_wdata <= id_word(cnt[7:0]);
                bus_go    <= 1'b1;
                state     <= A_SENDID_W;
            end
            A_SENDID_W: if (bus_done) begin
                if (cnt == 9'd255) begin
                    cnt   <= '0;
                    next_after_regs <= A_IDLE;
                    state <= A_SETREGS;
                end else begin
                    cnt   <= cnt + 1'b1;
                    state <= A_SENDID;
                end
            end

            // ------------------------------------------------ READ SECTORS
            A_RD_LBA1: begin
                chs_t <= r_cyl[15:0] * heads[4:0] + {28'd0, r_head};
                state <= A_RD_LBA2;
            end
            A_RD_LBA2: begin
                lba   <= r_lba ? {4'd0, r_head, r_cyl[15:0], r_sector[7:0]}
                               : chs_t * spt[7:0] + {24'd0, r_sector[7:0]} - 32'd1;
                state <= A_RD_CHECK;
            end
            A_RD_CHECK: begin
                if (ra_cnt != 0 && lba - ra_lba < {27'd0, ra_cnt}) begin
                    slot  <= 4'(lba - ra_lba);
                    state <= A_RD_REGS;
                end else begin
                    state <= A_RD_SD;
                end
            end
            A_RD_SD: if (!sd_busy) begin
                sd_cmd_write <= 1'b0;
                sd_cmd_lba   <= lba;
                sd_cmd_count <= ra_take;
                sd_cmd_valid <= 1'b1;
                ra_cnt       <= '0;
                state        <= A_RD_SD_W;
            end
            A_RD_SD_W: if (sd_done) begin
                if (sd_error) begin
                    ev_sd_error <= 1'b1;
                    r_error  <= 8'h40;
                    r_status <= ST_RDY | ST_ERR | ST_IRQ;
                    next_after_regs <= A_IDLE;
                    cnt      <= '0;
                    state    <= A_SETREGS;
                end else begin
                    ra_lba <= lba;
                    ra_cnt <= sd_cmd_count;
                    slot   <= '0;
                    state  <= A_RD_REGS;
                end
            end
            A_RD_REGS: begin
                advance_address();
                r_count   <= r_count - 1'b1;
                r_io_size <= 8'd1;
                r_status  <= ST_RDY | ST_DRQ | ST_IRQ | (r_count == 16'd1 ? ST_END : 8'd0);
                cnt       <= '0;
                state     <= A_RD_SEND_A;
            end
            A_RD_SEND_A: begin
                buf_addr <= half_addr(slot, cnt[7:0]);
                state    <= A_RD_SEND_B;
            end
            A_RD_SEND_B: state <= A_RD_SEND_C;      // wait for the buffer
            A_RD_SEND_C: if (!bus_busy) begin
                bus_op    <= B_WR;
                bus_reg   <= 8'hFF;
                bus_wdata <= cnt[0] ? buf_rdata[31:16] : buf_rdata[15:0];
                bus_go    <= 1'b1;
                state     <= A_RD_SEND_W;
            end
            A_RD_SEND_W: if (bus_done) begin
                if (cnt == 9'd255) begin
                    cnt   <= '0;
                    next_after_regs <= r_count != 0 ? A_RD_WAITREQ : A_IDLE;
                    state <= A_SETREGS;
                end else begin
                    cnt   <= cnt + 1'b1;
                    state <= A_RD_SEND_A;
                end
            end
            A_RD_WAITREQ: begin
                if (ide_request == 3'd5)      state <= A_RD_LBA1;
                else if (ide_request != 3'd0) state <= A_IDLE;
            end

            // ------------------------------------------------ WRITE SECTORS
            A_WR_REGS: begin
                r_status    <= ST_RDY | ST_DRQ | (irq_pending ? ST_IRQ : 8'd0);
                irq_pending <= 1'b1;
                r_io_size   <= 8'd1;
                ra_cnt      <= '0;                  // the read-ahead may go stale
                cnt         <= '0;
                next_after_regs <= A_WR_WAITREQ;
                state       <= A_SETREGS;
            end
            A_WR_WAITREQ: begin
                if (ide_request == 3'd5) begin
                    cnt   <= '0;
                    state <= A_WR_RECV;
                end else if (ide_request != 3'd0) begin
                    state <= A_IDLE;
                end
            end
            A_WR_RECV: if (!bus_busy) begin
                bus_op  <= B_RDBUF;
                bus_reg <= 8'hFF;
                bus_go  <= 1'b1;
                state   <= A_WR_RECV_W;
            end
            A_WR_RECV_W: if (bus_done) begin
                if (!cnt[0]) begin
                    half_lo <= bus_rdata;
                end else begin
                    buf_addr  <= half_addr(4'd0, cnt[7:0]);
                    buf_wdata <= {bus_rdata, half_lo};
                    buf_we    <= 1'b1;
                end
                if (cnt == 9'd255) state <= A_WR_LBA1;
                else begin
                    cnt   <= cnt + 1'b1;
                    state <= A_WR_RECV;
                end
            end
            A_WR_LBA1: begin
                chs_t <= r_cyl[15:0] * heads[4:0] + {28'd0, r_head};
                state <= A_WR_LBA2;
            end
            A_WR_LBA2: begin
                lba   <= r_lba ? {4'd0, r_head, r_cyl[15:0], r_sector[7:0]}
                               : chs_t * spt[7:0] + {24'd0, r_sector[7:0]} - 32'd1;
                state <= A_WR_SD;
            end
            A_WR_SD: if (!sd_busy) begin
                sd_cmd_write <= 1'b1;
                sd_cmd_lba   <= lba;
                sd_cmd_count <= 5'd1;
                sd_cmd_valid <= 1'b1;
                state        <= A_WR_SD_W;
            end
            A_WR_SD_W: if (sd_done) begin
                cnt <= '0;
                if (sd_error) begin
                    ev_sd_error <= 1'b1;
                    r_error  <= 8'h40;
                    r_status <= ST_RDY | ST_ERR | ST_IRQ;
                    next_after_regs <= A_IDLE;
                    state    <= A_SETREGS;
                end else begin
                    advance_address();
                    r_count <= r_count - 1'b1;
                    if (r_count == 16'd1) begin
                        r_status <= ST_RDY | ST_IRQ;
                        next_after_regs <= A_IDLE;
                        state    <= A_SETREGS;
                    end else begin
                        state <= A_WR_REGS;
                    end
                end
            end

            default: state <= A_IDLE;
        endcase
    end
end
initial begin
    state = P_WAIT; disk_ready = 1'b0; disk_present = 1'b0;
    sd_cmd_valid = 1'b0; buf_we = 1'b0; bus_go = 1'b0; div_go = 1'b0;
end

endmodule
