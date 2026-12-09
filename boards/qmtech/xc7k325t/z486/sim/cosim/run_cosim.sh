#!/bin/bash
# z486 co-simulation regression against 86Box (WSL side). See README.md.
#
#   run_cosim.sh [options] <tier>...
#
# Tiers (run in the order given):
#   smoke     IRQ CS:EIP boot-sector test (make test-cosim-irq-cs)       ~1 min
#   pmode     from pinned pre_jemmex: JemmEx enters protected mode / V86  ~2 min
#   prompt    from pinned near_prompt: FreeDOS reaches C:\>               ~1 min
#   dos       from pinned pre_jemmex all the way to C:\>                 ~30 min
#   boot      cold boot (BIOS, kernel, JemmEx) to C:\>                   ~45 min
#   baseline  boot with snapshots, then re-pin pre_jemmex and near_prompt
#   quick   = smoke pmode prompt          full = smoke pmode prompt boot
#
# Options:
#   --no-sync     use the CPU sources already in the Linux clone
#   --cpu-src D   sync the CPU RTL from D (default $Z486_CPU_SRC)
#   --keep-going  run the remaining tiers after a failure
#
# Exit status 0 only if every tier passed. Results append to
# reports/cosim_runs.log in the project; logs go to ~/z486-cosim/runs/<stamp>/.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
PROJECT="$(cd "$COSIM_HERE/../.." && pwd)"
RESULTS="$PROJECT/reports/cosim_runs.log"

sync=1; keep_going=0; tiers=()
while [ $# -gt 0 ]; do
    case "$1" in
        --no-sync) sync=0 ;;
        --cpu-src) Z486_CPU_SRC="$2"; shift ;;
        --keep-going) keep_going=1 ;;
        quick) tiers+=(smoke pmode prompt) ;;
        full) tiers+=(smoke pmode prompt boot) ;;
        smoke|pmode|prompt|dos|boot|baseline) tiers+=("$1") ;;
        -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1"; exit 2 ;;
    esac
    shift
done
[ ${#tiers[@]} -gt 0 ] || tiers=(smoke pmode prompt)

STAMP=$(date +%Y%m%d-%H%M%S)
RUN_DIR="$COSIM_WORK/runs/$STAMP"
mkdir -p "$RUN_DIR"
say() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$RUN_DIR/summary.txt"; }

# --- CPU sources: mirror the Windows working tree (uncommitted edits too) into
# the clone, converting CRLF. A file is rewritten only when its converted
# content differs, so make rebuilds only after real changes.
sync_cpu() {
    local mirror="$COSIM_WORK/cpu_mirror" dst="$Z486_SIM_ROOT/src/z486" n=0 tmp
    [ -d "$Z486_CPU_SRC" ] || { say "CPU source $Z486_CPU_SRC not found"; return 1; }
    mkdir -p "$mirror"
    rsync -a --delete --exclude .git "$Z486_CPU_SRC/" "$mirror/"
    tmp=$(mktemp)
    while IFS= read -r -d '' f; do
        rel="${f#"$mirror"/}"
        # The repository stores text with LF (the Windows checkout adds CR).
        if grep -qI '' "$f"; then tr -d '\r' < "$f" > "$tmp"; else cp "$f" "$tmp"; fi
        if ! cmp -s "$tmp" "$dst/$rel"; then
            mkdir -p "$(dirname "$dst/$rel")"
            cp "$tmp" "$dst/$rel"
            echo "  changed: $rel" >> "$RUN_DIR/summary.txt"
            n=$((n + 1))
        fi
    done < <(find "$mirror" -type f -print0)
    rm -f "$tmp"
    # Files deleted on the Windows side.
    while IFS= read -r -d '' f; do
        rel="${f#"$dst"/}"
        [ -e "$mirror/$rel" ] || { rm -f "$f"; n=$((n + 1)); }
    done < <(find "$dst" -path "$dst/.git" -prune -o -type f -print0)
    say "synced CPU RTL from $Z486_CPU_SRC: $n file(s) changed"
}

cpu_desc() {
    if [ $sync = 1 ] && [ -d "$Z486_CPU_SRC/.git" -o -f "$Z486_CPU_SRC/.git" ]; then
        git -C "$Z486_CPU_SRC" describe --always --dirty 2>/dev/null
    else
        git -C "$Z486_SIM_ROOT/src/z486" describe --always --dirty 2>/dev/null
    fi
}

build() {
    say "building simulator"
    (cd "$SIM_DIR" && make "${COSIM_MAKE_ARGS[@]}") > "$RUN_DIR/build.log" 2>&1 \
        || { say "BUILD FAILED (see $RUN_DIR/build.log)"; grep -m5 -E '%Error|error:' "$RUN_DIR/build.log"; return 1; }
}

baseline_snap() {   # newest snap_* in a pinned baseline
    ls -d "$COSIM_BASELINES/$1"/snap_* 2>/dev/null | grep -v '\.tmp' | sort | tail -1
}

# --- one simulator run; sets RES_* for the verdict
sim_run() {   # name, then simulator arguments
    local name=$1; shift
    local log="$RUN_DIR/$name.log" t0=$(date +%s)
    (cd "$SIM_DIR" && "$SIM_BIN" --headless --cosim --no-audio-clock \
        --disk "$COSIM_DISK" --rtc "$COSIM_RTC" "$@") > "$log" 2>&1
    RES_RC=$?
    RES_SECS=$(( $(date +%s) - t0 ))
    RES_LOG=$log
    # Instructions run in this tier: the counter continues from a restored
    # snapshot's value, so subtract that.
    local issued base
    issued=$(grep -o -E 'z486 issued [0-9]+' "$log" | tail -1 | awk '{print $3}')
    base=$(grep -o -E 'restored at instruction [0-9]+' "$log" | head -1 | awk '{print $4}')
    RES_ISSUED=$(( ${issued:-0} - ${base:-0} ))
    RES_DIVERGED=0; grep -q 'COSIM DIVERGENCE\|cosim: DIVERGED' "$log" && RES_DIVERGED=1
    RES_CLEAN=0; grep -q 'cosim: no divergence' "$log" && RES_CLEAN=1
    RES_PROMPT=0; grep -q 'stop-on-text matched' "$log" && RES_PROMPT=1
}

verdict() {   # tier, min issued, need prompt (0/1)
    local tier=$1 min=$2 need_prompt=$3 why=""
    [ "$RES_DIVERGED" = 1 ] && why="divergence"
    [ -z "$why" ] && [ "$RES_CLEAN" != 1 ] && why="cosim did not finish cleanly (rc $RES_RC)"
    [ -z "$why" ] && [ "$RES_ISSUED" -lt "$min" ] && why="only $RES_ISSUED instructions (want >= $min)"
    [ -z "$why" ] && [ "$need_prompt" = 1 ] && [ "$RES_PROMPT" != 1 ] && why="no C:\\> prompt"
    # PMU instructions event (our CPU fork's perf_ev) against the issue count
    local pmu; pmu=$(grep -o 'PMU instructions .*' "$RES_LOG" | tail -1)
    if [ -z "$why" ]; then
        case "$pmu" in
            *": match") ;;
            "") why="no PMU instruction check in the log" ;;
            *) why="PMU count: $pmu" ;;
        esac
    fi
    local result=PASS; [ -n "$why" ] && result="FAIL ($why)"
    say "$tier: $result, $RES_ISSUED instructions, ${RES_SECS}s, log $RES_LOG"
    if [ -n "$why" ]; then
        grep -A3 'COSIM DIVERGENCE' "$RES_LOG" | head -4 | sed 's/^/    /' | tee -a "$RUN_DIR/summary.txt"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%ss\t%s\n' "$(date '+%F %T')" "$tier" "$result" "$(cpu_desc)" \
        "$RES_ISSUED" "$RES_SECS" "$(git -C "$Z486_SIM_ROOT" describe --always --dirty)" >> "$RESULTS"
    [ -z "$why" ]
}

need_baseline() {
    SNAP=$(baseline_snap "$1")
    [ -n "$SNAP" ] || { say "$2: no pinned baseline '$1' (run the baseline tier first)"; return 1; }
}

tier_smoke() {
    local t0=$(date +%s) log="$RUN_DIR/smoke.log"
    (cd "$SIM_DIR" && make test-cosim-irq-cs "${COSIM_MAKE_ARGS[@]}") > "$log" 2>&1
    local rc=$?
    cat "$SIM_DIR/obj_dir/cosim_irq_cs_alias.log" >> "$log" 2>/dev/null
    RES_RC=$rc; RES_SECS=$(( $(date +%s) - t0 )); RES_LOG=$log
    RES_ISSUED=$(grep -o -E 'z486 issued [0-9]+' "$log" | tail -1 | awk '{print $3}'); RES_ISSUED=${RES_ISSUED:-0}
    RES_DIVERGED=0; grep -q 'COSIM DIVERGENCE' "$log" && RES_DIVERGED=1
    RES_CLEAN=0; [ $rc = 0 ] && grep -q 'regression passed' "$log" && RES_CLEAN=1
    verdict smoke 1000000 0
}

tier_pmode() {
    need_baseline pre_jemmex pmode || return 1
    local t0; t0=$(sed -n 's/^sim_time //p' "$SNAP/meta.txt")
    sim_run pmode --restore-snapshot "$SNAP" --end $((t0 + 60000000))
    verdict pmode 5000000 0
}

tier_prompt() {
    need_baseline near_prompt prompt || return 1
    local t0; t0=$(sed -n 's/^sim_time //p' "$SNAP/meta.txt")
    sim_run prompt --restore-snapshot "$SNAP" --stop-on-text 'C:\>' --end $((t0 + 200000000))
    verdict prompt 100000 1
}

tier_dos() {
    need_baseline pre_jemmex dos || return 1
    sim_run dos --restore-snapshot "$SNAP" --stop-on-text 'C:\>' --end 2000000000
    verdict dos 50000000 1
}

tier_boot() {   # optional snapshot dir as $1
    local extra=()
    [ -n "${1:-}" ] && extra=(--snapshot-dir "$1" --snapshot-interval-sec 30 --snapshot-keep 1000)
    sim_run boot --stop-on-text 'C:\>' --end 2000000000 "${extra[@]}"
    verdict boot 100000000 1
}

tier_baseline() {
    local snaps="$RUN_DIR/snap"
    tier_boot "$snaps" || { say "baseline: boot failed; baselines unchanged"; return 1; }
    # pre_jemmex: last snapshot before the JemmEx banner (it prints before
    # JemmEx sets CR0.PE). near_prompt: last snapshot of the run.
    local jtime
    jtime=$(awk '/^[0-9]+: /{t=$1+0} /screen row [0-9]+: \[JemmEx/{print t; exit}' "$RES_LOG")
    [ -n "$jtime" ] || { say "baseline: JemmEx banner not found in the boot log"; return 1; }
    local pre="" near="" s st
    for s in $(ls -d "$snaps"/snap_* | grep -v '\.tmp' | sort); do
        st=$(sed -n 's/^sim_time //p' "$s/meta.txt")
        [ "$st" -lt "$jtime" ] && pre=$s
        near=$s
    done
    [ -n "$pre" ] && [ -n "$near" ] || { say "baseline: no suitable snapshots"; return 1; }
    mkdir -p "$COSIM_BASELINES"
    local b
    for b in pre_jemmex near_prompt; do
        [ -d "$COSIM_BASELINES/$b" ] && mv "$COSIM_BASELINES/$b" "$COSIM_BASELINES/$b.old-$STAMP"
    done
    (cd "$SIM_DIR" &&
        python3 pin_snapshot.py "$pre" pre_jemmex "real mode, before JemmEx enters protected mode" --root "$COSIM_BASELINES" &&
        python3 pin_snapshot.py "$near" near_prompt "V86 under JemmEx, shortly before C:\\>" --root "$COSIM_BASELINES") \
        | tee -a "$RUN_DIR/summary.txt"
}

# --- main
say "cosim regression: ${tiers[*]}  (run dir $RUN_DIR)"
echo "$COSIM_DISK_SHA256  $COSIM_DISK" | sha256sum -c --quiet \
    || { say "disk image $COSIM_DISK changed; restore it from freedos.zip (setup_wsl.sh)"; exit 1; }
if [ $sync = 1 ]; then sync_cpu || exit 1; fi
say "CPU $(cpu_desc), harness $(git -C "$Z486_SIM_ROOT" describe --always --dirty), $(verilator --version | awk '{print $1, $2}')"
build || exit 1

failed=0
for t in "${tiers[@]}"; do
    if ! "tier_$t"; then
        failed=$((failed + 1))
        [ $keep_going = 1 ] || break
    fi
done
if [ $failed = 0 ]; then say "ALL PASSED"; else say "$failed tier(s) FAILED"; fi
exit $(( failed > 0 ))
