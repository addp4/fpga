# Shared settings for setup_wsl.sh and run_cosim.sh (sourced, WSL side).
# Override any of these in the environment.

COSIM_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Windows checkouts, seen from WSL.
: "${Z486_MISTER_WIN:=/mnt/d/git/z486_MiSTer}"          # source of the Linux clone
: "${Z486_CPU_SRC:=/mnt/d/git/z486_k325t/src/z486}"    # CPU RTL you edit: our fork (synced each run)

# Linux side (fast file system, LF line endings).
: "${Z486_SIM_ROOT:=$HOME/z486_MiSTer}"                 # clone of z486_MiSTer
: "${COSIM_WORK:=$HOME/z486-cosim}"                     # baselines, run logs, CPU mirror
: "${COSIM_BASELINES:=$COSIM_WORK/baselines}"
: "${COSIM_DISK:=$HOME/sdcard/freedos.img}"             # also the simulator's default disk path
: "${COSIM_DISK_SHA256:=3e38f69a852d652e19dac913c3a5791b1c2bb12120db0b254d6c7328fd933767}"

# Verilator: Ubuntu's 5.032 can't parse the sources; 5.054 is the tested version.
: "${VERILATOR_TAG:=v5.054}"
: "${VERILATOR_PREFIX:=$HOME/opt/verilator}"
export PATH="$VERILATOR_PREFIX/bin:$PATH"

: "${COSIM_JOBS:=12}"
COSIM_MAKE_ARGS=(-j8 "VERILATOR_BUILD_JOBS=$COSIM_JOBS" "VERILATOR_X_FLAGS=-Wno-UNOPTPUBLIC")
COSIM_PATCH="$COSIM_HERE/z486_mister_wsl.patch"
COSIM_RTC="2026-12-07 12:00:00"
SIM_DIR="$Z486_SIM_ROOT/verilator"
SIM_BIN="$SIM_DIR/obj_dir/Vz486_mister_sim"
