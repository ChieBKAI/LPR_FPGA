`default_nettype none
// Runtime-configured convolution executor for the lowered YOLOv5n schedule.
module lpr_yolov5n_conv_runtime_backend #(
    parameter integer PR_CONV_COUNT = 60
) (
    input logic i_clk,
    input logic i_rstn,
    input logic i_cmd_valid,
    output logic o_cmd_ready,
    input logic [7:0] i_op_id,
    input logic [3:0] i_opcode,
    input logic [3:0] i_src_count,
    input logic [7:0] i_src0,
    input logic [7:0] i_destination,
    input logic [5:0] i_conv_index,
    input logic i_silu,
    input logic [383:0] i_runtime_config,
    output logic o_busy,
    output logic o_op_done,
    output logic [7:0] o_input_tensor,
    output logic o_input_active,
    output logic [31:0] o_input_addr,
    input logic signed [7:0] i_input_data,
    output logic [31:0] o_weight_addr,
    input logic signed [7:0] i_weight_data,
    output logic [31:0] o_bias_addr,
    input logic signed [31:0] i_bias,
    output logic [31:0] o_requant_addr,
    input logic [30:0] i_multiplier,
    input logic signed [7:0] i_shift,
    output logic [13:0] o_silu_addr,
    input logic signed [7:0] i_silu_data,
    input logic i_step,
    output logic o_output_valid,
    input logic i_output_ready,
    output logic [7:0] o_output_tensor,
    output logic [31:0] o_output_addr,
    output logic signed [31:0] o_output_accumulator,
    output logic signed [7:0] o_output_conv_code,
    output logic signed [7:0] o_output_code
);
    logic w_engine_done, w_engine_busy, w_term_active, w_valid;
    logic [7:0] w_silu_addr;
    logic [5:0] w_conv_index;
    logic w_accept;
    logic [31:0] w_output_addr;
    logic signed [31:0] w_accumulator;
    logic signed [7:0] w_conv_code, w_code;

    assign w_conv_index = i_runtime_config[327:322];
    assign o_cmd_ready = !w_engine_busy && i_opcode == 4'd1 && i_src_count == 4'd1 &&
                         i_runtime_config[383:376] == i_op_id &&
                         i_runtime_config[375:372] == i_opcode &&
                         i_runtime_config[371:368] == i_src_count &&
                         i_runtime_config[367:360] == i_src0 &&
                         i_runtime_config[359:352] == 8'hff &&
                         i_runtime_config[351:344] == 8'hff &&
                         i_runtime_config[343:336] == 8'hff &&
                         i_runtime_config[335:328] == i_destination &&
                         i_runtime_config[327:322] == i_conv_index &&
                         i_runtime_config[321] == i_silu &&
                         i_runtime_config[144:128] == 17'd0 &&
                         i_runtime_config[88:57] == 32'hffffffff &&
                         i_runtime_config[56:0] == 57'd0 &&
                         w_conv_index == i_conv_index && w_conv_index < 6'(PR_CONV_COUNT);
    assign w_accept = i_cmd_valid && o_cmd_ready;
    assign o_busy = w_engine_busy;
    assign o_op_done = w_engine_done;
    assign o_input_tensor = i_runtime_config[367:360];
    assign o_input_active = w_term_active;
    assign o_output_valid = w_valid;
    assign o_output_tensor = i_runtime_config[335:328];
    assign o_output_accumulator = w_accumulator;
    assign o_output_conv_code = w_conv_code;
    assign o_output_code = w_code;
    assign o_output_addr = w_output_addr;
    assign o_silu_addr = 14'(32'(w_conv_index) * 32'd255 + 32'(w_silu_addr));

    lpr_conv_runtime_engine u_conv (
        .i_clk(i_clk), .i_rstn(i_rstn), .i_start(w_accept),
        .i_input_channels(i_runtime_config[320:305]),
        .i_input_height(i_runtime_config[288:273]),
        .i_input_width(i_runtime_config[272:257]),
        .i_output_channels(i_runtime_config[304:289]),
        .i_kernel_height(i_runtime_config[256:249]),
        .i_kernel_width(i_runtime_config[248:241]),
        .i_stride_height(i_runtime_config[240:233]),
        .i_stride_width(i_runtime_config[232:225]),
        .i_padding_height(i_runtime_config[224:217]),
        .i_padding_width(i_runtime_config[216:209]),
        .i_weight_offset(i_runtime_config[208:177]),
        .i_bias_offset({16'd0, i_runtime_config[176:161]}),
        .i_requant_offset({16'd0, i_runtime_config[160:145]}),
        .i_input_multiplier(i_runtime_config[127:97]),
        .i_input_shift(i_runtime_config[96:89]),
        .i_silu(i_runtime_config[321]),
        .o_busy(w_engine_busy), .o_done(w_engine_done), .o_term_active(w_term_active),
        .o_input_addr(o_input_addr), .i_input_data(i_input_data),
        .o_weight_addr(o_weight_addr), .i_weight_data(i_weight_data),
        .o_bias_addr(o_bias_addr), .o_requant_addr(o_requant_addr),
        .i_bias(i_bias), .i_multiplier(i_multiplier), .i_shift(i_shift),
        .o_silu_addr(w_silu_addr), .i_silu_data(i_silu_data),
        .i_step(i_step), .o_valid(w_valid), .i_ready(i_output_ready), .o_index(w_output_addr),
        .o_accumulator(w_accumulator), .o_conv_code(w_conv_code), .o_code(w_code)
    );
endmodule
`default_nettype wire
