#!/usr/bin/env python3
"""Apply a conservative, board-compatible PCIe/DDR configuration to a build copy."""
import argparse
import json
from pathlib import Path
import xml.etree.ElementTree as ET


def set_ip_parameter(path, name, value):
    tree = ET.parse(path)
    matches = [node for node in tree.iter()
               if node.attrib.get('parameterId') == name]
    if len(matches) != 1:
        raise ValueError(f'{path}: expected one {name}, found {len(matches)}')
    value_nodes = [node for node in matches[0]
                   if node.tag.rsplit('}', 1)[-1] == 'value']
    if len(value_nodes) != 1:
        raise ValueError(f'{path}: expected one value node for {name}')
    old = value_nodes[0].text
    value_nodes[0].text = value
    tree.write(path, encoding='UTF-8', xml_declaration=True)
    return old


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--project', type=Path, required=True)
    parser.add_argument('--audit', type=Path, required=True)
    args = parser.parse_args()
    project = args.project.resolve()
    if 'third_party' in project.parts:
        raise ValueError('Refusing to modify the pinned reference checkout')
    ip_dir = project / 'ip/ep_g3x8_avmm256_integrated'
    changes = []

    hip_ip = ip_dir / 'ep_g3x8_avmm256_integrated_DUT.ip'
    old = set_ip_parameter(hip_ip, 'wrala_hwtcl', '12')
    changes.append({'file': str(hip_ip.relative_to(project)),
                    'parameter': 'wrala_hwtcl', 'from': old, 'to': '12',
                    'meaning': 'Gen1 x8, 128-bit application interface at 125 MHz'})

    # DDR4-1600 is not a legal direct EMIF configuration for the board's
    # 266.667 MHz references. Preserve the complete upstream memory IP instead
    # of assuming a new oscillator or introducing unqualified PLL cascading.

    args.audit.parent.mkdir(parents=True, exist_ok=True)
    # Saving the standalone IP invokes vendor callbacks for derived parameters;
    # then refresh generic component footprints before generating interconnect.
    commands = ['package require -exact qsys 25.1']
    for name in ('DUT', 'emif_ddr4_a', 'emif_ddr4_b'):
        relative = f'ip/ep_g3x8_avmm256_integrated/ep_g3x8_avmm256_integrated_{name}.ip'
        ip_path = f'[file join [pwd] {relative}]'
        commands.append(f'load_system {ip_path}')
        if name == 'DUT':
            commands.append('set_instance_parameter_value DUT wrala_hwtcl 12')
        commands.append(f'save_system {ip_path}')
    commands.append('load_system ep_g3x8_avmm256_integrated.qsys')
    for name in ('DUT', 'emif_ddr4_a', 'emif_ddr4_b'):
        commands.append(f'reload_component_footprint {name}')
    commands.append('save_system ep_g3x8_avmm256_integrated.qsys')
    (project / 'conservative.tcl').write_text('\n'.join(commands) + '\n')
    args.audit.write_text(json.dumps({
        'status': 'CONFIGURED_PENDING_IP_REGENERATION',
        'device': '10AXF40AA',
        'pcie': 'Gen1 x8 with 128-bit 125 MHz application interface',
        'ddr4': 'Original DDR4-2133 IP on both channels with board references unchanged',
        'rejected_alternative': 'DDR4-1600: incompatible direct PLL reference at 266.667 MHz',
        'board_reference_clocks_and_pins_changed': False,
        'changes': changes,
    }, indent=2) + '\n')
    print(json.dumps({'status': 'configured', 'changes': len(changes)}, indent=2))


if __name__ == '__main__':
    main()
