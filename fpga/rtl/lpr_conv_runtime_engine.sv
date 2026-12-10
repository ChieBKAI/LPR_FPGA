`default_nettype none
// Runtime-geometry INT8 convolution lane with external tensor and parameter memories.
module lpr_conv_runtime_engine (
    input logic i_clk,
    input logic i_rstn,
    input logic i_start,
    input logic [15:0] i_input_channels,
    input logic [15:0] i_input_height,
    input logic [15:0] i_input_width,
    input logic [15:0] i_output_channels,
    input logic [7:0] i_kernel_height,
    input logic [7:0] i_kernel_width,
    input logic [7:0] i_stride_height,
    input logic [7:0] i_stride_width,
    input logic [7:0] i_padding_height,
    input logic [7:0] i_padding_width,
    input logic [31:0] i_weight_offset,
    input logic [31:0] i_bias_offset,
    input logic [31:0] i_requant_offset,
    input logic [30:0] i_input_multiplier,
    input logic signed [7:0] i_input_shift,
    input logic i_silu,
    output logic o_busy,
    output logic o_done,
    output logic o_term_active,
    output logic [31:0] o_input_addr,
    input logic signed [7:0] i_input_data,
    output logic [31:0] o_weight_addr,
    input logic signed [7:0] i_weight_data,
    output logic [31:0] o_bias_addr,
    output logic [31:0] o_requant_addr,
    input logic signed [31:0] i_bias,
    input logic [30:0] i_multiplier,
    input logic signed [7:0] i_shift,
    output logic [7:0] o_silu_addr,
    input logic signed [7:0] i_silu_data,
    input logic i_step,
    output logic o_valid,
    input logic i_ready,
    output logic [31:0] o_index,
    output logic signed [31:0] o_accumulator,
    output logic signed [7:0] o_conv_code,
    output logic signed [7:0] o_code
);
    localparam logic [2:0] ST_IDLE = 3'd0;
    localparam logic [2:0] ST_MAC = 3'd1;
    localparam logic [2:0] ST_RESULT = 3'd2;
    localparam logic [2:0] ST_LUT_READ = 3'd3;
    localparam logic [2:0] ST_LUT_CAPTURE = 3'd4;
    localparam logic [2:0] ST_EMIT = 3'd5;
    localparam logic [2:0] ST_DOT_START = 3'd6;

    logic [2:0] reg_state;
    logic [15:0] reg_input_channels, reg_input_height, reg_input_width;
    logic [15:0] reg_output_channels, reg_output_height, reg_output_width;
    logic [7:0] reg_kernel_height, reg_kernel_width, reg_stride_height, reg_stride_width;
    logic [7:0] reg_padding_height, reg_padding_width;
    logic [31:0] reg_weight_offset, reg_bias_offset, reg_requant_offset;
    logic [30:0] reg_input_multiplier;
    logic signed [7:0] reg_input_shift;
    logic reg_silu;
    logic [15:0] reg_oc, reg_y, reg_x, reg_ic, reg_ky, reg_kx;
    logic signed [31:0] w_y, w_x;
    logic w_inside, w_last;
    logic signed [7:0] w_scaled_input, reg_conv_code;
    logic signed [31:0] w_dot_accumulator;
    logic signed [7:0] w_dot_code;
    logic w_dot_valid;

    function automatic logic signed [7:0] f_requantize(
        input logic signed [7:0] code,
        input logic [30:0] multiplier,
        input logic signed [7:0] shift
    );
        logic signed [63:0] scaled;
        logic [63:0] magnitude, denominator, quotient, remainder, rounded;
        logic increment;
        integer exponent;
        begin
            scaled = $signed(code) * $signed({1'b0, multiplier});
            exponent = 32'sd31 - 32'($signed(shift));
            magnitude = scaled[63] ? $unsigned(-scaled) : $unsigned(scaled);
            denominator = 64'd1 << exponent;
            quotient = magnitude >> exponent;
            remainder = magnitude & (denominator - 64'd1);
            increment = (remainder > (denominator >> 1)) ||
                        ((remainder == (denominator >> 1)) && quotient[0]);
            rounded = quotient + {63'd0, increment};
            if (rounded > 64'd127)
                f_requantize = scaled[63] ? -8'sd127 : 8'sd127;
            else if (scaled[63])
                f_requantize = -$signed(rounded[7:0]);
            else
                f_requantize = $signed(rounded[7:0]);
        end
    endfunction

    always_comb begin
        w_y = 32'(reg_y) * 32'(reg_stride_height) - 32'(reg_padding_height) + 32'(reg_ky);
        w_x = 32'(reg_x) * 32'(reg_stride_width) - 32'(reg_padding_width) + 32'(reg_kx);
        w_inside = w_y >= 0 && w_y < 32'($signed({1'b0, reg_input_height})) &&
                   w_x >= 0 && w_x < 32'($signed({1'b0, reg_input_width}));
        o_input_addr = w_inside ?
            32'(reg_ic) * 32'(reg_input_height) * 32'(reg_input_width) +
            32'($unsigned(w_y)) * 32'(reg_input_width) + 32'($unsigned(w_x)) : 32'd0;
        o_weight_addr = reg_weight_offset +
            (((32'(reg_oc) * 32'(reg_input_channels) + 32'(reg_ic)) *
              32'(reg_kernel_height) + 32'(reg_ky)) * 32'(reg_kernel_width)) + 32'(reg_kx);
        o_bias_addr = reg_bias_offset + 32'(reg_oc);
        o_requant_addr = reg_requant_offset + 32'(reg_oc);
        w_last = reg_ic == reg_input_channels - 1'b1 &&
                 reg_ky == 16'(reg_kernel_height - 1'b1) && reg_kx == 16'(reg_kernel_width - 1'b1);
        w_scaled_input = w_inside ? f_requantize(i_input_data, reg_input_multiplier, reg_input_shift) : 8'sd0;
        o_silu_addr = 8'(32'($signed(reg_conv_code)) + 32'sd127);
        o_busy = reg_state != ST_IDLE;
        o_term_active = reg_state == ST_MAC;
        o_valid = reg_state == ST_EMIT;
    end

    always_ff @(posedge i_clk) begin
        if (!i_rstn) begin
            reg_state <= ST_IDLE;
            reg_input_channels <= '0; reg_input_height <= '0; reg_input_width <= '0;
            reg_output_channels <= '0; reg_output_height <= '0; reg_output_width <= '0;
            reg_kernel_height <= '0; reg_kernel_width <= '0;
            reg_stride_height <= '0; reg_stride_width <= '0;
            reg_padding_height <= '0; reg_padding_width <= '0;
            reg_weight_offset <= '0; reg_bias_offset <= '0; reg_requant_offset <= '0;
            reg_input_multiplier <= '0; reg_input_shift <= '0; reg_silu <= 1'b0;
            reg_oc <= '0; reg_y <= '0; reg_x <= '0;
            reg_ic <= '0; reg_ky <= '0; reg_kx <= '0;
            reg_conv_code <= '0;
            o_done <= 1'b0; o_index <= '0; o_accumulator <= '0;
            o_conv_code <= '0; o_code <= '0;
        end else begin
            o_done <= 1'b0;
            case (reg_state)
                ST_IDLE: if (i_start && i_input_channels != 0 && i_input_height != 0 &&
                             i_input_width != 0 && i_output_channels != 0 &&
                             i_kernel_height != 0 && i_kernel_width != 0 &&
                             i_stride_height != 0 && i_stride_width != 0) begin
                    reg_input_channels <= i_input_channels;
                    reg_input_height <= i_input_height;
                    reg_input_width <= i_input_width;
                    reg_output_channels <= i_output_channels;
                    reg_output_height <= 16'((32'(i_input_height) + 2*32'(i_padding_height) -
                        32'(i_kernel_height)) / 32'(i_stride_height) + 1);
                    reg_output_width <= 16'((32'(i_input_width) + 2*32'(i_padding_width) -
                        32'(i_kernel_width)) / 32'(i_stride_width) + 1);
                    reg_kernel_height <= i_kernel_height; reg_kernel_width <= i_kernel_width;
                    reg_stride_height <= i_stride_height; reg_stride_width <= i_stride_width;
                    reg_padding_height <= i_padding_height; reg_padding_width <= i_padding_width;
                    reg_weight_offset <= i_weight_offset; reg_bias_offset <= i_bias_offset;
                    reg_requant_offset <= i_requant_offset;
                    reg_input_multiplier <= i_input_multiplier; reg_input_shift <= i_input_shift;
                    reg_silu <= i_silu;
                    reg_oc <= '0; reg_y <= '0; reg_x <= '0;
                    reg_ic <= '0; reg_ky <= '0; reg_kx <= '0; o_index <= '0;
                    reg_state <= ST_DOT_START;
                end
                ST_DOT_START: if (i_step) reg_state <= ST_MAC;
                ST_MAC: if (i_step) begin
                    if (w_last) reg_state <= ST_RESULT;
                    else if (reg_kx == 16'(reg_kernel_width - 1'b1)) begin
                        reg_kx <= '0;
                        if (reg_ky == 16'(reg_kernel_height - 1'b1)) begin
                            reg_ky <= '0; reg_ic <= reg_ic + 1'b1;
                        end else reg_ky <= reg_ky + 1'b1;
                    end else reg_kx <= reg_kx + 1'b1;
                end
                ST_RESULT: if (w_dot_valid) begin
                    o_accumulator <= w_dot_accumulator;
                    o_conv_code <= w_dot_code;
                    reg_conv_code <= w_dot_code;
                    reg_state <= reg_silu ? ST_LUT_READ : ST_EMIT;
                    if (!reg_silu) o_code <= w_dot_code;
                end
                ST_LUT_READ: reg_state <= ST_LUT_CAPTURE;
                ST_LUT_CAPTURE: if (i_step) begin
                    o_code <= i_silu_data;
                    reg_state <= ST_EMIT;
                end
                ST_EMIT: if (i_ready) begin
                    if (reg_oc == reg_output_channels - 1'b1 &&
                        reg_y == reg_output_height - 1'b1 && reg_x == reg_output_width - 1'b1) begin
                        reg_state <= ST_IDLE;
                        o_done <= 1'b1;
                    end else begin
                        reg_ic <= '0; reg_ky <= '0; reg_kx <= '0;
                        if (reg_x == reg_output_width - 1'b1) begin
                            reg_x <= '0;
                            if (reg_y == reg_output_height - 1'b1) begin
                                reg_y <= '0; reg_oc <= reg_oc + 1'b1;
                            end else reg_y <= reg_y + 1'b1;
                        end else reg_x <= reg_x + 1'b1;
                        o_index <= o_index + 1'b1;
                        reg_state <= ST_DOT_START;
                    end
                end
                default: reg_state <= ST_IDLE;
            endcase
        end
    end

    lpr_conv_dot_int32 u_dot (
        .i_clk(i_clk), .i_rstn(i_rstn), .i_start(reg_state == ST_DOT_START && i_step),
        .i_bias(i_bias), .i_multiplier(i_multiplier), .i_shift(i_shift),
        .i_valid(o_term_active && i_step), .i_last(w_last),
        .i_activation(w_scaled_input), .i_weight(w_inside ? i_weight_data : 8'sd0),
        .o_valid(w_dot_valid), .o_accumulator(w_dot_accumulator), .o_code(w_dot_code)
    );
endmodule
`default_nettype wire
