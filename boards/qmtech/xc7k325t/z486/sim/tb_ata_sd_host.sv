// Testbench: ata_sd_host driving z486_MiSTer's ide.v, with a behavioral SD
// block device, and the CPU side of ide.v driven by tasks. Checks the probe,
// a drive reset, IDENTIFY, a two-sector READ SECTORS and a WRITE SECTORS.
//
// Run (from this folder): see run_tb_ata.sh

`timescale 1ns/1ps
module tb_ata_sd_host;

logic clk = 0;
always #6.667 clk = !clk;          // 75 MHz

logic por = 1, pc_reset = 1;

// ---------------------------------------------------------------- fake SD
logic        sd_init_done = 0, sd_init_ok = 1;
logic        sd_cmd_valid, sd_cmd_write, sd_busy = 0, sd_done = 0, sd_error = 0;
logic [31:0] sd_cmd_lba;
logic [4:0]  sd_cmd_count;
logic [10:0] buf_addr;
logic [31:0] buf_wdata, buf_rdata;
logic        buf_we;
logic [31:0] sbuf [0:2047];
logic [31:0] last_write_lba = '1;
int          write_cmds = 0;

always_ff @(posedge clk) begin
    if (buf_we) sbuf[buf_addr] <= buf_wdata;
    buf_rdata <= sbuf[buf_addr];
end

// halfword j of sector L reads {L[7:0], j[7:0]}
initial begin
    repeat (200) @(posedge clk);
    sd_init_done = 1;
    forever begin
        @(posedge clk);
        if (sd_cmd_valid && !sd_busy) begin
            logic        w;
            logic [31:0] l;
            logic [4:0]  n;
            w = sd_cmd_write; l = sd_cmd_lba; n = sd_cmd_count;
            sd_busy <= 1;
            repeat (300) @(posedge clk);
            if (!w) begin
                for (int s = 0; s < n; s++)
                    for (int k = 0; k < 128; k++) begin
                        logic [7:0] lb;
                        lb = 8'(l + s);
                        sbuf[s*128 + k] = {lb, 8'(2*k+1), lb, 8'(2*k)};
                    end
            end else begin
                last_write_lba = l;
                write_cmds++;
            end
            sd_done <= 1; sd_busy <= 0;
            @(posedge clk);
            sd_done <= 0;
        end
    end
end

// ---------------------------------------------------------------- DUT
logic [15:0] mgmt_address, mgmt_writedata, mgmt_readdata;
logic        mgmt_read, mgmt_write;
logic [2:0]  request;
logic        disk_ready, disk_present;
logic [31:0] disk_sectors;
logic        ev_cmd, ev_sd_error;
logic [7:0]  ev_cmd_code;

ata_sd_host dut (
    .clk, .por, .pc_reset, .card_present(1'b1),
    .disk_ready, .disk_present, .disk_sectors,
    .sd_init_done, .sd_init_ok, .sd_cmd_valid, .sd_cmd_write, .sd_cmd_lba,
    .sd_cmd_count, .sd_busy, .sd_done, .sd_error,
    .buf_addr, .buf_wdata, .buf_we, .buf_rdata,
    .mgmt_address, .mgmt_read, .mgmt_write, .mgmt_writedata, .mgmt_readdata,
    .ide_request(request), .ev_cmd, .ev_cmd_code, .ev_sd_error);

logic [3:0]  io_address = 0;
logic        io_read = 0, io_write = 0, io_32 = 0;
logic [31:0] io_writedata = 0, io_readdata;
logic        irq;
wire         cs = mgmt_address[15:8] == 8'hF0;

ide ide0 (
    .clk(clk), .rst_n(!pc_reset), .irq(irq), .drq(), .use_fast(1'b1), .no_data(),
    .drive_en(), .io_address, .io_read, .io_readdata, .io_write, .io_writedata,
    .io_32, .io_wait(), .request(request),
    .mgmt_address(mgmt_address[3:0]), .mgmt_write(mgmt_write & cs),
    .mgmt_writedata(mgmt_writedata), .mgmt_read(mgmt_read & cs),
    .mgmt_readdata(mgmt_readdata));

// ---------------------------------------------------------------- CPU side
task io_wr(input logic [3:0] a, input logic [15:0] d);
    @(posedge clk); io_address <= a; io_writedata <= {16'd0, d}; io_write <= 1;
    @(posedge clk); io_write <= 0;
    repeat (4) @(posedge clk);
endtask

task io_rd(input logic [3:0] a, output logic [15:0] d);
    @(posedge clk); io_address <= a; io_read <= 1;
    @(posedge clk); io_read <= 0;
    @(posedge clk); d = io_readdata[15:0];
    repeat (3) @(posedge clk);
endtask

int errors = 0;
task automatic check(input string what, input logic [15:0] got, input logic [15:0] exp);
    if (got !== exp) begin
        $display("FAIL %s: got %04x expected %04x", what, got, exp);
        errors++;
    end
endtask

task automatic wait_drq(input string what);
    logic [15:0] st;
    int t;
    t = 0;
    do begin
        io_rd(4'd7, st);
        t++;
        if (t > 20000) begin $display("FAIL %s: timeout, status %02x", what, st[7:0]); errors++; return; end
    end while (st[7] || !st[3]);
endtask

task automatic wait_not_busy(input string what, output logic [7:0] st_out);
    logic [15:0] st;
    int t;
    t = 0;
    do begin
        io_rd(4'd7, st);
        t++;
        if (t > 20000) begin $display("FAIL %s: timeout, status %02x", what, st[7:0]); errors++; break; end
    end while (st[7]);
    st_out = st[7:0];
endtask

initial begin
    logic [15:0] d;
    logic [7:0]  st;
    repeat (20) @(posedge clk);
    por <= 0;
    wait (disk_ready);
    $display("probe: present=%0d sectors=%0d", disk_present, disk_sectors);
    if (disk_sectors != 32'd1032192) begin $display("FAIL probe size"); errors++; end
    repeat (10) @(posedge clk);
    pc_reset <= 0;
    repeat (3000) @(posedge clk);          // INITIAL write and the reset request
    check("request idle after reset", {13'd0, request}, 16'd0);

    // IDENTIFY
    io_wr(4'd6, 16'hA0);
    io_wr(4'd7, 16'hEC);
    wait_drq("identify");
    for (int j = 0; j < 256; j++) begin
        io_rd(4'd0, d);
        if (j == 0)  check("id[0]", d, 16'h0040);
        if (j == 1)  check("id[1] cylinders", d, 16'd1024);
        if (j == 3)  check("id[3] heads", d, 16'd16);
        if (j == 6)  check("id[6] spt", d, 16'd63);
        if (j == 27) check("id[27] model", d, 16'h7A34);   // "z4"
        if (j == 49) check("id[49]", d, 16'h0200);
        if (j == 60) check("id[60]", d, 16'(32'd1032192));
        if (j == 61) check("id[61]", d, 16'(32'd1032192 >> 16));
    end
    wait_not_busy("identify end", st);
    check("identify end status", {8'd0, st & 8'hC9}, 16'h0040);

    // READ SECTORS: 2 sectors from LBA 5
    io_wr(4'd2, 16'd2);
    io_wr(4'd3, 16'd5);
    io_wr(4'd4, 16'd0);
    io_wr(4'd5, 16'd0);
    io_wr(4'd6, 16'hE0);
    io_wr(4'd7, 16'h20);
    for (int s = 0; s < 2; s++) begin
        wait_drq($sformatf("read sector %0d", s));
        for (int j = 0; j < 256; j++) begin
            io_rd(4'd0, d);
            if (j < 4 || j > 252) check($sformatf("read s%0d w%0d", s, j), d, {8'(5 + s), 8'(j)});
        end
    end
    wait_not_busy("read end", st);
    check("read end status", {8'd0, st & 8'hC9}, 16'h0040);
    io_rd(4'd3, d); check("lba after read", d & 16'hFF, 16'd7);

    // WRITE SECTORS: 1 sector at LBA 9
    io_wr(4'd2, 16'd1);
    io_wr(4'd3, 16'd9);
    io_wr(4'd4, 16'd0);
    io_wr(4'd5, 16'd0);
    io_wr(4'd6, 16'hE0);
    io_wr(4'd7, 16'h30);
    wait_drq("write");
    for (int j = 0; j < 256; j++) io_wr(4'd0, 16'hC000 + 16'(j));
    wait_not_busy("write end", st);
    repeat (50) @(posedge clk);
    check("write end status", {8'd0, st & 8'hC9}, 16'h0040);
    check("write lba", last_write_lba[15:0], 16'd9);
    check("write cmds", 16'(write_cmds), 16'd1);
    check("write data w0", sbuf[0][15:0], 16'hC000);
    check("write data w1", sbuf[0][31:16], 16'hC001);
    check("write data w255", sbuf[127][31:16], 16'hC0FF);

    if (errors == 0) $display("PASS");
    else             $display("%0d errors", errors);
    $finish;
end

initial begin
    #20ms $display("FAIL: global timeout"); $finish;
end

endmodule
