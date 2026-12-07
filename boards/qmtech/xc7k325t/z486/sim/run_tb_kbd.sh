#!/bin/sh
# Simulate uart_keyboard (ASCII -> PS/2 set 2) with xsim. Prints PASS or the
# failures. Work files go to $TMPDIR/z486_tb_kbd (or /tmp).
#   VIVADO_BIN   Vivado bin folder (default D:/xilinx/2026.2/Vivado/bin)
set -e
here=$(cd "$(dirname "$0")" && pwd)
proj=$(cd "$here/.." && pwd)
bin=${VIVADO_BIN:-/d/xilinx/2026.2/Vivado/bin}
work=${TMPDIR:-/tmp}/z486_tb_kbd
mkdir -p "$work" && cd "$work"
"$bin/xvlog.bat" -sv "$here/tb_uart_keyboard.sv" "$proj/rtl/uart_keyboard.sv" | grep -E "ERROR" || true
"$bin/xelab.bat" -debug off tb_uart_keyboard -s tb_kbd | grep -E "ERROR" || true
"$bin/xsim.bat" tb_kbd -R | grep -E "PASS|FAIL|errors"
