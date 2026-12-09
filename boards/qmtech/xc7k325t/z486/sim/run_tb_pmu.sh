#!/bin/sh
# Simulate pmu_core + pmu_link with xsim, then decode the UART bytes with the
# host tool's decoder (sim/check_tb_pmu.py). Prints PASS or the failures;
# exit 0 only on PASS. Work files go to $TMPDIR/z486_tb_pmu (or /tmp).
#   VIVADO_BIN   Vivado bin folder (default D:/xilinx/2026.2/Vivado/bin)
#   PYTHON       Python 3.11+ (default: the user install, else python)
set -e
here=$(cd "$(dirname "$0")" && pwd)
proj=$(cd "$here/.." && pwd)
bin=${VIVADO_BIN:-/d/xilinx/2026.2/Vivado/bin}
py=${PYTHON:-}
if [ -z "$py" ]; then
    py="$LOCALAPPDATA/Programs/Python/Python313/python.exe"
    [ -x "$py" ] || py=python
fi
fail() { echo "FAIL: $1"; exit 1; }

"$py" "$proj/tools/pmu/gen_pkg.py" --check || fail "pmu_pkg.sv is stale"
work=${TMPDIR:-/tmp}/z486_tb_pmu
mkdir -p "$work" && cd "$work"
rm -rf tb_pmu_tx.hex tb_pmu_kb.hex xsim.dir

"$bin/xvlog.bat" -sv "$proj/rtl/pmu/pmu_pkg.sv" "$proj/rtl/pmu/pmu_core.sv" \
    "$proj/rtl/pmu/pmu_link.sv" "$here/tb_pmu.sv" > xvlog.out 2>&1 || true
grep -E "ERROR|WARNING" xvlog.out || true
grep -q "ERROR" xvlog.out && fail xvlog

"$bin/xelab.bat" -debug off tb_pmu -s tb_pmu > xelab.out 2>&1 || true
grep -E "ERROR|WARNING" xelab.out || true
grep -q "ERROR" xelab.out && fail xelab

"$bin/xsim.bat" tb_pmu -R > xsim.out 2>&1 || true
grep -q "TB DONE" xsim.out || { grep -E "ERROR|Fatal" xsim.out; fail xsim; }

"$py" "$here/check_tb_pmu.py" "$work"
