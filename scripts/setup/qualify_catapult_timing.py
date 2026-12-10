#!/usr/bin/env python3
"""Fail closed unless the board build passes multicorner and DDR timing."""
import argparse
import csv
import json
import re
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--project', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    stem = args.project / 'output_files/Catapult_v3_PCIE1_DDR4'
    summary = stem.with_suffix('.sta.summary').read_text()
    report = stem.with_suffix('.sta.rpt').read_text()
    failures = []
    slacks = [float(value) for value in re.findall(r'^Slack\s*:\s*([-\d.]+)', summary, re.M)]
    if not slacks or min(slacks) < 0:
        failures.append('Missing or negative multicorner timing slack')
    for panel in ['Timing Closure', 'Double Data Rate (DDR) Summary', 'Unconstrained Paths']:
        if not re.search(r';\s*' + re.escape(panel) + r'\s*;\s*Pass\s*;', report):
            failures.append(f'{panel} is not Pass')
    ddr = []
    candidates = list(args.project.glob('*emif_ddr4_*_summary.csv'))
    files = []
    for channel in ('a', 'b'):
        channel_files = [path for path in candidates
                         if f'_emif_ddr4_{channel}_' in path.name]
        if not channel_files:
            failures.append(f'Missing DDR channel {channel.upper()} report')
        else:
            files.append(max(channel_files, key=lambda path: path.stat().st_mtime_ns))
    for path in files:
        with path.open() as stream:
            next(stream)  # Core / instance identification
            rows = list(csv.DictReader(stream, skipinitialspace=True))
        margins = [float(row[key]) for row in rows for key in ['Setup Margin', 'Hold Margin']]
        if len(rows) != 28 or not margins or min(margins) < 0:
            failures.append(f'Incomplete or failing DDR report: {path.name}')
        ddr.append({'file': path.name, 'rows': len(rows),
                    'worst_margin_ns': min(margins) if margins else None})
    timing_log = (args.project / 'timing.log').read_text()
    if 'generated for a speed grade' in timing_log or 'non-final timing model' in timing_log:
        failures.append('Unresolved device / timing-model warning')
    result = {'status': 'PASS' if not failures else 'FAIL',
              'project': str(args.project.resolve()),
              'worst_slack_ns': min(slacks) if slacks else None,
              'ddr': ddr, 'failures': failures,
              'physical_card_test': 'NOT_PERFORMED'}
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result, indent=2))
    raise SystemExit(bool(failures))


if __name__ == '__main__':
    main()
