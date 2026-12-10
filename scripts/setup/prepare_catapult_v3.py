#!/usr/bin/env python3
"""Prepare Catapult reference-shell and standalone LPR Quartus projects."""
import argparse
import hashlib
import json
import re
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def apply_board_overlay(shell, config):
    """Complete reset and oscillator constraints using the board reference."""
    overlay = config['board_overlay']
    reference = ROOT/overlay['evidence_qsf']
    assignments = overlay['assignments']
    for assignment in assignments:
        if assignment not in reference.read_text().splitlines():
            raise RuntimeError(f'board pin evidence changed: {assignment}')
    qsf = shell/f'{config["reference_project"]}.qsf'
    text = qsf.read_text()
    if any(re.search(r'-to\s+pcie1_perstn\s*$', line) for line in text.splitlines()):
        raise RuntimeError('upstream now constrains PCIe reset; review overlay before applying')
    if re.search(r'-name IO_STANDARD .* -to clk_u59\b', text):
        raise RuntimeError('upstream now constrains oscillator I/O; review overlay before applying')
    qsf.write_text(text + '\n# Local board overlay: PCIe reset and oscillator (board reference PCIe1 QSF)\n'
                   + '\n'.join(assignments) + '\n')
    return overlay


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out-dir', type=Path, default=ROOT/'fpga/boards/catapult_v3/build')
    args = parser.parse_args()
    config = json.loads((ROOT/'config/catapult_v3_pcie_ddr4.json').read_text())
    for entry in config['sources']:
        checkout = ROOT/entry['path']
        actual = subprocess.check_output(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], text=True).strip()
        if actual != entry['commit']:
            parser.error('reference checkout differs from pinned target config; review config before preparing')
        if subprocess.check_output(['git', '-C', str(checkout), 'status', '--porcelain'], text=True).strip():
            parser.error('reference checkout has local changes; preserve them and review before preparing')
    source = ROOT/config['sources'][1]['path']
    commit = config['sources'][1]['commit']
    output = args.out_dir.resolve()
    if output.exists():
        parser.error('output directory exists; use a fresh --out-dir to preserve existing build artifacts')
    shell = output/'dma_reference'
    backend = output/'lpr_backend'
    shutil.copytree(source/'quartus', shell, ignore=shutil.ignore_patterns('output_files'))
    overlay = apply_board_overlay(shell, config)
    backend.mkdir(parents=True)
    sources = ['lpr_conv_dot_int32.sv', 'lpr_conv_runtime_engine.sv',
               'lpr_yolov5n_conv_runtime_backend.sv', 'lpr_yolov5n_runtime_backend.sv']
    hashes = {}
    for name in sources:
        original = ROOT/'fpga/rtl'/name
        # Like Vivado, Quartus requires an explicit input net kind under
        # default_nettype none. Stage equivalent declarations only; preserve
        # the canonical simulation RTL and all executable expressions.
        text = original.read_text()
        ports_end = text.index('\n);') + len('\n);')
        ports = re.sub(r'\binput\s+logic\b', 'input wire logic', text[:ports_end])
        (backend/name).write_text(ports + text[ports_end:])
        hashes[name] = hashlib.sha256(original.read_bytes()).hexdigest()
    shutil.copy2(ROOT/'fpga/deploy/int8-p9999-v2/tensor_desc.mem', backend/'tensor_desc.mem')
    (backend/'lpr_backend.qpf').write_text('QUARTUS_VERSION = "25.1"\nPROJECT_REVISION = "lpr_backend"\n')
    (backend/'lpr_backend.qsf').write_text('\n'.join([
        'set_global_assignment -name FAMILY "Arria 10"',
        f'set_global_assignment -name DEVICE {config["reference_device"]}',
        'set_global_assignment -name TOP_LEVEL_ENTITY lpr_yolov5n_runtime_backend',
        'set_global_assignment -name PROJECT_OUTPUT_DIRECTORY output_files',
        'set_global_assignment -name NUM_PARALLEL_PROCESSORS 4',
        'set_global_assignment -name SDC_FILE backend.sdc',
        *[f'set_global_assignment -name SYSTEMVERILOG_FILE {name}' for name in sources],
        # Core-only project: exclude physical I/O fitting from backend measurements.
        'set_instance_assignment -name VIRTUAL_PIN ON -to *',
        '']))
    (backend/'backend.sdc').write_text(
        '# Backend-only target constraint; not a PCIe/DDR clock-domain constraint.\n'
        'create_clock -name backend_clk -period 6.667 [get_ports i_clk]\n')
    record = {'status': 'PREPARED', 'reference_commit': commit,
              'device': config['reference_device'], 'dma_reference': str(shell),
              'lpr_backend': str(backend), 'rtl_sha256': hashes,
              'scope': 'separate upstream DMA shell and standalone backend; no LPR-to-DDR integration',
              'staging': 'explicit input wire declarations for Quartus; expressions unchanged',
              'board_overlay': overlay,
              'compiled': False, 'board_programmed': False}
    (output/'preparation.json').write_text(json.dumps(record, indent=2)+'\n')
    print(json.dumps(record, indent=2))


if __name__ == '__main__':
    main()
