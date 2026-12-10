#!/usr/bin/env python3
"""Prepare a board-level LPR + PCIe + dual-DDR4 project, preserving upstream."""
import argparse
import os
import json
import re
import shutil
from pack_catapult_weights import pack
import subprocess
import sys
from pathlib import Path

ROOT=Path(__file__).resolve().parents[2]


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--out-dir',type=Path,required=True)
    p.add_argument('--threads',type=int,default=os.cpu_count() or 1)
    p.add_argument('--parallel-core', action='store_true')
    p.add_argument('--bundle', type=Path, default=ROOT/'fpga/deploy/int8-p9999-v2')
    args=p.parse_args()
    if args.threads < 1:
        p.error('--threads must be positive')
    bundle = args.bundle.resolve()
    if not (bundle/'runtime_config.json').is_file():
        p.error(f'Invalid Catapult model bundle: {bundle}')
    runtime = json.loads((bundle/'runtime_config.json').read_text())
    rgb = runtime['input']['shape_nchw'][1] == 3
    if rgb and not args.parallel_core:
        p.error('RGB bundles require the parallel core')
    if rgb:
        tensors = json.loads((bundle/'tensor_table.json').read_text())
        operations = json.loads((bundle/'operator_schedule.json').read_text())
        capacity = max(t['ddr_offset_bytes'] + t['bytes'] for t in tensors)
        activation_bytes = max(t['bytes'] for t in tensors[:-1])
        if capacity > 2 * 1024 * 1024 or activation_bytes <= 102400:
            p.error('RGB tensor layout is incompatible with the large BAR4 window')
        for line in (bundle/'op_config.mem').read_text().split():
            config = int(line, 16)
            if ((config >> 372) & 15, (config >> 97) & 0x7fffffff, (config >> 89) & 255) != (1, 1 << 30, 1):
                p.error('Wide preload requires convolution with identity input requantization')
        if any(t['bytes'] % 32 or t['ddr_offset_bytes'] % 32 for t in tensors[:-1]):
            p.error('Wide preload requires 32-byte-aligned input tensors')
        rom_parameters = {
            'PR_ACTIVATIONS': activation_bytes,
            'PR_WEIGHTS': len((bundle/'weights_int8.mem').read_text().split()),
            'PR_BIASES': len((bundle/'bias_int32.mem').read_text().split()),
            'PR_OPS': len(operations),
            'PR_TENSORS': len(tensors),
        }
    out=args.out_dir.resolve()
    subprocess.run([sys.executable,str(ROOT/'scripts/setup/prepare_catapult_v3.py'),
                    '--out-dir',str(out)],check=True,stdout=subprocess.DEVNULL)
    shell=out/'dma_reference'
    component=shell/'components/lpr'
    rtl=component/'rtl'
    rtl.mkdir(parents=True)
    names=['lpr_catapult_avalon','lpr_yolov5n_op_sequencer','lpr_yolov5n_runtime_backend',
           'lpr_yolov5n_conv_runtime_backend','lpr_conv_runtime_engine','lpr_conv_dot_int32']
    clock_hz = 100_000_000 if args.parallel_core else 10_000_000
    if args.parallel_core:
        names.extend(['lpr_conv_parallel', 'lpr_maxpool5_parallel'])
    for name in names:
        text=(ROOT/f'fpga/rtl/{name}.sv').read_text()
        if name == 'lpr_catapult_avalon':
            text = text.replace('PR_TENSOR_WINDOW = 0', 'PR_TENSOR_WINDOW = 1')
            if rgb:
                for parameter, value in rom_parameters.items():
                    text, replaced = re.subn(rf'{parameter}\s*=\s*\d+', f'{parameter} = {value}', text, count=1)
                    if replaced != 1:
                        raise ValueError(f'Missing RTL parameter {parameter}')
        if args.parallel_core and name == 'lpr_catapult_avalon':
            text = text.replace('PR_PARALLEL = 0', 'PR_PARALLEL = 1')
            text = text.replace('PR_CLOCK_HZ = 10000000', f'PR_CLOCK_HZ = {clock_hz}')
        end=text.index('\n);')+len('\n);')
        text=re.sub(r'\binput\s+logic\b','input wire logic',text[:end])+text[end:]
        (rtl/f'{name}.sv').write_text(text)
    for name in ['weights_int8','bias_int32','requant_multiplier_q31','requant_shift',
                 'silu_all','tensor_desc','op_config','op_dispatch']:
        shutil.copy2(bundle/f'{name}.mem',component/f'{name}.mem')
        shutil.copy2(component/f'{name}.mem',shell/f'{name}.mem')
    if args.parallel_core:
        pack(bundle, component)
        for name in ('weights_parallel', 'weights_parallel_base', 'input_requant_parallel'):
            shutil.copy2(component/f'{name}.mem', shell/f'{name}.mem')
    maps=json.loads((bundle/'merge_maps.json').read_text())
    merge=''.join((bundle/item['file']).read_text() for item in maps)
    (component/'merge_all.mem').write_text(merge)
    (shell/'merge_all.mem').write_text(merge)
    for name in ['lpr_catapult_avalon_hw.tcl','integrate.tcl']:
        dest=component/name if name.endswith('_hw.tcl') else shell/name
        shutil.copy2(ROOT/'scripts/setup/catapult_v3'/name,dest)
    if args.parallel_core:
        hw = component/'lpr_catapult_avalon_hw.tcl'
        text = hw.read_text().replace(
            'lpr_conv_dot_int32}', 'lpr_conv_dot_int32 lpr_conv_parallel lpr_maxpool5_parallel}')
        text = text.replace('op_dispatch}', 'op_dispatch weights_parallel weights_parallel_base input_requant_parallel}')
        if rgb:
            text = text.replace('memory maximumPendingReadTransactions 1',
                                'memory maximumPendingReadTransactions 16')
        hw.write_text(text)
        integration = shell/'integrate.tcl'
        text = integration.read_text().replace(
            'EXPLICIT_CLOCK_RATE 10000000', f'EXPLICIT_CLOCK_RATE {clock_hz}')
        if rgb:
            text = text.replace('memorySize 524288', 'memorySize 2097152')
            text = text.replace('baseAddress 0x00100000', 'baseAddress 0x00200000')
        integration.write_text(text)
    top=shell/'Catapult_v3_PCIE1_DDR4.v'
    text=top.read_text().replace("32'h188;;","32'h188;")
    # Publish core clock to synchronize status before feeding the HIP-clock PIO.
    marker='\tep_g3x8_avmm256_integrated u0 ('
    extra='''
wire hip_clock;
reg [1:0] ddr_a_meta, ddr_a_sync, ddr_b_meta, ddr_b_sync;
always @(posedge hip_clock) begin
    ddr_a_meta <= {ddr4_a_status_local_cal_fail,ddr4_a_status_local_cal_success};
    ddr_a_sync <= ddr_a_meta;
    ddr_b_meta <= {ddr4_b_status_local_cal_fail,ddr4_b_status_local_cal_success};
    ddr_b_sync <= ddr_b_meta;
end
// 100 MHz input / 10 = 10 MHz LPR core. The generated-clock constraint
// describes this physical division; PCIe and DDR clocks are untouched.
reg [2:0] reg_lpr_div=0;
reg reg_lpr_clk=0;
always @(posedge clk_u59) begin
    if (!any_rstn_rr) begin reg_lpr_div<=0; reg_lpr_clk<=0; end
    else if (reg_lpr_div==4) begin reg_lpr_div<=0; reg_lpr_clk<=~reg_lpr_clk; end
    else reg_lpr_div<=reg_lpr_div+1'b1;
end
// The reset bridge describes its input's timing; it does not synchronize it.
// Assert while the divided clock is stopped and release on that clock only.
reg [1:0] reg_lpr_reset_sync=0;
always @(posedge reg_lpr_clk or negedge any_rstn_rr) begin
    if (!any_rstn_rr) reg_lpr_reset_sync<=0;
    else reg_lpr_reset_sync<={reg_lpr_reset_sync[0],1'b1};
end
'''
    if args.parallel_core:
        begin = extra.index('// 100 MHz input')
        end = extra.index('reg [1:0] reg_lpr_reset_sync', begin)
        extra = extra[:begin] + 'wire reg_lpr_clk = clk_u59;\n' + extra[end:]
    if marker not in text:
        raise RuntimeError('upstream top-level instance changed')
    text=text.replace(marker,extra+marker+'''
    .hip_clock_clk (hip_clock),
    .lpr_clock_clk (reg_lpr_clk),
    .lpr_reset_reset_n (reg_lpr_reset_sync[1]),''')
    text=text.replace('({ddr4_a_status_local_cal_fail,ddr4_a_status_local_cal_success})','(ddr_a_sync)')
    text=text.replace('({ddr4_b_status_local_cal_fail,ddr4_b_status_local_cal_success})','(ddr_b_sync)')
    # Avoid the preexisting implicit pio_led declaration.
    text=text.replace('wire [3: 0] pio_led;','')
    text=text.replace('reg [31:0] alive_count;','wire [3:0] pio_led;\nreg [31:0] alive_count=0;')
    # The reference LED counter sampled the asynchronous PCIe reset directly.
    text=text.replace("if (pcie1_perstn == 1'b0)", "if (any_rstn_rr == 1'b0)")
    top.write_text(text)
    sdc=shell/'Constraints.sdc'
    sdc.write_text(sdc.read_text()+'''

# Independent board oscillators, including their derived PCIe/DDR clocks.
# Actual transfers cross via Avalon clock-crossing bridges; status bits use
# explicit two-register synchronizers in the board wrapper.
create_generated_clock -name lpr_clk -source [get_ports clk_u59] -divide_by 10 [get_registers reg_lpr_clk]
set_clock_groups -asynchronous \\
    -group [get_clocks -include_generated_clocks clk_u59] \\
    -group [get_clocks -include_generated_clocks clk_pcie1] \\
    -group [get_clocks -include_generated_clocks clk_y3] \\
    -group [get_clocks -include_generated_clocks clk_y4]
# PCIe PERST# is an asynchronous reset input to the HIP and fabric. It is not
# synchronous data; the fabric release path is synchronized in the wrapper.
set_false_path -from [get_ports pcie1_perstn]
# DDR calibration status can originate from the EMIF internal calibration
# oscillator, not a descendant of the board reference clock groups above.
# Cut only the first stage; meta -> sync remains a timed HIP-clock path.
set_false_path -to [get_registers {ddr_a_meta[*] ddr_b_meta[*]}]
# Asynchronous assertion into the LPR reset synchronizer. Its shift chain and
# all downstream reset release paths remain timed in the LPR domain.
set_false_path -from [get_registers any_rstn_rr] -to [get_registers {reg_lpr_reset_sync[*]}]
''')
    if args.parallel_core:
        sdc.write_text(sdc.read_text().replace(
            'create_generated_clock -name lpr_clk -source [get_ports clk_u59] -divide_by 10 [get_registers reg_lpr_clk]\n',
            ''))
    qsf=shell/'Catapult_v3_PCIE1_DDR4.qsf'
    qsf.write_text(qsf.read_text()+f'\nset_global_assignment -name NUM_PARALLEL_PROCESSORS {args.threads}\n'+'''
set_instance_assignment -name GLOBAL_SIGNAL GLOBAL_CLOCK -to reg_lpr_clk
set_instance_assignment -name SYNCHRONIZER_IDENTIFICATION "FORCED IF ASYNCHRONOUS" -to ddr_a_meta[*]
set_instance_assignment -name SYNCHRONIZER_IDENTIFICATION "FORCED IF ASYNCHRONOUS" -to ddr_b_meta[*]
set_instance_assignment -name SYNCHRONIZER_IDENTIFICATION "FORCED IF ASYNCHRONOUS" -to reg_lpr_reset_sync[*]
''')
    if args.parallel_core:
        qsf.write_text(qsf.read_text().replace(
            'set_instance_assignment -name GLOBAL_SIGNAL GLOBAL_CLOCK -to reg_lpr_clk\n', ''))
    manifest=json.loads((out/'preparation.json').read_text())
    manifest.update(scope='Integrated LPR sequencer/backend, BRAM model, Avalon DDR master and host CSR',
                    lpr_clock_hz=clock_hz, parallel_core=args.parallel_core,lpr_csr_bar4_offset='0x00090000',
                    weights_in_bitstream=True,merge_entries=len(maps)*255,compiled=False)
    (out/'preparation.json').write_text(json.dumps(manifest,indent=2)+'\n')
    print(shell)


if __name__=='__main__':
    main()
