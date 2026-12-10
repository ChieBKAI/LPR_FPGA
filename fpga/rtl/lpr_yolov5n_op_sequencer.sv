`default_nettype none
// Issues the lowered primitive schedule; the operator backend acknowledges
// each command and pulses i_op_done after its output tensor is committed.
module lpr_yolov5n_op_sequencer #(
    parameter integer PR_OP_COUNT = 85,
    parameter integer PR_DESC_WIDTH = 80,
    parameter INIT_FILE = "op_dispatch.mem",
    parameter integer PR_CONFIG_WIDTH = 384,
    parameter CONFIG_FILE = "op_config.mem",
    parameter bit PR_DISPATCH_FROM_CONFIG = 0
) (
    input logic i_clk,
    input logic i_rstn,
    input logic i_start,
    output logic o_busy,
    output logic o_done,
    output logic o_op_valid,
    input logic i_op_ready,
    output logic [7:0] o_op_id,
    output logic [3:0] o_opcode,
    output logic [3:0] o_src_count,
    output logic [7:0] o_src0,
    output logic [7:0] o_src1,
    output logic [7:0] o_src2,
    output logic [7:0] o_src3,
    output logic [7:0] o_destination,
    output logic [5:0] o_conv_index,
    output logic o_silu,
    output logic [PR_CONFIG_WIDTH-1:0] o_runtime_config,
    input logic i_op_done
);
    localparam integer PR_INDEX_WIDTH = (PR_OP_COUNT > 1) ? $clog2(PR_OP_COUNT) : 1;
    localparam logic [1:0] ST_IDLE = 2'd0;
    localparam logic [1:0] ST_ISSUE = 2'd1;
    localparam logic [1:0] ST_WAIT = 2'd2;
    logic [1:0] reg_state;
    logic [7:0] reg_op;
    logic [PR_INDEX_WIDTH-1:0] w_rom_index;
    logic [PR_DESC_WIDTH-1:0] reg_desc [0:PR_OP_COUNT-1];
    logic [PR_CONFIG_WIDTH-1:0] reg_config [0:PR_OP_COUNT-1];
    wire [79:0] dispatch;

    initial $readmemh(CONFIG_FILE, reg_config);
    if (PR_DISPATCH_FROM_CONFIG) begin : g_config_dispatch
        // The fixed-model config embeds the same 63-bit command header.
        assign dispatch = {o_runtime_config[383:321], 17'd0};
    end else begin : g_descriptor_dispatch
        initial $readmemh(INIT_FILE, reg_desc);
        assign dispatch = reg_desc[w_rom_index];
    end

    assign w_rom_index = reg_op[PR_INDEX_WIDTH-1:0];
    assign o_busy = reg_state != ST_IDLE;
    assign o_op_valid = reg_state == ST_ISSUE;
    assign o_op_id = dispatch[79:72];
    assign o_opcode = dispatch[71:68];
    assign o_src_count = dispatch[67:64];
    assign o_src0 = dispatch[63:56];
    assign o_src1 = dispatch[55:48];
    assign o_src2 = dispatch[47:40];
    assign o_src3 = dispatch[39:32];
    assign o_destination = dispatch[31:24];
    assign o_conv_index = dispatch[23:18];
    assign o_silu = dispatch[17];
    assign o_runtime_config = reg_config[w_rom_index];

    always_ff @(posedge i_clk) begin
        if (!i_rstn) begin
            reg_state <= ST_IDLE;
            reg_op <= '0;
            o_done <= 1'b0;
        end else begin
            o_done <= 1'b0;
            case (reg_state)
                ST_IDLE: if (i_start) begin
                    reg_op <= '0;
                    reg_state <= ST_ISSUE;
                end
                ST_ISSUE: if (i_op_ready) reg_state <= ST_WAIT;
                ST_WAIT: if (i_op_done) begin
                    if (reg_op == 8'(PR_OP_COUNT-1)) begin
                        reg_state <= ST_IDLE;
                        o_done <= 1'b1;
                    end else begin
                        reg_op <= reg_op + 1'b1;
                        reg_state <= ST_ISSUE;
                    end
                end
                default: reg_state <= ST_IDLE;
            endcase
        end
    end
endmodule
`default_nettype wire
