#!/bin/bash
# One-time (and re-runnable) setup of the z486 + 86Box co-simulation in WSL2
# Ubuntu. Each step is skipped when already done. See README.md.
#
#   wsl -d Ubuntu -u root --exec bash <this dir>/setup_wsl.sh --packages   # apt, as root
#   wsl -d Ubuntu --exec bash <this dir>/setup_wsl.sh                      # the rest, as you
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"

PKGS=(build-essential git make python3 pkg-config ccache rsync nasm zstd
      libsdl2-dev libpng-dev zlib1g-dev liblz4-dev
      autoconf flex bison help2man perl libfl-dev libfl2 numactl)

step() { printf '\n== %s\n' "$*"; }

if [ "${1:-}" = "--packages" ]; then
    [ "$(id -u)" = 0 ] || { echo "--packages needs root: wsl -d Ubuntu -u root --exec bash $0 --packages"; exit 1; }
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq "${PKGS[@]}"
    echo "packages installed"
    exit 0
fi
[ "$(id -u)" != 0 ] || { echo "run the rest as your own user, not root"; exit 1; }

step "apt packages"
missing=()
for p in "${PKGS[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
if [ ${#missing[@]} -gt 0 ]; then
    echo "missing: ${missing[*]}"
    echo "run first: wsl -d Ubuntu -u root --exec bash $0 --packages"
    exit 1
fi
echo ok

step "Verilator $VERILATOR_TAG in $VERILATOR_PREFIX"
want="${VERILATOR_TAG#v}"
if "$VERILATOR_PREFIX/bin/verilator" --version 2>/dev/null | grep -q "Verilator $want "; then
    echo "already installed: $("$VERILATOR_PREFIX/bin/verilator" --version)"
else
    src="$HOME/src/verilator"
    rm -rf "$src"; mkdir -p "$HOME/src"
    git clone -q --depth 1 --branch "$VERILATOR_TAG" https://github.com/verilator/verilator.git "$src"
    (cd "$src" && autoconf && ./configure --prefix="$VERILATOR_PREFIX" >/dev/null &&
        make -j"$(nproc)" >/dev/null 2>&1 && make install >/dev/null)
    "$VERILATOR_PREFIX/bin/verilator" --version
fi

step "z486_MiSTer clone in $Z486_SIM_ROOT (from $Z486_MISTER_WIN)"
if [ -d "$Z486_SIM_ROOT/.git" ]; then
    echo "exists at $(git -C "$Z486_SIM_ROOT" log --oneline -1)"
else
    git clone -q "$Z486_MISTER_WIN" "$Z486_SIM_ROOT"
    # Submodules from the local Windows checkout, at the commits HEAD records.
    for p in src/z486 verilator/cosim/86Box; do
        c=$(git -C "$Z486_SIM_ROOT" ls-tree HEAD "$p" | awk '{print $3}')
        rm -rf "${Z486_SIM_ROOT:?}/$p"
        git clone -q "$Z486_MISTER_WIN/$p" "$Z486_SIM_ROOT/$p"
        git -C "$Z486_SIM_ROOT/$p" -c advice.detachedHead=false checkout -q "$c"
        echo "$p at $(git -C "$Z486_SIM_ROOT/$p" log --oneline -1)"
    done
fi

step "local patch ($(basename "$COSIM_PATCH"))"
cd "$Z486_SIM_ROOT"
if git apply --reverse --check "$COSIM_PATCH" 2>/dev/null; then
    echo "already applied"
else
    git apply "$COSIM_PATCH"
    echo "applied"
fi

step "paths the simulator expects"
# main.cpp includes ../../12.386tang/verilator/scancode.h (upstream slip).
mkdir -p "$HOME/12.386tang/verilator"
ln -sf "$SIM_DIR/scancode.h" "$HOME/12.386tang/verilator/scancode.h"
# Default disk ../../sdcard/freedos.img, unpacked from the repo's freedos.zip.
mkdir -p "$(dirname "$COSIM_DISK")"
[ -f "$COSIM_DISK" ] || python3 -m zipfile -e "$SIM_DIR/freedos.zip" "$(dirname "$COSIM_DISK")"
echo "$COSIM_DISK_SHA256  $COSIM_DISK" | sha256sum -c --quiet && echo "disk image ok"

step "build the simulator"
cd "$SIM_DIR"
mkdir -p "$COSIM_WORK"
make "${COSIM_MAKE_ARGS[@]}" > "$COSIM_WORK/build.log" 2>&1 || { tail -20 "$COSIM_WORK/build.log"; exit 1; }
ls -la "$SIM_BIN"

step "baselines in $COSIM_BASELINES"
for b in pre_jemmex near_prompt; do
    if ls -d "$COSIM_BASELINES/$b"/snap_* >/dev/null 2>&1; then
        echo "$b: $(ls -d "$COSIM_BASELINES/$b"/snap_*)"
    else
        echo "$b: missing. Make them with: bash $COSIM_HERE/run_cosim.sh baseline  (cold boot, ~45 min)"
    fi
done
echo
echo "setup done. Quick regression: wsl -d Ubuntu --exec bash $COSIM_HERE/run_cosim.sh quick"
