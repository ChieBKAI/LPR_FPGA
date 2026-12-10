`default_nettype none
// Serial convolution arithmetic lane; contract v0. Host supplies gathered terms.
// i_start initializes bias; valid terms follow on later cycles; i_last ends dot.
// Q31 ratio = i_multiplier * 2**i_shift / 2**31, shift restricted to [-31,30].
// Output pulses one cycle after the last term. No output backpressure.
module lpr_conv_dot_int32 (
    input logic i_clk,
    input logic i_rstn,
    input logic i_start,
    input logic signed [31:0] i_bias,
    input logic [30:0] i_multiplier,
    input logic signed [7:0] i_shift,
    input logic i_valid,
    input logic i_last,
    input logic signed [7:0] i_activation,
    input logic signed [7:0] i_weight,
    output logic o_valid,
    output logic signed [31:0] o_accumulator,
    output logic signed [7:0] o_code
);
    logic signed [31:0] reg_acc;
    logic [30:0] reg_multiplier;
    logic signed [7:0] reg_shift;
    logic reg_pending;
    logic signed [15:0] w_product;
    logic signed [63:0] w_scaled;
    logic [63:0] w_magnitude, w_quotient, w_remainder, w_denominator;
    logic [63:0] w_rounded;
    logic w_increment;
    logic signed [7:0] w_code;
    assign w_product = i_activation * i_weight;
    assign w_scaled = 64'($signed(reg_acc)) * $signed({1'b0, reg_multiplier});
    always_comb begin
        w_magnitude = w_scaled[63] ? $unsigned(-w_scaled) : $unsigned(w_scaled);
        w_denominator = 64'd1 << (32'sd31 - 32'($signed(reg_shift)));
        w_quotient = w_magnitude >> (32'sd31 - 32'($signed(reg_shift)));
        w_remainder = w_magnitude & (w_denominator - 64'd1);
        w_increment = (w_remainder > (w_denominator >> 1)) ||
                      ((w_remainder == (w_denominator >> 1)) && w_quotient[0]);
        w_rounded = w_quotient + {63'd0, w_increment};
        if (w_rounded > 64'd127)
            w_code = w_scaled[63] ? -8'sd127 : 8'sd127;
        else
            w_code = w_scaled[63] ? -$signed(w_rounded[7:0]) : $signed(w_rounded[7:0]);
    end
    always_ff @(posedge i_clk) begin
        if (!i_rstn) begin
            reg_acc <= '0;
            reg_multiplier <= '0;
            reg_shift <= '0;
            reg_pending <= 1'b0;
            o_valid <= 1'b0;
            o_accumulator <= '0;
            o_code <= '0;
        end else begin
            o_valid <= reg_pending;
            reg_pending <= 1'b0;
            if (reg_pending) begin
                o_accumulator <= reg_acc;
                o_code <= w_code;
            end
            if (i_start) begin
                reg_acc <= i_bias;
                reg_multiplier <= i_multiplier;
                reg_shift <= i_shift;
            end else if (i_valid) begin
                reg_acc <= reg_acc + {{16{w_product[15]}}, w_product};
                reg_pending <= i_last;
            end
        end
    end
endmodule
`default_nettype wire
