`default_nettype none
// DDR allocation and shape table emitted with the integer graph bundle.
module lpr_tensor_descriptor_rom #(
    parameter integer PR_TENSOR_COUNT = 86,
    parameter INIT_FILE = "tensor_desc.mem"
) (
    input logic i_clk,
    input logic [7:0] i_tensor_id,
    output logic o_valid,
    output logic [31:0] o_ddr_offset_bytes,
    output logic [31:0] o_tensor_bytes,
    output logic [15:0] o_channels,
    output logic [15:0] o_height,
    output logic [15:0] o_width,
    output logic [15:0] o_scale_id
);
    localparam integer PR_INDEX_WIDTH = $clog2(PR_TENSOR_COUNT);
    logic [127:0] reg_desc [0:PR_TENSOR_COUNT-1];
    logic [PR_INDEX_WIDTH-1:0] w_rom_index;

    initial $readmemh(INIT_FILE, reg_desc);

    assign w_rom_index = i_tensor_id[PR_INDEX_WIDTH-1:0];
    always_ff @(posedge i_clk) begin
        o_valid <= i_tensor_id < 8'(PR_TENSOR_COUNT);
        if (i_tensor_id < 8'(PR_TENSOR_COUNT)) begin
            o_ddr_offset_bytes <= reg_desc[w_rom_index][127:96];
            o_tensor_bytes <= reg_desc[w_rom_index][95:64];
            o_channels <= reg_desc[w_rom_index][63:48];
            o_height <= reg_desc[w_rom_index][47:32];
            o_width <= reg_desc[w_rom_index][31:16];
            o_scale_id <= reg_desc[w_rom_index][15:0];
        end else begin
            o_ddr_offset_bytes <= '0;
            o_tensor_bytes <= '0;
            o_channels <= '0;
            o_height <= '0;
            o_width <= '0;
            o_scale_id <= '0;
        end
    end
endmodule
`default_nettype wire
