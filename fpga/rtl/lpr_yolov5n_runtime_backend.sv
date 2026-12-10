`default_nettype none
// Serialized reference executor for the complete lowered graph. Tensor addresses
// are byte offsets in the exported DDR image. All read data must correspond to
// the currently presented addresses when i_step is high. Output commits use an
// independent ready/valid handshake; done follows the final accepted write.
module lpr_yolov5n_runtime_backend #(
    parameter integer PR_TENSOR_COUNT = 86,
    parameter bit PR_PARALLEL = 0,
    parameter integer PR_ACTIVATIONS = 102400,
    parameter TENSOR_FILE = "tensor_desc.mem"
) (
    input wire logic i_clk, i_rstn,
    input wire logic i_cmd_valid,
    output logic o_cmd_ready,
    input wire logic [7:0] i_op_id,
    input wire logic [3:0] i_opcode, i_src_count,
    input wire logic [7:0] i_src0, i_src1, i_src2, i_src3, i_destination,
    input wire logic [5:0] i_conv_index,
    input wire logic i_silu,
    input wire logic [383:0] i_runtime_config,
    output logic o_busy, o_op_done,
    output logic o_input_active,
    output logic [7:0] o_input_tensor,
    output logic [31:0] o_input_addr,
    output logic o_conv_has_next_input_line,
    output wire logic [31:0] o_conv_input_end,
    input wire logic signed [7:0] i_input_data,
    input wire logic [255:0] i_input_line,
    output logic [31:0] o_weight_addr, o_bias_addr, o_requant_addr,
    input wire logic signed [7:0] i_weight_data,
    input wire logic signed [31:0] i_bias,
    input wire logic [30:0] i_multiplier,
    input wire logic signed [7:0] i_shift,
    output logic [13:0] o_silu_addr,
    input wire logic signed [7:0] i_silu_data,
    output logic [15:0] o_merge_addr,
    input wire logic signed [7:0] i_merge_data,
    input wire logic i_step,
    output logic o_output_valid,
    input wire logic i_output_ready,
    output logic [7:0] o_output_tensor,
    output logic [31:0] o_output_addr,
    output logic signed [7:0] o_output_code,
    output logic signed [31:0] o_output_accumulator,
    output logic signed [7:0] o_output_conv_code
);
    localparam logic [3:0] ST_IDLE=0, ST_CONV_ISSUE=1, ST_CONV_WAIT=2,
        ST_READ=3, ST_MAP=4, ST_READ_RIGHT=5, ST_MAP_RIGHT=6,
        ST_POOL=7, ST_EMIT=8, ST_POOL_COORD=9, ST_POOL_INDEX=10, ST_POOL_ADDR=11,
        ST_POOL5_START=12, ST_POOL5_RUN=13;
    localparam integer PR_DESC_INDEX_WIDTH = (PR_TENSOR_COUNT > 1) ? $clog2(PR_TENSOR_COUNT) : 1;
    logic [127:0] reg_desc [0:PR_TENSOR_COUNT-1];
    logic [3:0] reg_state, reg_opcode;
    logic [383:0] reg_config;
    logic [7:0] reg_sources [0:3];
    logic [31:0] reg_bases [0:3], reg_sizes [0:3];
    logic [7:0] reg_maps [0:3];
    logic [7:0] reg_destination;
    logic [31:0] reg_destination_base, reg_elements, reg_index, reg_local_index;
    logic [1:0] reg_branch;
    logic [15:0] reg_height, reg_width;
    logic [7:0] reg_kernel, reg_kx, reg_ky;
    logic signed [7:0] reg_sample, reg_left, reg_code, reg_max;
    logic signed [31:0] w_y, w_x;
    logic w_inside;
    logic [15:0] reg_pool_x, reg_pool_y;
    logic reg_pool_inside;
    logic [31:0] reg_pool_index, reg_pool_addr;
    logic [31:0] w_local_read;
    logic [15:0] reg_spatial_x, reg_spatial_y;
    logic [31:0] reg_spatial_plane, reg_spatial_channel, reg_spatial_row;
    logic signed [7:0] w_pool_value, w_pool_max;
    logic signed [8:0] w_sum;
    logic w_conv_ready, w_conv_done, w_conv_valid, w_conv_active;
    logic [31:0] w_conv_input_addr, w_conv_output_addr;
    logic signed [7:0] w_conv_code, w_conv_raw;
    logic signed [31:0] w_conv_acc;
    logic w_is_conv;
    logic w_is_pool5, w_pool5_read, w_pool5_valid, w_pool5_done;
    logic [31:0] w_pool5_read_index, w_pool5_index;
    logic signed [7:0] w_pool5_code;
    logic [7:0] w_sources [0:3];
    logic [127:0] w_source_desc [0:3];
    logic [63:0] w_destination_desc;
    logic [31:0] w_destination_shape;
    logic unused_conv_busy;
    logic [7:0] unused_input_tensor, unused_output_tensor;
    logic w_command_matches;

    initial $readmemh(TENSOR_FILE, reg_desc);
    assign w_sources[0]=i_src0;
    assign w_sources[1]=i_src1;
    assign w_sources[2]=i_src2;
    assign w_sources[3]=i_src3;
    for (genvar slot=0; slot<4; slot=slot+1) begin : g_descriptor
        assign w_source_desc[slot] = w_sources[slot] < 8'(PR_TENSOR_COUNT) ?
            reg_desc[w_sources[slot][PR_DESC_INDEX_WIDTH-1:0]] : 128'd0;
    end
    assign w_destination_desc = i_destination < 8'(PR_TENSOR_COUNT) ?
        reg_desc[i_destination[PR_DESC_INDEX_WIDTH-1:0]][127:64] : 64'd0;
    assign w_destination_shape = i_destination < 8'(PR_TENSOR_COUNT) ?
        reg_desc[i_destination[PR_DESC_INDEX_WIDTH-1:0]][47:16] : 32'd0;
    assign w_command_matches = i_runtime_config[383:320+1] ==
        {i_op_id,i_opcode,i_src_count,i_src0,i_src1,i_src2,i_src3,i_destination,i_conv_index,i_silu};
    assign o_cmd_ready = reg_state == ST_IDLE && w_command_matches &&
        i_destination < 8'(PR_TENSOR_COUNT) && i_src0 < 8'(PR_TENSOR_COUNT) &&
        ((i_opcode == 1 && i_src_count == 1) ||
         (i_opcode == 2 && i_src_count == 2 && i_src1 < 8'(PR_TENSOR_COUNT)) ||
         (i_opcode == 3 && i_src_count >= 2 && i_src_count <= 4 &&
          i_src1 < 8'(PR_TENSOR_COUNT) &&
          (i_src_count < 3 || i_src2 < 8'(PR_TENSOR_COUNT)) &&
          (i_src_count < 4 || i_src3 < 8'(PR_TENSOR_COUNT))) ||
         ((i_opcode == 4 || i_opcode == 5) && i_src_count == 1));
    assign w_is_conv = reg_state == ST_CONV_ISSUE || reg_state == ST_CONV_WAIT;
    assign w_is_pool5 = PR_PARALLEL && reg_state == ST_POOL5_RUN;
    assign o_busy = reg_state != ST_IDLE;
    assign o_output_tensor = reg_destination;
    assign o_output_valid = w_is_conv ? w_conv_valid : w_is_pool5 ? w_pool5_valid : reg_state == ST_EMIT;
    assign o_output_addr = reg_destination_base +
        (w_is_conv ? w_conv_output_addr : w_is_pool5 ? w_pool5_index : reg_index);
    assign o_output_code = w_is_conv ? w_conv_code : w_is_pool5 ? w_pool5_code : reg_code;
    assign o_output_accumulator = w_is_conv ? w_conv_acc : 32'sd0;
    assign o_output_conv_code = w_is_conv ? w_conv_raw : o_output_code;
    assign o_input_tensor = w_is_conv ? reg_sources[0] :
        reg_state == ST_READ_RIGHT ? reg_sources[1] : reg_sources[reg_branch];
    // Preload reads in order. Restrict read-ahead to aligned source tensors.
    assign o_conv_has_next_input_line = PR_PARALLEL && w_is_conv && w_conv_active &&
        reg_bases[0][4:0] == 0 && {w_conv_input_addr[31:5] + 27'd1, 5'd0} < reg_sizes[0];
    assign o_conv_input_end = reg_bases[0] + reg_sizes[0];
    assign o_merge_addr = 16'(32'(reg_maps[reg_state == ST_MAP_RIGHT ? 2'd1 : reg_branch]) * 255 +
        32'($signed(reg_sample)) + 127);
    assign w_sum = $signed({reg_left[7],reg_left}) + $signed({i_merge_data[7],i_merge_data});

    always_comb begin
        w_y = 0; w_x = 0; w_inside = 1;
        w_local_read = reg_opcode == 2 ? reg_index : reg_local_index;
        if (reg_opcode == 5) begin
            w_local_read = reg_spatial_channel + reg_spatial_row + {17'd0, reg_spatial_x[15:1]};
        end else if (reg_opcode == 4) begin
            w_y = $signed({16'd0,reg_spatial_y}) + 32'(reg_ky) - 32'(reg_kernel/2);
            w_x = $signed({16'd0,reg_spatial_x}) + 32'(reg_kx) - 32'(reg_kernel/2);
            w_inside = w_y >= 0 && w_y < $signed({16'd0,reg_height}) &&
                       w_x >= 0 && w_x < $signed({16'd0,reg_width});
            if (!PR_PARALLEL)
                w_local_read = w_inside ? reg_spatial_channel +
                    $unsigned(w_y) * 32'(reg_width) + $unsigned(w_x) : 0;
        end
        o_input_addr = w_is_conv ? reg_bases[0] + w_conv_input_addr :
            w_is_pool5 ? reg_bases[0] + w_pool5_read_index :
            reg_state == ST_READ_RIGHT ? reg_bases[1] + reg_index :
            PR_PARALLEL && reg_state == ST_POOL ? reg_pool_addr :
            reg_bases[reg_branch] + w_local_read;
        o_input_active = w_is_conv ? w_conv_active :
            w_is_pool5 ? w_pool5_read :
            reg_state == ST_READ || reg_state == ST_READ_RIGHT ||
            (reg_state == ST_POOL && (PR_PARALLEL ? reg_pool_inside : w_inside));
        w_pool_value = (PR_PARALLEL ? reg_pool_inside : w_inside) ? i_input_data : -8'sd128;
        w_pool_max = w_pool_value > reg_max ? w_pool_value : reg_max;
    end

    always_ff @(posedge i_clk) begin
        if (!i_rstn) begin
            reg_state <= ST_IDLE; reg_opcode <= 0; reg_config <= 0;
            reg_destination <= 0; reg_destination_base <= 0; reg_elements <= 0;
            reg_index <= 0; reg_local_index <= 0; reg_branch <= 0;
            reg_height <= 0; reg_width <= 0; reg_kernel <= 0; reg_kx <= 0; reg_ky <= 0;
            reg_spatial_x <= 0; reg_spatial_y <= 0;
            reg_spatial_plane <= 0; reg_spatial_channel <= 0; reg_spatial_row <= 0;
            reg_pool_x <= 0; reg_pool_y <= 0; reg_pool_inside <= 0;
            reg_pool_index <= 0; reg_pool_addr <= 0;
            reg_sample <= 0; reg_left <= 0; reg_code <= 0; reg_max <= -8'sd128;
            o_op_done <= 0;
            for (integer slot=0; slot<4; slot=slot+1) begin
                reg_sources[slot] <= 0; reg_bases[slot] <= 0;
                reg_sizes[slot] <= 0; reg_maps[slot] <= 0;
            end
        end else begin
            o_op_done <= 0;
            case (reg_state)
                ST_IDLE: if (i_cmd_valid && o_cmd_ready) begin
                    reg_config <= i_runtime_config; reg_opcode <= i_opcode;
                    reg_destination <= i_destination;
                    reg_destination_base <= w_destination_desc[63:32];
                    reg_elements <= w_destination_desc[31:0];
                    reg_height <= w_source_desc[0][47:32];
                    reg_width <= w_source_desc[0][31:16];
                    reg_spatial_x <= 0; reg_spatial_y <= 0;
                    reg_spatial_channel <= 0; reg_spatial_row <= 0;
                    reg_spatial_plane <= 32'(w_source_desc[0][47:32]) * 32'(w_source_desc[0][31:16]);
                    reg_kernel <= i_runtime_config[136:129];
                    reg_index <= 0; reg_local_index <= 0; reg_branch <= 0;
                    reg_kx <= 0; reg_ky <= 0; reg_max <= -8'sd128;
                    for (integer slot=0; slot<4; slot=slot+1) begin
                        reg_sources[slot] <= w_sources[slot];
                        reg_bases[slot] <= w_source_desc[slot][127:96];
                        reg_sizes[slot] <= w_source_desc[slot][95:64];
                        reg_maps[slot] <= i_runtime_config[81-slot*8 +: 8];
                    end
                    reg_state <= i_opcode == 1 ? ST_CONV_ISSUE :
                        i_opcode == 4 ? (PR_PARALLEL ? ST_POOL_COORD : ST_POOL) : ST_READ;
                    if (PR_PARALLEL && i_opcode == 4 && i_runtime_config[136:129] == 5 &&
                        w_source_desc[0][47:32] != 0 && w_source_desc[0][31:16] != 0 &&
                        w_source_desc[0][47:32] <= 32 && w_source_desc[0][31:16] <= 32)
                        reg_state <= ST_POOL5_START;
                end
                ST_CONV_ISSUE: if (w_conv_ready) reg_state <= ST_CONV_WAIT;
                ST_CONV_WAIT: if (w_conv_done) begin reg_state <= ST_IDLE; o_op_done <= 1; end
                ST_POOL5_START: reg_state <= ST_POOL5_RUN;
                ST_POOL5_RUN: if (w_pool5_done) begin reg_state <= ST_IDLE; o_op_done <= 1; end
                ST_READ: if (i_step) begin
                    reg_sample <= i_input_data;
                    if (reg_opcode == 5) begin reg_code <= i_input_data; reg_state <= ST_EMIT; end
                    else reg_state <= ST_MAP;
                end
                ST_MAP: if (i_step) begin
                    if (reg_opcode == 2) begin reg_left <= i_merge_data; reg_state <= ST_READ_RIGHT; end
                    else begin reg_code <= i_merge_data; reg_state <= ST_EMIT; end
                end
                ST_READ_RIGHT: if (i_step) begin reg_sample <= i_input_data; reg_state <= ST_MAP_RIGHT; end
                ST_MAP_RIGHT: if (i_step) begin
                    reg_code <= w_sum > 127 ? 8'sd127 : w_sum < -127 ? -8'sd127 : w_sum[7:0];
                    reg_state <= ST_EMIT;
                end
                ST_POOL_COORD: begin
                    reg_pool_x <= w_x[15:0];
                    reg_pool_y <= w_y[15:0];
                    reg_pool_inside <= w_inside;
                    reg_state <= ST_POOL_INDEX;
                end
                ST_POOL_INDEX: begin
                    reg_pool_index <= 32'(reg_pool_y) * 32'(reg_width) + {16'd0, reg_pool_x};
                    reg_state <= ST_POOL_ADDR;
                end
                ST_POOL_ADDR: begin
                    reg_pool_addr <= reg_bases[0] + reg_spatial_channel + reg_pool_index;
                    reg_state <= ST_POOL;
                end
                ST_POOL: if (i_step) begin
                    if (PR_PARALLEL)
                        reg_state <= ST_POOL_COORD;
                    reg_max <= w_pool_max;
                    if (reg_kx == reg_kernel-1'b1) begin
                        reg_kx <= 0;
                        if (reg_ky == reg_kernel-1'b1) begin
                            reg_ky <= 0; reg_max <= -8'sd128;
                            reg_code <= w_pool_max; reg_state <= ST_EMIT;
                        end else reg_ky <= reg_ky+1'b1;
                    end else reg_kx <= reg_kx+1'b1;
                end
                ST_EMIT: if (i_output_ready) begin
                    if (reg_index == reg_elements-1'b1) begin reg_state <= ST_IDLE; o_op_done <= 1; end
                    else begin
                        reg_index <= reg_index+1'b1;
                        if (reg_opcode == 3 && reg_local_index == reg_sizes[reg_branch]-1'b1) begin
                            reg_local_index <= 0; reg_branch <= reg_branch+1'b1;
                        end else reg_local_index <= reg_local_index+1'b1;
                        if (reg_opcode == 4 || reg_opcode == 5) begin
                            if (reg_spatial_x == (reg_opcode == 5 ? (reg_width << 1) : reg_width)-1'b1) begin
                                reg_spatial_x <= 0;
                                if (reg_spatial_y == (reg_opcode == 5 ? (reg_height << 1) : reg_height)-1'b1) begin
                                    reg_spatial_y <= 0;
                                    reg_spatial_row <= 0;
                                    reg_spatial_channel <= reg_spatial_channel + reg_spatial_plane;
                                end else begin
                                    reg_spatial_y <= reg_spatial_y + 1'b1;
                                    if (reg_opcode == 5 && reg_spatial_y[0])
                                        reg_spatial_row <= reg_spatial_row + {16'd0,reg_width};
                                end
                            end else reg_spatial_x <= reg_spatial_x + 1'b1;
                        end
                        reg_state <= reg_opcode == 4 ?
                            (PR_PARALLEL ? ST_POOL_COORD : ST_POOL) : ST_READ;
                    end
                end
                default: reg_state <= ST_IDLE;
            endcase
        end
    end

    if (PR_PARALLEL) begin : g_parallel
        logic [31:0] reg_shape;

        always_ff @(posedge i_clk)
            if (i_cmd_valid && o_cmd_ready)
                reg_shape <= w_destination_shape;

        assign w_conv_ready = 1'b1;
        assign o_weight_addr = 32'd0;
        lpr_maxpool5_parallel u_pool5 (
            .i_clk(i_clk), .i_rstn(i_rstn), .i_start(reg_state == ST_POOL5_START),
            .i_height(reg_height[5:0]), .i_width(reg_width[5:0]),
            .i_plane(reg_spatial_plane[10:0]), .i_elements(reg_elements),
            .o_read(w_pool5_read), .o_read_index(w_pool5_read_index),
            .i_read_valid(i_step), .i_read_data(i_input_data),
            .o_valid(w_pool5_valid), .i_ready(i_output_ready && w_is_pool5),
            .o_index(w_pool5_index), .o_code(w_pool5_code), .o_done(w_pool5_done)
        );
        lpr_conv_parallel #(.PR_ACTIVATIONS(PR_ACTIVATIONS)) u_conv (
            .i_clk(i_clk), .i_rstn(i_rstn), .i_start(reg_state == ST_CONV_ISSUE),
            .i_config(reg_config), .i_input_size(reg_sizes[0]),
            .i_output_height(reg_shape[31:16]), .i_output_width(reg_shape[15:0]),
            .o_read(w_conv_active), .o_read_addr(w_conv_input_addr),
            .i_read_valid(i_step), .i_read_data(i_input_data), .i_read_line(i_input_line),
            .o_bias_addr(o_bias_addr), .o_requant_addr(o_requant_addr),
            .i_bias(i_bias), .i_multiplier(i_multiplier), .i_shift(i_shift),
            .o_silu_addr(o_silu_addr), .i_silu_data(i_silu_data),
            .o_valid(w_conv_valid), .i_ready(i_output_ready && w_is_conv),
            .o_index(w_conv_output_addr), .o_code(w_conv_code), .o_raw(w_conv_raw),
            .o_accumulator(w_conv_acc), .o_done(w_conv_done)
        );
    end else begin : g_serial
        assign w_pool5_read = 1'b0;
        assign w_pool5_valid = 1'b0;
        assign w_pool5_done = 1'b0;
        assign w_pool5_read_index = 32'd0;
        assign w_pool5_index = 32'd0;
        assign w_pool5_code = 8'sd0;
        lpr_yolov5n_conv_runtime_backend u_conv (
            .i_clk(i_clk), .i_rstn(i_rstn), .i_cmd_valid(reg_state == ST_CONV_ISSUE),
            .o_cmd_ready(w_conv_ready), .i_op_id(reg_config[383:376]),
            .i_opcode(reg_config[375:372]), .i_src_count(reg_config[371:368]),
            .i_src0(reg_config[367:360]), .i_destination(reg_config[335:328]),
            .i_conv_index(reg_config[327:322]), .i_silu(reg_config[321]),
            .i_runtime_config(reg_config), .o_busy(unused_conv_busy), .o_op_done(w_conv_done),
            .o_input_tensor(unused_input_tensor), .o_input_active(w_conv_active), .o_input_addr(w_conv_input_addr),
            .i_input_data(i_input_data), .o_weight_addr(o_weight_addr), .i_weight_data(i_weight_data),
            .o_bias_addr(o_bias_addr), .i_bias(i_bias), .o_requant_addr(o_requant_addr),
            .i_multiplier(i_multiplier), .i_shift(i_shift), .o_silu_addr(o_silu_addr),
            .i_silu_data(i_silu_data), .i_step(i_step), .o_output_valid(w_conv_valid),
            .i_output_ready(i_output_ready && w_is_conv), .o_output_tensor(unused_output_tensor),
            .o_output_addr(w_conv_output_addr), .o_output_accumulator(w_conv_acc),
            .o_output_conv_code(w_conv_raw), .o_output_code(w_conv_code)
        );
    end
endmodule
`default_nettype wire
