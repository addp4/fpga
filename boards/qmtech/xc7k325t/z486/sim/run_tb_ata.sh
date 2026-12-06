#!/bin/sh
# Simulate ata_sd_host against z486_MiSTer's ide.v (xsim). Prints PASS or the
# failures. Run from anywhere; work files go to $TMPDIR/z486_tb_ata (or /tmp).
#   Z486_MISTER  z486_MiSTer checkout (default: ../../../../../../z486_MiSTer
#                relative to this folder, i.e. D:/git/z486_MiSTer)
#   VIVADO_BIN   Vivado bin folder (default D:/xilinx/2026.2/Vivado/bin)
set -e
here=$(cd "$(dirname "$0")" && pwd)
proj=$(cd "$here/.." && pwd)
mister=${Z486_MISTER:-$(cd "$proj/../../../../.." && pwd)/z486_MiSTer}
bin=${VIVADO_BIN:-/d/xilinx/2026.2/Vivado/bin}
work=${TMPDIR:-/tmp}/z486_tb_ata
mkdir -p "$work" && cd "$work"
# --relax: ide.v uses names before declaring them (synthesis only warns).
"$bin/xvlog.bat" --relax -sv "$here/tb_ata_sd_host.sv" "$proj/rtl/ata_sd_host.sv" \
    "$mister/src/soc/ide.v" "$mister/src/common/dpram.v" | grep -E "ERROR" || true
"$bin/xelab.bat" --relax -debug off tb_ata_sd_host -s tb_ata | grep -E "ERROR" || true
"$bin/xsim.bat" tb_ata -R | grep -E "PASS|FAIL|errors|probe"
