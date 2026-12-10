#!/usr/bin/env python3
"""Correct legacy EMIF report metadata for the nonstandard 10AXF40AA OPN.

Run after Platform Designer generation, before STA. This changes reporting
metadata only, never RTL, pin assignments, SDC constraints or timing tables.
The legacy Arria 10 generator parses OPN characters 12:13, yielding an empty
grade for this short custom OPN; its reporter then incorrectly defaults to E1.
"""
import argparse
import hashlib
import json
from pathlib import Path
import xml.etree.ElementTree as ET


def ip_parameter(root, name):
    for element in root.iter():
        if element.attrib.get('parameterId') == name:
            for child in element:
                if child.tag.rsplit('}', 1)[-1] == 'value':
                    return child.text
    raise ValueError(f'Missing IP parameter: {name}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--project', type=Path, required=True)
    parser.add_argument('--audit', type=Path, required=True)
    args = parser.parse_args()
    project = args.project.resolve()
    if 'third_party' in project.parts:
        raise ValueError('Only generated build copies may be modified')
    changes = []
    for channel in ('a', 'b'):
        name = f'ep_g3x8_avmm256_integrated_emif_ddr4_{channel}'
        ip = project / 'ip/ep_g3x8_avmm256_integrated' / f'{name}.ip'
        root = ET.parse(ip).getroot()
        assert ip_parameter(root, 'SYS_INFO_DEVICE') == '10AXF40AA'
        assert ip_parameter(root, 'SYS_INFO_DEVICE_SPEEDGRADE') == '2'
        assert ip_parameter(root, 'SYS_INFO_DEVICE_TEMPERATURE_GRADE') == 'EXTENDED'
        directory = ip.with_suffix('') / 'altera_emif_arch_nf_191/synth'
        generated_scripts = [
            (path, 'set var(PHY_TARGET_SPEEDGRADE)                                   ""',
             'set var(PHY_TARGET_SPEEDGRADE)                                   "E2"')
            for path in directory.glob('*_ip_parameters.tcl')
        ]
        generated_scripts += [
            (path, 'set curr_speedgrade [string range $curr_part 12 13]',
             'load_package device\nset curr_speedgrade [get_part_info -speed_grade $curr_part]')
            for path in directory.glob('*_report_timing.tcl')
        ]
        generated_scripts += [
            (path, 'if {$curr_speedgrade != $effective_target_speedgrade} {',
             'if {$curr_speedgrade != [string trimleft $effective_target_speedgrade EIC]} {')
            for path in directory.glob('*_report_timing.tcl')
        ]
        for path, old, new in generated_scripts:
            text = path.read_text()
            if new in text:
                continue
            if text.count(old) != 1:
                raise ValueError(f'Unexpected generated script format: {path}')
            before = hashlib.sha256(text.encode()).hexdigest()
            backup = path.with_suffix(path.suffix + '.original')
            if not backup.exists():
                backup.write_text(text)
            updated = text.replace(old, new)
            path.write_text(updated)
            changes.append({'file': str(path.relative_to(project)), 'before_sha256': before,
                            'after_sha256': hashlib.sha256(updated.encode()).hexdigest(),
                            'old': old, 'new': new})
    args.audit.parent.mkdir(parents=True, exist_ok=True)
    args.audit.write_text(json.dumps({'device': '10AXF40AA', 'ip_source_grade': 'E2',
                                     'changes': changes}, indent=2) + '\n')
    print(f'Corrected {len(changes)} generated report statements')


if __name__ == '__main__':
    main()
