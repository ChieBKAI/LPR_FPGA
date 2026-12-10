`default_nettype none
// Separable 5x5, stride-one maxpool. Each channel is read from DDR once.
// The horizontal pass stores its maxima in a second local RAM. The vertical
// pass emits the same CHW tensor in column order using explicit byte indices.
module lpr_maxpool5_parallel (
    input wire logic i_clk, i_rstn, i_start,
    input wire logic [5:0] i_height, i_width,
    input wire logic [10:0] i_plane,
    input wire logic [31:0] i_elements,
    output logic o_read,
    output logic [31:0] o_read_index,
    input wire logic i_read_valid,
    input wire logic signed [7:0] i_read_data,
    output logic o_valid,
    input wire logic i_ready,
    output logic [31:0] o_index,
    output logic signed [7:0] o_code,
    output logic o_done
);
    typedef enum logic [2:0] {IDLE, LOAD, LINE_START, ISSUE, FILTER, WRITE} state_t;
    state_t reg_state;
    localparam logic signed [7:0] PAD = -8'sd128;

    (* ramstyle = "M20K" *) logic signed [7:0] mem_input [0:1023];
    (* ramstyle = "M20K" *) logic signed [7:0] mem_horizontal [0:1023];
    logic signed [7:0] reg_input, reg_horizontal;
    logic signed [7:0] reg_history [0:3];
    logic signed [7:0] reg_max;
    logic [9:0] reg_load, reg_scan_index, reg_emit_index, reg_line_base;
    logic [5:0] reg_line;
    logic signed [6:0] reg_position;
    logic reg_vertical;
    logic [31:0] reg_channel;

    wire [5:0] w_length = reg_vertical ? i_height : i_width;
    wire [5:0] w_lines = reg_vertical ? i_width : i_height;
    wire [9:0] w_stride = reg_vertical ? {4'd0, i_width} : 10'd1;
    wire w_inside = reg_position >= 0 && reg_position < $signed({1'b0, w_length});
    wire signed [7:0] w_sample = w_inside ? (reg_vertical ? reg_horizontal : reg_input) : PAD;
    wire signed [7:0] w_max01 = reg_history[0] > reg_history[1] ? reg_history[0] : reg_history[1];
    wire signed [7:0] w_max23 = reg_history[2] > reg_history[3] ? reg_history[2] : reg_history[3];
    wire signed [7:0] w_max0123 = w_max01 > w_max23 ? w_max01 : w_max23;
    wire w_write = reg_state == WRITE && (!reg_vertical || i_ready);

    assign o_read = reg_state == LOAD;
    assign o_valid = reg_state == WRITE && reg_vertical;
    assign o_code = reg_max;

    always_ff @(posedge i_clk) begin
        if (o_read && i_read_valid)
            mem_input[reg_load] <= i_read_data;
        reg_input <= mem_input[reg_scan_index];
        if (w_write && !reg_vertical)
            mem_horizontal[reg_emit_index] <= reg_max;
        reg_horizontal <= mem_horizontal[reg_scan_index];
    end

    always_ff @(posedge i_clk) begin
        if (!i_rstn) begin
            reg_state <= IDLE;
            o_done <= 0;
        end else begin
            o_done <= 0;
            case (reg_state)
                IDLE: if (i_start) begin
                    reg_channel <= 0;
                    reg_load <= 0;
                    o_read_index <= 0;
                    reg_state <= LOAD;
                end
                LOAD: if (i_read_valid) begin
                    o_read_index <= o_read_index + 1'b1;
                    if ({1'b0, reg_load} == i_plane - 1'b1) begin
                        reg_line <= 0;
                        reg_line_base <= 0;
                        reg_vertical <= 0;
                        reg_state <= LINE_START;
                    end else begin
                        reg_load <= reg_load + 1'b1;
                    end
                end
                LINE_START: begin
                    reg_scan_index <= reg_line_base;
                    reg_emit_index <= reg_line_base;
                    reg_position <= -7'sd2;
                    for (integer tap = 0; tap < 4; tap++)
                        reg_history[tap] <= PAD;
                    reg_state <= ISSUE;
                end
                ISSUE: reg_state <= FILTER;
                FILTER: begin
                    reg_history[0] <= w_sample;
                    for (integer tap = 1; tap < 4; tap++)
                        reg_history[tap] <= reg_history[tap-1];
                    if (w_inside)
                        reg_scan_index <= reg_scan_index + w_stride;
                    if (reg_position >= 2) begin
                        reg_max <= w_sample > w_max0123 ? w_sample : w_max0123;
                        o_index <= reg_channel + {22'd0, reg_emit_index};
                        reg_state <= WRITE;
                    end else begin
                        reg_position <= reg_position + 1'b1;
                        reg_state <= ISSUE;
                    end
                end
                WRITE: if (w_write) begin
                    if (reg_position != $signed({1'b0, w_length}) + 1'b1) begin
                        reg_position <= reg_position + 1'b1;
                        reg_emit_index <= reg_emit_index + w_stride;
                        reg_state <= ISSUE;
                    end else if (reg_line != w_lines - 1'b1) begin
                        reg_line <= reg_line + 1'b1;
                        reg_line_base <= reg_line_base + (reg_vertical ? 10'd1 : {4'd0, i_width});
                        reg_state <= LINE_START;
                    end else if (!reg_vertical) begin
                        reg_line <= 0;
                        reg_line_base <= 0;
                        reg_vertical <= 1;
                        reg_state <= LINE_START;
                    end else if (o_read_index == i_elements) begin
                        o_done <= 1;
                        reg_state <= IDLE;
                    end else begin
                        reg_channel <= o_read_index;
                        reg_load <= 0;
                        reg_state <= LOAD;
                    end
                end
                default: reg_state <= IDLE;
            endcase
        end
    end
endmodule
`default_nettype wire
