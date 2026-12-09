// PMU events from pc_top and system.sv ports (phase 0: no CPU change).
// Event numbers come from tools/pmu/events.toml (pmu_pkg). All inputs are on
// clk_sys; outputs are registered once.

module pmu_board_events
    import pmu_pkg::*;
(
    input  logic        clk,

    // CPU memory port (system.sv ext_mem0)
    input  logic        mem0_valid,
    input  logic        mem0_ready,
    input  logic        mem0_write,
    input  logic        mem0_line_read,
    input  logic        mem0_resp_valid,
    input  logic        mem0_line_resp_valid,
    // DMA memory port (ext_mem1)
    input  logic        mem1_valid,
    input  logic        mem1_ready,
    // chipset DDR port (VGA framebuffer); a read is accepted when !busy
    input  logic        aux_rd,
    input  logic        aux_busy,

    // CPU context (system.sv cpu_* ports)
    input  logic        cpu_pe,
    input  logic        cpu_vm,
    input  logic [15:0] cpu_cs,

    // CPU event port (system.sv cpu_perf_ev, our z486_MiSTer fork): events
    // 1-31, 2 bits each at [2n+1:2n], already registered in the CPU
    input  logic [63:0] cpu_perf_ev,

    output logic [PMU_NEV*PMU_INC_BITS-1:0] ev,
    output logic [4:0]  mode                    // {cpl3, cpl12, cpl0, v86, real}
);

localparam int IB = PMU_INC_BITS;
if (IB != 2) begin : g_ib_check
    $error("cpu_perf_ev carries 2-bit increments; PMU_INC_BITS must be 2");
end

wire mem0_acc = mem0_valid && mem0_ready;
wire rd_acc   = mem0_acc && !mem0_write;
wire rd_done  = mem0_resp_valid || mem0_line_resp_valid;

// reads outstanding (saturates at 3, never below 0)
logic [1:0] outstanding;
always_ff @(posedge clk) begin
    case ({rd_acc, rd_done})
        2'b10: if (outstanding != 2'd3) outstanding <= outstanding + 1'b1;
        2'b01: if (outstanding != 2'd0) outstanding <= outstanding - 1'b1;
        default: ;
    endcase
end
initial outstanding = '0;

always_ff @(posedge clk) begin
    ev <= '0;
    ev[IB +: 31*IB] <= cpu_perf_ev[63:2];                 // CPU events 1-31
    ev[PMU_EV_CYCLES*IB                +: IB] <= IB'(1);
    ev[PMU_EV_MEM_REQUESTS*IB          +: IB] <= IB'(mem0_acc);
    ev[PMU_EV_MEM_LINE_READS*IB        +: IB] <= IB'(mem0_acc && mem0_line_read);
    ev[PMU_EV_MEM_WRITES*IB            +: IB] <= IB'(mem0_acc && mem0_write);
    ev[PMU_EV_MEM_WAIT_CYCLES*IB       +: IB] <= IB'(mem0_valid && !mem0_ready);
    ev[PMU_EV_MEM_READS_OUTSTANDING*IB +: IB] <= outstanding;
    ev[PMU_EV_DMA_REQUESTS*IB          +: IB] <= IB'(mem1_valid && mem1_ready);
    ev[PMU_EV_AUX_READS*IB             +: IB] <= IB'(aux_rd && !aux_busy);

    // z486 keeps CPL in CS[1:0] in protected mode (see the cosim notes)
    mode <= !cpu_pe              ? 5'b00001 :
            cpu_vm               ? 5'b00010 :
            cpu_cs[1:0] == 2'd0  ? 5'b00100 :
            cpu_cs[1:0] == 2'd3  ? 5'b10000 : 5'b01000;
end

endmodule
