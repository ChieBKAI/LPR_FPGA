package require -exact qsys 25.1
set_module_property NAME lpr_catapult_avalon
set_module_property VERSION 1.0
set_module_property GROUP LPR
set_module_property DISPLAY_NAME "LPR fixed best.pt runtime"
set_module_property INSTANTIATE_IN_SYSTEM_MODULE true
add_fileset synth QUARTUS_SYNTH ""
set_fileset_property synth TOP_LEVEL lpr_catapult_avalon
foreach name {lpr_catapult_avalon lpr_yolov5n_op_sequencer lpr_yolov5n_runtime_backend lpr_yolov5n_conv_runtime_backend lpr_conv_runtime_engine lpr_conv_dot_int32} {
    add_fileset_file ${name}.sv SYSTEM_VERILOG PATH rtl/${name}.sv
}
foreach name {weights_int8 bias_int32 requant_multiplier_q31 requant_shift silu_all merge_all tensor_desc op_config op_dispatch} {
    add_fileset_file ${name}.mem OTHER PATH ${name}.mem
}
add_interface clock clock sink
add_interface_port clock i_clk clk Input 1
add_interface reset reset sink
set_interface_property reset associatedClock clock
set_interface_property reset synchronousEdges DEASSERT
add_interface_port reset i_rstn reset_n Input 1
add_interface csr avalon slave
set_interface_property csr associatedClock clock
set_interface_property csr associatedReset reset
set_interface_property csr addressUnits WORDS
set_interface_property csr readLatency 1
set_interface_property csr maximumPendingReadTransactions 0
set_interface_property csr timingUnits Cycles
add_interface_port csr i_csr_address address Input 6
add_interface_port csr i_csr_read read Input 1
add_interface_port csr i_csr_write write Input 1
add_interface_port csr i_csr_byteenable byteenable Input 4
add_interface_port csr i_csr_writedata writedata Input 32
add_interface_port csr o_csr_readdata readdata Output 32
add_interface_port csr o_csr_waitrequest waitrequest Output 1
add_interface memory avalon master
set_interface_property memory associatedClock clock
set_interface_property memory associatedReset reset
set_interface_property memory addressUnits SYMBOLS
set_interface_property memory maximumPendingReadTransactions 1
set_interface_property memory burstOnBurstBoundariesOnly false
set_interface_property memory doStreamReads false
set_interface_property memory doStreamWrites false
add_interface_port memory o_av_address address Output 64
add_interface_port memory o_av_read read Output 1
add_interface_port memory o_av_write write Output 1
add_interface_port memory o_av_byteenable byteenable Output 32
add_interface_port memory o_av_writedata writedata Output 256
add_interface_port memory o_av_burstcount burstcount Output 1
add_interface_port memory i_av_waitrequest waitrequest Input 1
add_interface_port memory i_av_readdata readdata Input 256
add_interface_port memory i_av_readdatavalid readdatavalid Input 1
