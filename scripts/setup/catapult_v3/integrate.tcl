package require -exact qsys 25.1
load_system ep_g3x8_avmm256_integrated.qsys
add_instance lpr lpr_catapult_avalon 1.0
add_instance lpr_clock altera_clock_bridge
set_instance_parameter_value lpr_clock EXPLICIT_CLOCK_RATE 10000000
add_interface lpr_clock clock sink
set_interface_property lpr_clock EXPORT_OF lpr_clock.in_clk
add_connection lpr_clock.out_clk lpr.clock
add_instance lpr_reset altera_reset_bridge
set_instance_parameter_value lpr_reset ACTIVE_LOW_RESET 1
set_instance_parameter_value lpr_reset SYNCHRONOUS_EDGES deassert
add_connection lpr_clock.out_clk lpr_reset.clk
add_interface lpr_reset reset sink
set_interface_property lpr_reset EXPORT_OF lpr_reset.in_reset
add_connection lpr_reset.out_reset lpr.reset
add_connection DUT.rxm_bar4 lpr.csr
set_connection_parameter_value DUT.rxm_bar4/lpr.csr baseAddress 0x00090000
set_connection_parameter_value DUT.rxm_bar4/lpr.csr clockCrossingAdapter HANDSHAKE
add_instance lpr_tensor_ram altera_avalon_onchip_memory2
set_instance_parameter_value lpr_tensor_ram dataWidth 256
set_instance_parameter_value lpr_tensor_ram memorySize 524288
set_instance_parameter_value lpr_tensor_ram dualPort true
set_instance_parameter_value lpr_tensor_ram singleClockOperation false
set_instance_parameter_value lpr_tensor_ram initMemContent false
add_connection DUT.coreclkout_hip lpr_tensor_ram.clk1
add_connection DUT.app_nreset_status lpr_tensor_ram.reset1
add_connection lpr_clock.out_clk lpr_tensor_ram.clk2
add_connection lpr_reset.out_reset lpr_tensor_ram.reset2
add_connection DUT.rxm_bar4 lpr_tensor_ram.s1
set_connection_parameter_value DUT.rxm_bar4/lpr_tensor_ram.s1 baseAddress 0x00100000
add_connection lpr.memory lpr_tensor_ram.s2
set_connection_parameter_value lpr.memory/lpr_tensor_ram.s2 baseAddress 0x200000000
add_instance hip_export altera_clock_bridge
add_connection DUT.coreclkout_hip hip_export.in_clk
add_interface hip_clock clock source
set_interface_property hip_clock EXPORT_OF hip_export.out_clk
# The upstream DMA-to-DDR interconnect has a 9-level path at 250 MHz.
# Insert protocol-preserving Avalon pipelines, including command/response
# arbitration; preserve every address mapping and all clock frequencies.
set_domain_assignment {$system} qsys_mm.enableAllPipelines TRUE
set_domain_assignment {$system} qsys_mm.maxAdditionalLatency 4
foreach connection [get_connections] {
    if {[string match {DUT.dma_*/*} $connection] ||
        [string match {DUT.*_dcm_master/*} $connection] ||
        [string match {DUT.rxm_bar4/*} $connection] ||
        [string match {lpr.memory/*} $connection]} {
        set_connection_parameter_value $connection qsys_mm.enableAllPipelines TRUE
        set_connection_parameter_value $connection qsys_mm.maxAdditionalLatency 4
    }
}
# The DIMM bridges already pipeline commands and responses. An additional
# interconnect pipeline fans EMIF waitrequest out to wide command registers.
foreach channel {a b} {
    set connection pipe_stage_ddr4${channel}_dimm.m0/emif_ddr4_${channel}.ctrl_amm_0
    set_connection_parameter_value $connection qsys_mm.enableAllPipelines FALSE
    set_connection_parameter_value $connection qsys_mm.maxAdditionalLatency 0
}
save_system ep_g3x8_avmm256_integrated.qsys
