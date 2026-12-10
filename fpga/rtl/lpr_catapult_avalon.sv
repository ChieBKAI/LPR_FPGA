`default_nettype none
// Fixed-model executor, synchronous parameter BRAMs and a single-outstanding
// Avalon master. CSR addresses are 32-bit words; master addresses are bytes.
module lpr_catapult_avalon #(
    parameter bit PR_PARALLEL = 0,
    parameter integer PR_CLOCK_HZ = 10000000,
    parameter bit PR_TENSOR_WINDOW = 0,
    parameter integer PR_ACTIVATIONS = 102400,
    parameter integer PR_WEIGHTS=23160,
    parameter integer PR_BIASES=142,
    parameter integer PR_MERGE=2,
    parameter integer PR_OPS=8,
    parameter integer PR_TENSORS=9
) (
    input wire logic i_clk, i_rstn,
    input wire logic [5:0] i_csr_address,
    input wire logic i_csr_read, i_csr_write,
    input wire logic [31:0] i_csr_writedata,
    input wire logic [3:0] i_csr_byteenable,
    output logic [31:0] o_csr_readdata,
    output wire o_csr_waitrequest,
    output logic [63:0] o_av_address,
    output logic o_av_read, o_av_write,
    output logic [255:0] o_av_writedata,
    output logic [31:0] o_av_byteenable,
    output wire [0:0] o_av_burstcount,
    input wire logic i_av_waitrequest, i_av_readdatavalid,
    input wire logic [255:0] i_av_readdata
);
    localparam [3:0] ST_OBSERVE=0, ST_SETTLE=1, ST_CHECK=2,
        ST_READ=3, ST_READ_WAIT=4, ST_STEP=5, ST_WRITE=6,
        ST_HOST_READ=7, ST_HOST_WAIT=8, ST_HOST_WRITE=9;
    logic [3:0] reg_state;
    logic reg_start, reg_done, reg_error, reg_host_pending, reg_host_write, reg_host_wide;
    logic [31:0] reg_tensor_base, reg_host_addr, reg_host_wdata, reg_host_rdata;
    logic [255:0] reg_host_line;
    logic [63:0] reg_cycles;
    logic [31:0] reg_writes;
    logic [31:0] reg_read_commands, reg_read_responses, reg_input_steps;
    logic [31:0] reg_debug_flags;
    logic [255:0] reg_cache;
    logic [26:0] reg_cache_tag;
    logic reg_cache_valid;
    logic [255:0] reg_second_cache;
    logic [26:0] reg_second_tag;
    logic reg_second_valid;
    logic [26:0] reg_read_tag;
    logic reg_prefetch;
    logic [31:0] reg_weight_address,reg_bias_address,reg_requant_address;
    logic [13:0] reg_silu_address;
    logic [15:0] reg_merge_address;
    wire seq_busy, seq_done, cmd_valid, cmd_ready, backend_busy, op_done;
    wire [7:0] op_id, src0, src1, src2, src3, destination;
    wire [3:0] opcode, src_count;
    wire [5:0] conv_index;
    wire silu;
    wire [383:0] runtime_config;
    wire input_active, output_valid, conv_has_next_input_line;
    wire [31:0] conv_input_end;
    wire [31:0] input_addr, output_addr, weight_addr, bias_addr, requant_addr;
    wire [13:0] silu_addr;
    wire [15:0] merge_addr;
    wire signed [7:0] output_code;
    wire [31:0] tensor_read_addr=reg_tensor_base+input_addr;
    wire [31:0] tensor_write_addr=reg_tensor_base+output_addr;
    wire first_hit=reg_cache_valid && reg_cache_tag==tensor_read_addr[31:5];
    wire second_hit=PR_PARALLEL && reg_second_valid && reg_second_tag==tensor_read_addr[31:5];
    localparam bit PR_STREAM_LOAD = PR_PARALLEL && PR_ACTIVATIONS > 102400;
    logic reg_stream_load;
    logic [26:0] reg_stream_issue, reg_stream_receive, reg_stream_end;
    wire stream_read = PR_STREAM_LOAD && reg_stream_load &&
        reg_stream_issue < reg_stream_end && (reg_stream_issue - reg_stream_receive) < 16;
    wire stream_response = PR_STREAM_LOAD && reg_stream_load && i_av_readdatavalid;
    wire [255:0] input_line=first_hit ? reg_cache : reg_second_cache;
    wire [255:0] shifted_cache=input_line >> {tensor_read_addr[4:0],3'b0};
    wire [255:0] shifted_host= i_av_readdata >> {reg_host_addr[4:0],3'b0};
    wire fast_active=PR_PARALLEL && seq_busy && !reg_host_pending && reg_state==ST_OBSERVE;
    wire fast_write=fast_active && output_valid;
    wire cache_hit=first_hit || second_hit;
    wire [26:0] next_read_tag = tensor_read_addr[31:5] + 27'd1;
    wire prefetch = conv_has_next_input_line && reg_tensor_base[4:0] == 0 && first_hit &&
        !(reg_second_valid && reg_second_tag == next_read_tag);
    wire prefetch_active = reg_prefetch && (reg_state==ST_READ || reg_state==ST_READ_WAIT);
    wire output_ready=(reg_state==ST_WRITE || fast_write) && !i_av_waitrequest;
    // Dispatch may activate a new read between ST_CHECK and ST_STEP. Never
    // let that read consume a cache line belonging to the previous operator.
    wire parameters_ready=reg_weight_address==weight_addr && reg_bias_address==bias_addr &&
        reg_requant_address==requant_addr && reg_silu_address==silu_addr && reg_merge_address==merge_addr;
    wire fast_parameters_ready = opcode == 1 || reg_merge_address == merge_addr;
    wire step=PR_STREAM_LOAD && input_active ? stream_response : PR_PARALLEL ?
        (fast_active || prefetch_active || reg_state==ST_STEP) && !output_valid &&
            fast_parameters_ready && (!input_active || cache_hit) :
        reg_state==ST_STEP && parameters_ready && (!input_active || cache_hit);
    (* ramstyle="M20K" *) logic [7:0] mem_weights [0:PR_WEIGHTS-1];
    (* ramstyle="M20K" *) logic [31:0] mem_bias [0:PR_BIASES-1];
    (* ramstyle="M20K" *) logic [30:0] mem_mult [0:PR_BIASES-1];
    (* ramstyle="M20K" *) logic [7:0] mem_shift [0:PR_BIASES-1];
    (* ramstyle="M20K" *) logic [7:0] mem_silu [0:15299];
    (* ramstyle="M20K" *) logic [7:0] mem_merge [0:PR_MERGE-1];
    logic [7:0] reg_weight, reg_shift, reg_silu, reg_merge;
    logic [31:0] reg_bias;
    logic [30:0] reg_mult;
    initial begin
        $readmemh("weights_int8.mem",mem_weights);
        $readmemh("bias_int32.mem",mem_bias);
        $readmemh("requant_multiplier_q31.mem",mem_mult);
        $readmemh("requant_shift.mem",mem_shift);
        $readmemh("silu_all.mem",mem_silu);
        $readmemh("merge_all.mem",mem_merge);
    end
    // These registers must not be reset: infer initialized synchronous BRAM.
    always_ff @(posedge i_clk) begin
        reg_weight_address<=weight_addr;reg_bias_address<=bias_addr;reg_requant_address<=requant_addr;
        reg_silu_address<=silu_addr;reg_merge_address<=merge_addr;
        reg_weight <= mem_weights[weight_addr[$clog2(PR_WEIGHTS)-1:0]];
        reg_bias <= mem_bias[bias_addr[$clog2(PR_BIASES)-1:0]];
        reg_mult <= mem_mult[requant_addr[$clog2(PR_BIASES)-1:0]];
        reg_shift <= mem_shift[requant_addr[$clog2(PR_BIASES)-1:0]];
        reg_silu <= mem_silu[silu_addr];
        reg_merge <= mem_merge[merge_addr[$clog2(PR_MERGE)-1:0]];
    end
    assign o_csr_waitrequest=1'b0;
    assign o_av_burstcount=1'b1;
    always_comb begin
        o_av_address=64'h200000000+{32'd0,reg_read_tag,5'd0};
        o_av_byteenable=32'hffffffff;
        o_av_writedata=0;
        o_av_read=reg_state==ST_READ || reg_state==ST_HOST_READ || stream_read;
        if (stream_read) o_av_address=64'h200000000+{32'd0,reg_stream_issue,5'd0};
        o_av_write=reg_state==ST_WRITE || reg_state==ST_HOST_WRITE || fast_write;
        if (reg_state==ST_WRITE || fast_write) begin
            o_av_address=64'h200000000+{32'd0,tensor_write_addr[31:5],5'd0};
            o_av_byteenable=32'd1 << tensor_write_addr[4:0];
            o_av_writedata=256'(output_code) << {tensor_write_addr[4:0],3'b0};
        end else if (reg_state==ST_HOST_READ || reg_state==ST_HOST_WAIT || reg_state==ST_HOST_WRITE) begin
            o_av_address=64'h200000000+{32'd0,reg_host_addr[31:5],5'd0};
            o_av_byteenable=reg_host_wide ? 32'hffffffff : 32'hf << reg_host_addr[4:0];
            o_av_writedata=reg_host_wide ? reg_host_line : 256'(reg_host_wdata) << {reg_host_addr[4:0],3'b0};
        end
    end
    always_ff @(posedge i_clk) begin
        if (!i_rstn) begin
            reg_state<=ST_OBSERVE; reg_start<=0; reg_done<=0; reg_error<=0;
            reg_tensor_base<=0; reg_host_addr<=0; reg_host_wdata<=0; reg_host_rdata<=0;
            reg_host_pending<=0; reg_host_write<=0; reg_host_wide<=0; reg_cycles<=0; reg_writes<=0;
            reg_cache<=0; reg_cache_tag<=0; reg_cache_valid<=0;
            reg_second_valid<=0; reg_read_tag<=0; reg_prefetch<=0;
            reg_stream_load<=0; reg_stream_issue<=0; reg_stream_receive<=0; reg_stream_end<=0;
            reg_read_commands<=0; reg_read_responses<=0; reg_input_steps<=0;
            reg_debug_flags<=0;
            o_csr_readdata<=0;
        end else begin
            reg_start<=0;
            if (PR_STREAM_LOAD && !reg_stream_load && input_active && fast_active) begin
                reg_stream_load<=1;
                reg_stream_issue<=tensor_read_addr[31:5];
                reg_stream_receive<=tensor_read_addr[31:5];
                reg_stream_end<=27'((reg_tensor_base+conv_input_end) >> 5);
            end
            if (stream_read && !i_av_waitrequest)
                reg_stream_issue<=reg_stream_issue+1'b1;
            if (stream_response) begin
                reg_stream_receive<=reg_stream_receive+1'b1;
                if (reg_stream_receive+27'd1==reg_stream_end)
                    reg_stream_load<=0;
            end
            if (seq_busy) reg_cycles<=reg_cycles+1'b1;
            if (seq_done) reg_done<=1;
            reg_debug_flags <= {12'd0, opcode, seq_busy, cmd_valid, cmd_ready, backend_busy,
                                op_done, input_active, output_valid, step, cache_hit,
                                o_av_read, i_av_waitrequest, i_av_readdatavalid, reg_state};
            if (seq_busy && o_av_read && !i_av_waitrequest)
                reg_read_commands <= reg_read_commands + 1'b1;
            if (seq_busy && i_av_readdatavalid)
                reg_read_responses <= reg_read_responses + 1'b1;
            if (seq_busy && input_active && step)
                reg_input_steps <= reg_input_steps + 1'b1;
            if (i_csr_read) begin
                case (i_csr_address)
                    0: o_csr_readdata<=32'h4c505234;
                    1: o_csr_readdata<=(PR_PARALLEL ? 32'h00020000 : 32'h00010000) | 32'(PR_TENSOR_WINDOW) |
                        (PR_TENSOR_WINDOW && PR_ACTIVATIONS > 102400 ? 32'd2 : 32'd0);
                    2: o_csr_readdata<={28'd0,reg_error,reg_host_pending,reg_done,seq_busy};
                    3: o_csr_readdata<={24'd0,op_id};
                    4: o_csr_readdata<=reg_cycles[31:0];
                    5: o_csr_readdata<=reg_cycles[63:32];
                    6: o_csr_readdata<=reg_writes;
                    7: o_csr_readdata<=32'(PR_CLOCK_HZ);
                    8: o_csr_readdata<=reg_tensor_base;
                    9: o_csr_readdata<=32'h44424731;
                    10: o_csr_readdata<=reg_debug_flags;
                    11: o_csr_readdata<=tensor_read_addr;
                    12: o_csr_readdata<=reg_read_commands;
                    13: o_csr_readdata<=reg_read_responses;
                    14: o_csr_readdata<=reg_input_steps;
                    15: o_csr_readdata<={src0, destination, runtime_config[383:368]};
                    16: o_csr_readdata<=reg_host_addr;
                    17: o_csr_readdata<=reg_host_wdata;
                    19: o_csr_readdata<={31'd0,reg_host_pending};
                    20: o_csr_readdata<=reg_host_rdata;
                    default: o_csr_readdata <= PR_PARALLEL && i_csr_address[5:3]==3 ?
                        reg_host_line[i_csr_address[2:0]*32 +: 32] : 32'd0;
                endcase
            end
            // Full-word CSR accesses are the published host ABI.
            if (i_csr_write && &i_csr_byteenable) begin
                case (i_csr_address)
                    1: if (i_csr_writedata[0]) begin
                        if (!seq_busy && !reg_host_pending && reg_state==ST_OBSERVE) begin
                            reg_start<=1; reg_done<=0; reg_error<=0;
                            reg_cycles<=0; reg_writes<=0; reg_cache_valid<=0; reg_second_valid<=0;
                        end else reg_error<=1;
                    end
                    8: if (!seq_busy && !reg_host_pending) reg_tensor_base<=i_csr_writedata;
                    16: if (!seq_busy && !reg_host_pending) reg_host_addr<=i_csr_writedata;
                    17: if (!seq_busy && !reg_host_pending) reg_host_wdata<=i_csr_writedata;
                    18: if (i_csr_writedata[2:0]!=0) begin
                        if (!seq_busy && !reg_host_pending && !reg_start &&
                            ((i_csr_writedata[2:0] inside {3'd1,3'd2} && reg_host_addr[1:0]==0) ||
                             (PR_PARALLEL && i_csr_writedata[2:0] inside {3'd3,3'd4} &&
                              reg_host_addr[4:0]==0))) begin
                            reg_host_pending<=1;
                            reg_host_write<=i_csr_writedata[0];
                            reg_host_wide<=i_csr_writedata[2:0]>=3;
                        end else reg_error<=1;
                    end
                    default: if (PR_PARALLEL && i_csr_address[5:3]==3 && !seq_busy && !reg_host_pending)
                        reg_host_line[i_csr_address[2:0]*32 +: 32] <= i_csr_writedata;
                endcase
            end
            case (reg_state)
                ST_OBSERVE: if (reg_host_pending) begin
                    reg_cache_valid<=0; reg_second_valid<=0;
                    reg_state<=reg_host_write ? ST_HOST_WRITE : ST_HOST_READ;
                end else if (seq_busy) begin
                    if (!PR_PARALLEL)
                        reg_state<=ST_SETTLE;
                    else if (output_valid) begin
                        if (output_ready) begin
                            reg_writes<=reg_writes+1'b1;
                            // Writes to another line leave the cached source live.
                            if (reg_cache_tag==tensor_write_addr[31:5])
                                reg_cache_valid<=0;
                            if (reg_second_tag==tensor_write_addr[31:5])
                                reg_second_valid<=0;
                        end
                    end else if (!PR_STREAM_LOAD && input_active && (!cache_hit || prefetch)) begin
                        // Keep serving the cached line while the next DDR read is outstanding.
                        reg_read_tag<=prefetch ? next_read_tag : tensor_read_addr[31:5];
                        reg_prefetch<=prefetch;
                        reg_state<=ST_READ;
                    end
                end
                ST_SETTLE: reg_state<=ST_CHECK;
                ST_CHECK: if (output_valid) reg_state<=ST_WRITE;
                    else if (input_active && (!reg_cache_valid || reg_cache_tag!=tensor_read_addr[31:5])) begin
                        reg_read_tag<=tensor_read_addr[31:5];
                        reg_prefetch<=0;
                        reg_state<=ST_READ;
                    end
                    else reg_state<=ST_STEP;
                ST_READ: if (!i_av_waitrequest) begin
                    if (i_av_readdatavalid) begin
                        reg_second_cache<=reg_cache; reg_second_tag<=reg_cache_tag; reg_second_valid<=reg_cache_valid;
                        reg_cache<=i_av_readdata; reg_cache_tag<=reg_read_tag;
                        reg_cache_valid<=1; reg_state<=ST_STEP;
                    end else reg_state<=ST_READ_WAIT;
                end
                ST_READ_WAIT: if (i_av_readdatavalid) begin
                    reg_second_cache<=reg_cache; reg_second_tag<=reg_cache_tag; reg_second_valid<=reg_cache_valid;
                    reg_cache<=i_av_readdata; reg_cache_tag<=reg_read_tag;
                    reg_cache_valid<=1; reg_state<=ST_STEP;
                end
                ST_STEP: reg_state<=ST_OBSERVE;
                ST_WRITE: if (!i_av_waitrequest) begin
                    reg_writes<=reg_writes+1'b1; reg_cache_valid<=0; reg_state<=ST_OBSERVE;
                end
                ST_HOST_WRITE: if (!i_av_waitrequest) begin
                    reg_host_pending<=0; reg_state<=ST_OBSERVE;
                end
                ST_HOST_READ: if (!i_av_waitrequest) begin
                    if (i_av_readdatavalid) begin
                        reg_host_rdata<=shifted_host[31:0];
                        if (PR_PARALLEL && reg_host_wide) reg_host_line<=i_av_readdata;
                        reg_host_pending<=0; reg_state<=ST_OBSERVE;
                    end else reg_state<=ST_HOST_WAIT;
                end
                ST_HOST_WAIT: if (i_av_readdatavalid) begin
                    reg_host_rdata<=shifted_host[31:0];
                        if (PR_PARALLEL && reg_host_wide) reg_host_line<=i_av_readdata;
                        reg_host_pending<=0; reg_state<=ST_OBSERVE;
                end
                default: reg_state<=ST_OBSERVE;
            endcase
        end
    end
    lpr_yolov5n_op_sequencer #(.PR_OP_COUNT(PR_OPS), .PR_DISPATCH_FROM_CONFIG(1)) u_seq (
        .i_clk(i_clk),.i_rstn(i_rstn),.i_start(reg_start),.o_busy(seq_busy),.o_done(seq_done),
        .o_op_valid(cmd_valid),.i_op_ready(cmd_ready),.o_op_id(op_id),.o_opcode(opcode),
        .o_src_count(src_count),.o_src0(src0),.o_src1(src1),.o_src2(src2),.o_src3(src3),
        .o_destination(destination),.o_conv_index(conv_index),.o_silu(silu),
        .o_runtime_config(runtime_config),.i_op_done(op_done));
    lpr_yolov5n_runtime_backend #(.PR_TENSOR_COUNT(PR_TENSORS), .PR_PARALLEL(PR_PARALLEL),
        .PR_ACTIVATIONS(PR_ACTIVATIONS)) u_backend (
        .i_clk(i_clk),.i_rstn(i_rstn),.i_cmd_valid(cmd_valid),.o_cmd_ready(cmd_ready),
        .i_op_id(op_id),.i_opcode(opcode),.i_src_count(src_count),.i_src0(src0),.i_src1(src1),
        .i_src2(src2),.i_src3(src3),.i_destination(destination),.i_conv_index(conv_index),
        .i_silu(silu),.i_runtime_config(runtime_config),.o_busy(backend_busy),.o_op_done(op_done),
        .o_input_active(input_active),.o_input_tensor(),.o_input_addr(input_addr),
        .o_conv_has_next_input_line(conv_has_next_input_line),.o_conv_input_end(conv_input_end),
        .i_input_data(shifted_cache[7:0]),.i_input_line(PR_STREAM_LOAD ? i_av_readdata : input_line),.o_weight_addr(weight_addr),.i_weight_data(reg_weight),
        .o_bias_addr(bias_addr),.i_bias(reg_bias),.o_requant_addr(requant_addr),
        .i_multiplier(reg_mult),.i_shift(reg_shift),.o_silu_addr(silu_addr),.i_silu_data(reg_silu),
        .o_merge_addr(merge_addr),.i_merge_data(reg_merge),.i_step(step),
        .o_output_valid(output_valid),.i_output_ready(output_ready),.o_output_tensor(),
        .o_output_addr(output_addr),.o_output_code(output_code),.o_output_accumulator(),.o_output_conv_code());
endmodule
`default_nettype wire
