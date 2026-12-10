#!/usr/bin/env bash
# Build a fresh integrated board project; assembly requires passing timing.
set -euo pipefail
TASK_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
if [[ $# -lt 1 || $# -gt 6 ]]; then
    echo "Usage: bash $0 NEW_BUILD_DIRECTORY [THREADS] [reference|conservative] [SEED] [serial|parallel] [MODEL_BUNDLE]" >&2
    exit 2
fi
TASK_THREADS=${2:-$(nproc)}
TASK_PROFILE=${3:-reference}
TASK_SEED=${4:-1}
if [[ "$TASK_PROFILE" != reference && "$TASK_PROFILE" != conservative ]]; then
    echo "Unknown profile: $TASK_PROFILE" >&2
    exit 2
fi
TASK_CORE=${5:-serial}
TASK_BUNDLE=${6:-$TASK_ROOT/fpga/deploy/int8-p9999-v2}
TASK_OPTIONS=()
case "$TASK_CORE" in
    serial) ;;
    parallel) TASK_OPTIONS=(--parallel-core) ;;
    *) echo "Unknown LPR core: $TASK_CORE" >&2; exit 2 ;;
esac
python3 "$TASK_ROOT/scripts/setup/prepare_catapult_lpr.py" --out-dir "$1" --threads "$TASK_THREADS" --bundle "$TASK_BUNDLE" "${TASK_OPTIONS[@]}"
TASK_OUT=$(cd "$1" && pwd)
TASK_PROJECT="$TASK_OUT/dma_reference"
if ! command -v quartus_sh >/dev/null; then
    source /etc/profile.d/modules.sh
    module load quartus/25.1pro
fi
TASK_QUARTUS_DIR=$(dirname "$(dirname "$(command -v quartus_sh)")")
cd "$TASK_PROJECT"
if [[ "$TASK_PROFILE" == conservative ]]; then
    python3 "$TASK_ROOT/scripts/setup/configure_catapult_conservative.py" \
        --project "$TASK_PROJECT" --audit "$TASK_OUT/conservative_configuration.json"
    "$TASK_QUARTUS_DIR/../qsys/bin/qsys-script" \
        --quartus-project=Catapult_v3_PCIE1_DDR4 \
        --script=conservative.tcl > conservative.log 2>&1
fi
"$TASK_QUARTUS_DIR/../qsys/bin/qsys-script" \
    --quartus-project=Catapult_v3_PCIE1_DDR4 '--search-path=components/**/*,$' \
    --script=integrate.tcl > integrate.log 2>&1
"$TASK_QUARTUS_DIR/../qsys/bin/qsys-generate" \
    ep_g3x8_avmm256_integrated.qsys --synthesis=VERILOG \
    '--search-path=components/**/*,$' > generate.log 2>&1
# Qsys emits IP_FILE entries both for the integrated top and for nested
# generated component copies. Quartus treats the latter as duplicate IP roots.
python3 - "$TASK_SEED" <<'PY'
import sys
from pathlib import Path

qsf = Path('Catapult_v3_PCIE1_DDR4.qsf')
lines = ''.join(
    line for line in qsf.read_text().splitlines(True)
    if not (line.lstrip().startswith('set_global_assignment -name IP_FILE')
            and 'ip/ep_g3x8_avmm256_integrated/ip/' in line)
)
lines += f'\nset_global_assignment -name SEED {int(sys.argv[1])}\n'
qsf.write_text(lines)
PY
python3 "$TASK_ROOT/scripts/setup/fix_catapult_emif_report.py" \
    --project "$TASK_PROJECT" --audit "$TASK_OUT/emif_report_correction.json"
quartus_syn Catapult_v3_PCIE1_DDR4 -c Catapult_v3_PCIE1_DDR4 \
    --parallel="$TASK_THREADS" > synthesis.log 2>&1
quartus_fit Catapult_v3_PCIE1_DDR4 -c Catapult_v3_PCIE1_DDR4 \
    --parallel="$TASK_THREADS" > fitter.log 2>&1
quartus_sta Catapult_v3_PCIE1_DDR4 -c Catapult_v3_PCIE1_DDR4 \
    --parallel="$TASK_THREADS" > timing.log 2>&1
python3 "$TASK_ROOT/scripts/setup/qualify_catapult_timing.py" \
    --project "$TASK_PROJECT" --out "$TASK_OUT/timing_qualification.json"
quartus_asm Catapult_v3_PCIE1_DDR4 -c Catapult_v3_PCIE1_DDR4 > assembly.log 2>&1
echo "$TASK_PROJECT/output_files/Catapult_v3_PCIE1_DDR4.sof"
