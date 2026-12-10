`default_nettype none
// Each packed weight is shared by two adjacent output pixels. Two activation
// reads feed independent sets of 128 accumulators.
module lpr_conv_parallel #(
    parameter integer PR_ACTIVATIONS = 102400,
    parameter integer PR_WEIGHT_WORDS = 1280
) (
    input wire logic i_clk, i_rstn, i_start,
    input wire logic [383:0] i_config,
    input wire logic [31:0] i_input_size,
    input wire logic [15:0] i_output_height, i_output_width,
    output logic o_read,
    output logic [31:0] o_read_addr,
    input wire logic i_read_valid,
    input wire logic signed [7:0] i_read_data,
    input wire logic [255:0] i_read_line,
    output logic [31:0] o_bias_addr, o_requant_addr,
    input wire logic signed [31:0] i_bias,
    input wire logic [30:0] i_multiplier,
    input wire logic signed [7:0] i_shift,
    output logic [13:0] o_silu_addr,
    input wire logic signed [7:0] i_silu_data,
    output logic o_valid,
    input wire logic i_ready,
    output logic [31:0] o_index,
    output logic signed [7:0] o_code, o_raw,
    output logic signed [31:0] o_accumulator,
    output logic o_done
);
    typedef enum logic [3:0] {
        IDLE, PRELOAD, WINDOW, MAC, DRAIN, EMIT
    } state_t;
    state_t reg_state;

    (* ramstyle = "M20K" *) logic [1023:0] mem_weights [0:PR_WEIGHT_WORDS-1];
    logic [15:0] mem_weight_base [0:63];
    initial begin
        $readmemh("weights_parallel.mem", mem_weights);
        $readmemh("weights_parallel_base.mem", mem_weight_base);
    end

    logic [31:0] reg_input_size;
    logic [20:0] reg_load, reg_input_plane, reg_output_plane, reg_pixel;
    logic [15:0] reg_ci, reg_co, reg_h, reg_w, reg_oh, reg_ow;
    logic [7:0] reg_kh, reg_kw, reg_sh, reg_sw, reg_ph, reg_pw;
    logic [15:0] reg_y, reg_x, reg_ic, reg_group;
    logic [7:0] reg_ky, reg_kx;
    logic [15:0] reg_weight_group, reg_weight;
    logic [20:0] reg_channel_base;
    logic signed [20:0] reg_row_base;
    logic signed [10:0] reg_y_base, reg_x_base, reg_iy, reg_ix, reg_ix_second;
    logic [15:0] reg_bias_offset, reg_requant_offset;
    logic [13:0] reg_silu_base;
    logic reg_silu;
    logic [6:0] reg_lane;
    logic [31:0] reg_group_output;
    logic [2:0] reg_drain;

    logic reg_addr_valid, reg_data_valid, reg_product_valid;
    logic reg_addr_inside, reg_data_inside, reg_addr_inside_second, reg_data_inside_second;
    logic [20:0] reg_read_index, reg_read_index_second;
    logic [15:0] reg_weight_index;
    logic signed [7:0] reg_activation, reg_activation_second;
    logic [1023:0] reg_weights;
    logic signed [15:0] reg_product [0:127];
    logic signed [31:0] reg_acc [0:127];
    logic signed [15:0] reg_product_second [0:127];
    logic signed [31:0] reg_acc_second [0:127];
    logic reg_pair, reg_emit_second;
    logic [6:0] reg_quant_lane;
    logic reg_quant_complete;
    logic [7:0] reg_quantized_count;
    logic [5:0] reg_quant_valid;
    logic [6:0] reg_quant_index [0:5];
    logic signed [7:0] reg_codes [0:127], reg_raws [0:127];
    logic signed [31:0] reg_sums [0:127];
    logic signed [31:0] reg_sum, reg_biased;
    logic signed [7:0] reg_raw, reg_raw_delay;
    logic [5:0] reg_exponent_scale;
    logic [30:0] reg_multiplier;
    logic [5:0] reg_exponent_delay;
    logic signed [63:0] reg_scaled;
    logic [63:0] reg_magnitude;
    logic [5:0] reg_exponent;
    logic reg_negative;

    wire [15:0] w_channel = reg_group + {9'd0, reg_lane};
    wire w_last_lane = reg_lane == 127 || w_channel == reg_co - 1'b1;
    wire w_last_term = reg_ic == reg_ci-1'b1 && reg_ky == reg_kh-1'b1 && reg_kx == reg_kw-1'b1;
    wire [1:0] w_pixel_step = reg_pair ? 2'd2 : 2'd1;
    wire [63:0] w_quotient = reg_magnitude >> reg_exponent;
    wire [63:0] w_half = 64'd1 << (reg_exponent - 1'b1);
    wire [63:0] w_remainder = reg_magnitude & ((w_half << 1) - 1'b1);
    wire w_round_up = w_remainder > w_half || (w_remainder == w_half && w_quotient[0]);
    wire [7:0] w_clamped = w_quotient >= 127 ? 8'd127 : {1'b0, w_quotient[6:0]} + {7'd0, w_round_up};

    assign o_read = reg_state == PRELOAD;
    assign o_read_addr = {11'd0, reg_load};
    wire [15:0] w_quant_channel = reg_group + {9'd0,reg_quant_lane};
    wire w_last_quant = reg_quant_lane == 127 || w_quant_channel == reg_co-1'b1;
    wire w_quant_issue = reg_state == EMIT && !reg_quant_complete;
    assign o_bias_addr = {16'd0, reg_bias_offset} + {16'd0, w_quant_channel};
    assign o_requant_addr = {16'd0, reg_requant_offset} + {16'd0, w_quant_channel};
    assign o_silu_addr = reg_silu_base + 14'(32'($signed(reg_raw)) + 127);
    assign o_valid = reg_state == EMIT && {1'b0, reg_lane} < reg_quantized_count;
    assign o_code = reg_codes[reg_lane];
    assign o_raw = reg_raws[reg_lane];
    assign o_accumulator = reg_sums[reg_lane];

    // During preload the existing fixed-point input mapping is applied once
    // per source byte, using an exact per-layer ROM generated with the weights.
    (* ramstyle = "M20K" *) logic signed [7:0] mem_input_map [0:16383];
    logic [5:0] reg_conv;
    logic reg_load_pending;
    logic [20:0] reg_load_index;
    logic signed [7:0] reg_mapped;
    initial $readmemh("input_requant_parallel.mem", mem_input_map);

    // RGB tensors use aligned, identity-requantized input lines. Other
    // bundles retain their per-byte input remapping ROM.
    localparam bit PR_WIDE_PRELOAD = PR_ACTIVATIONS > 102400;
    localparam integer PR_ACT_ADDR = $clog2(PR_ACTIVATIONS);
    if (PR_WIDE_PRELOAD) begin : g_wide_activation
        (* ramstyle = "M20K, no_rw_check" *) logic [255:0] mem_activation [0:(PR_ACTIVATIONS+31)/32-1];
        logic [255:0] activation_line, activation_line_second;
        logic [4:0] activation_lane, activation_lane_second;
        wire load_line = i_read_valid && o_read;
        // Share the write and first read on port A. Neither read result is
        // consumed during preload, so the mixed-port write result is don't care.
        wire [PR_ACT_ADDR-6:0] address_a = load_line ?
            reg_load[PR_ACT_ADDR-1:5] : reg_read_index[PR_ACT_ADDR-1:5];

        always_ff @(posedge i_clk) begin
            if (load_line)
                mem_activation[address_a] <= i_read_line;
            activation_line <= mem_activation[address_a];
            activation_lane <= reg_read_index[4:0];
        end

        always_ff @(posedge i_clk) begin
            activation_line_second <= mem_activation[reg_read_index_second[PR_ACT_ADDR-1:5]];
            activation_lane_second <= reg_read_index_second[4:0];
        end
        assign reg_activation = activation_line[8*activation_lane +: 8];
        assign reg_activation_second = activation_line_second[8*activation_lane_second +: 8];
    end else begin : g_byte_activation
        (* ramstyle = "M20K" *) logic signed [7:0] mem_activation [0:PR_ACTIVATIONS-1];
        always_ff @(posedge i_clk) begin
            if (i_read_valid && o_read)
                reg_mapped <= mem_input_map[{reg_conv, i_read_data[7:0]}];
            if (reg_load_pending)
                mem_activation[reg_load_index[PR_ACT_ADDR-1:0]] <= reg_mapped;
            else
                reg_activation <= mem_activation[reg_read_index[PR_ACT_ADDR-1:0]];
            reg_activation_second <= mem_activation[reg_read_index_second[PR_ACT_ADDR-1:0]];
        end
    end
    always_ff @(posedge i_clk) begin
        reg_weights <= mem_weights[$clog2(PR_WEIGHT_WORDS)'(reg_weight_index)];
    end

    always_ff @(posedge i_clk) begin
        if (!i_rstn) begin
            reg_state <= IDLE;
            reg_addr_valid <= 0;
            reg_data_valid <= 0;
            reg_product_valid <= 0;
            reg_load_pending <= 0;
            reg_quant_valid <= 0;
            o_done <= 0;
        end else begin
            o_done <= 0;
            reg_load_pending <= i_read_valid && o_read;
            if (i_read_valid && o_read)
                reg_load_index <= reg_load;
            reg_addr_valid <= reg_state == MAC;
            reg_data_valid <= reg_addr_valid;
            reg_product_valid <= reg_data_valid;
            reg_data_inside <= reg_addr_inside;
            reg_data_inside_second <= reg_addr_inside_second;
            reg_quant_valid <= {reg_quant_valid[4:0],w_quant_issue};
            reg_quant_index[0] <= reg_quant_lane;
            for (integer stage = 1; stage < 6; stage++)
                reg_quant_index[stage] <= reg_quant_index[stage-1];

            // Parameters are returned one cycle after the channel address.
            if (w_quant_issue)
                reg_sum <= reg_emit_second ? reg_acc_second[reg_quant_lane] : reg_acc[reg_quant_lane];
            if (w_quant_issue) begin
                if (w_last_quant)
                    reg_quant_complete <= 1;
                else
                    reg_quant_lane <= reg_quant_lane + 1'b1;
            end
            if (reg_quant_valid[0]) begin
                reg_biased <= reg_sum + i_bias;
                reg_sums[reg_quant_index[0]] <= reg_sum + i_bias;
                reg_exponent_scale <= 6'(31 - $signed(i_shift));
            end
            // Bias and multiplier share the same synchronous parameter read.
            if (reg_quant_valid[0])
                reg_multiplier <= i_multiplier;
            if (reg_quant_valid[1]) begin
                reg_scaled <= 64'($signed(reg_biased)) * $signed({1'b0,reg_multiplier});
                reg_exponent_delay <= reg_exponent_scale;
            end
            if (reg_quant_valid[2]) begin
                reg_negative <= reg_scaled[63];
                reg_magnitude <= reg_scaled[63] ? $unsigned(-reg_scaled) : $unsigned(reg_scaled);
                reg_exponent <= reg_exponent_delay;
            end
            if (reg_quant_valid[3])
                reg_raw <= reg_negative ? -$signed(w_clamped) : $signed(w_clamped);
            if (reg_quant_valid[4])
                reg_raw_delay <= reg_raw;
            if (reg_quant_valid[5]) begin
                reg_codes[reg_quant_index[5]] <= reg_silu ? i_silu_data : reg_raw_delay;
                reg_raws[reg_quant_index[5]] <= reg_raw_delay;
                reg_quantized_count <= reg_quantized_count + 1'b1;
            end

            for (integer lane = 0; lane < 128; lane++) begin
                if (reg_data_valid) begin
                    reg_product[lane] <= $signed(reg_data_inside ? reg_activation : 8'sd0)
                        * $signed(reg_weights[lane*8 +: 8]);
                    reg_product_second[lane] <= $signed(reg_data_inside_second ? reg_activation_second : 8'sd0)
                        * $signed(reg_weights[lane*8 +: 8]);
                end
                if (reg_state == WINDOW) begin
                    reg_acc[lane] <= 0;
                    reg_acc_second[lane] <= 0;
                end else if (reg_product_valid) begin
                    reg_acc[lane] <= reg_acc[lane] + {{16{reg_product[lane][15]}}, reg_product[lane]};
                    reg_acc_second[lane] <= reg_acc_second[lane] +
                        {{16{reg_product_second[lane][15]}}, reg_product_second[lane]};
                end
            end

            case (reg_state)
                IDLE: if (i_start) begin
                    reg_ci <= i_config[320:305];
                    reg_co <= i_config[304:289];
                    reg_h <= i_config[288:273];
                    reg_w <= i_config[272:257];
                    reg_kh <= i_config[256:249];
                    reg_kw <= i_config[248:241];
                    reg_sh <= i_config[240:233];
                    reg_sw <= i_config[232:225];
                    reg_ph <= i_config[224:217];
                    reg_pw <= i_config[216:209];
                    reg_oh <= i_output_height;
                    reg_ow <= i_output_width;
                    reg_input_plane <= 21'(i_config[288:273]) * 21'(i_config[272:257]);
                    reg_output_plane <= 21'(i_output_height) * 21'(i_output_width);
                    reg_input_size <= i_input_size;
                    reg_bias_offset <= i_config[176:161];
                    reg_requant_offset <= i_config[160:145];
                    reg_silu <= i_config[321];
                    reg_conv <= i_config[327:322];
                    reg_silu_base <= {i_config[327:322], 8'd0} - {8'd0, i_config[327:322]};
                    reg_weight_group <= mem_weight_base[i_config[327:322]];
                    reg_group <= 0;
                    reg_group_output <= 0;
                    reg_pixel <= 0;
                    reg_x <= 0;
                    reg_y <= 0;
                    reg_y_base <= -$signed({3'd0, i_config[224:217]});
                    reg_x_base <= -$signed({3'd0, i_config[216:209]});
                    reg_load <= 0;
                    reg_state <= PRELOAD;
                end
                PRELOAD: if (i_read_valid) begin
                    if ({11'd0, reg_load} + (PR_WIDE_PRELOAD ? 32'd32 : 32'd1) >= reg_input_size)
                        reg_state <= WINDOW;
                    else
                        reg_load <= reg_load + (PR_WIDE_PRELOAD ? 21'd32 : 21'd1);
                end
                WINDOW: begin
                    reg_ic <= 0;
                    reg_ky <= 0;
                    reg_kx <= 0;
                    reg_channel_base <= 0;
                    reg_row_base <= 21'($signed(reg_y_base)) * $signed({5'd0, reg_w});
                    reg_iy <= reg_y_base;
                    reg_ix <= reg_x_base;
                    reg_ix_second <= reg_x_base + $signed({3'd0, reg_sw});
                    reg_pair <= reg_x != reg_ow-1'b1;
                    reg_emit_second <= 0;
                    reg_weight <= reg_weight_group;
                    reg_lane <= 0;
                    o_index <= reg_group_output + {11'd0, reg_pixel};
                    reg_state <= MAC;
                end
                MAC: begin
                    reg_addr_inside <= reg_iy >= 0 && reg_ix >= 0 &&
                        16'($unsigned(reg_iy)) < reg_h && 16'($unsigned(reg_ix)) < reg_w;
                    reg_addr_inside_second <= reg_iy >= 0 && reg_ix_second >= 0 &&
                        16'($unsigned(reg_iy)) < reg_h && 16'($unsigned(reg_ix_second)) < reg_w;
                    reg_read_index <= reg_channel_base + $unsigned(reg_row_base) + 21'($signed(reg_ix));
                    reg_read_index_second <= reg_channel_base + $unsigned(reg_row_base) +
                        21'($signed(reg_ix_second));
                    reg_weight_index <= reg_weight;
                    reg_weight <= reg_weight + 1'b1;
                    reg_ix <= reg_ix + 1'b1;
                    reg_ix_second <= reg_ix_second + 1'b1;
                    reg_kx <= reg_kx + 1'b1;
                    if (w_last_term) begin
                        reg_drain <= 0;
                        reg_state <= DRAIN;
                    end else if (reg_kx == reg_kw-1'b1) begin
                        reg_kx <= 0;
                        reg_ix <= reg_x_base;
                        reg_ix_second <= reg_x_base + $signed({3'd0, reg_sw});
                        reg_ky <= reg_ky + 1'b1;
                        reg_iy <= reg_iy + 1'b1;
                        reg_row_base <= reg_row_base + $signed({5'd0, reg_w});
                        if (reg_ky == reg_kh-1'b1) begin
                            reg_ky <= 0;
                            reg_iy <= reg_y_base;
                            reg_row_base <= 21'($signed(reg_y_base)) * $signed({5'd0, reg_w});
                            reg_ic <= reg_ic + 1'b1;
                            reg_channel_base <= reg_channel_base + reg_input_plane;
                        end
                    end
                end
                DRAIN: begin
                    reg_drain <= reg_drain + 1'b1;
                    if (reg_drain == 2) begin
                        reg_quant_lane <= 0;
                        reg_quant_complete <= 0;
                        reg_quantized_count <= 0;
                        reg_state <= EMIT;
                    end
                end
                EMIT: if (o_valid && i_ready) begin
                    if (!w_last_lane) begin
                        reg_lane <= reg_lane + 1'b1;
                        o_index <= o_index + {11'd0, reg_output_plane};
                    end else if (reg_pair && !reg_emit_second) begin
                        reg_emit_second <= 1;
                        reg_quant_lane <= 0;
                        reg_quant_complete <= 0;
                        reg_quantized_count <= 0;
                        reg_lane <= 0;
                        o_index <= reg_group_output + {11'd0, reg_pixel} + 1'b1;
                    end else if (reg_x + {14'd0, w_pixel_step} < reg_ow) begin
                        reg_x <= reg_x + {14'd0, w_pixel_step};
                        reg_x_base <= reg_x_base + $signed({2'd0, reg_sw, 1'b0});
                        reg_pixel <= reg_pixel + {18'd0, w_pixel_step};
                        reg_state <= WINDOW;
                    end else if (reg_y != reg_oh-1'b1) begin
                        reg_x <= 0;
                        reg_x_base <= -$signed({3'd0, reg_pw});
                        reg_y <= reg_y + 1'b1;
                        reg_y_base <= reg_y_base + $signed({3'd0, reg_sh});
                        reg_pixel <= reg_pixel + {18'd0, w_pixel_step};
                        reg_state <= WINDOW;
                    end else if (w_channel != reg_co-1'b1) begin
                        reg_group <= reg_group + 16'd128;
                        reg_group_output <= o_index + {11'd0, reg_output_plane} -
                            {11'd0, reg_pixel} - {31'd0, reg_emit_second};
                        reg_weight_group <= reg_weight;
                        reg_pixel <= 0;
                        reg_x <= 0;
                        reg_y <= 0;
                        reg_x_base <= -$signed({3'd0, reg_pw});
                        reg_y_base <= -$signed({3'd0, reg_ph});
                        reg_state <= WINDOW;
                    end else begin
                        o_done <= 1;
                        reg_state <= IDLE;
                    end
                end
                default: reg_state <= IDLE;
            endcase
        end
    end
endmodule
`default_nettype wire
