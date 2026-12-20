#!/bin/bash
#
# mem-audit.sh — RAM allocation vs actual usage audit for Proxmox (HP T630)
# Location: .agents/skills/mem-audit/scripts/mem-audit.sh
#
# Purpose: per guest, show configured (allocated) memory against what the guest
# really uses, avoiding the two traps that make naive numbers misleading:
#
#   1. Page cache / tmpfs inflation.
#      Proxmox reports `memory.current - memory.stat.file`, and on cgroup v2
#      `file` contains tmpfs/shmem as well. So the PVE number hides shmem too
#      (e.g. postgres shared_buffers in /dev/shm). Both views are printed:
#      `PVE` (Proxmox semantics) and `Cur` (raw current — what memory.max caps).
#
#   2. Swap volume is a stock, not a problem.
#      Cold anon pages parked in swap cost nothing. Pressure shows up as
#      reclaim activity (pgscan/pgsteal), hard-limit hits (memory.events max),
#      OOM kills and refault churn — use `--delta` for rates, not totals.
#
# Usage:
#   ./mem-audit.sh                  # per-guest table + host commit summary
#   ./mem-audit.sh --all            # include stopped guests
#   ./mem-audit.sh --target 105     # single guest
#   ./mem-audit.sh --delta 120      # second sample after N s -> per-minute rates
#   ./mem-audit.sh --json           # machine-readable output
#
# Notes:
#   - Do NOT run with sudo: sudo needs a tty here; the script calls
#     `sudo -n pct/qm` itself for guest configs.
#   - 'peak' is cgroup v2 memory.peak == max since the container started
#     (resets on restart), NOT a calendar-month/year figure.
#   - Refault ratio = workingset_refault_anon / (refault + workingset_activate_anon).
#     >50 % means evicted anon pages get reactivated => working set > limit.
#     Never read the ratio alone: 70 % over 255 events is noise, 70 % over
#     90k events is thrash.
#
set -euo pipefail

SCRIPT_NAME="mem-audit"
SCRIPT_VERSION="2.0.0"

TMP_BASE="/tmp/opencode"

ALL=0
JSON=0
TARGET=""
DELTA=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --all)      ALL=1; shift ;;
        --json)     JSON=1; shift ;;
        --delta)    DELTA="${2:-0}"; shift 2 ;;
        --target)
            TARGET="${2:-}"
            shift 2
            ;;
        --version) echo "$SCRIPT_NAME $SCRIPT_VERSION"; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done

case "$DELTA" in
    ''|*[!0-9]*) echo "--delta needs a number of seconds" >&2; exit 1 ;;
esac

b2gb(){ awk -v b="$1" 'BEGIN{printf "%.1f", b/1024/1024/1024}'; }
b2mb(){ awk -v b="$1" 'BEGIN{printf "%.0f", b/1024/1024}'; }
fmt_k(){ awk -v n="$1" 'BEGIN{ if (n>=1000000) printf "%.1fM", n/1000000; else if (n>=1000) printf "%.0fk", n/1000; else printf "%d", n }'; }

# Key lookup on the first column; tolerates the `key: value` form used by
# `pct config` / `qm config` as well as plain `key value` (cgroup files).
# %.0f (not %d, not plain print): mawk switches to scientific notation above
# 2^31 on `print` and *clamps* %d at 2147483647, which silently corrupts any
# byte counter > 2 GiB. Non-numeric values (e.g. hostnames) pass through.
field(){ awk -v k="$2" '{ key=$1; sub(/:$/,"",key); if (key==k) { if ($2 ~ /^-?[0-9]+$/) printf "%.0f\n", $2; else print $2; exit } }' <<<"$1"; }
# ZFS kstat files are `name type value`
kstat(){ awk -v k="$2" '$1==k { printf "%.0f\n", $3; exit }' <<<"$1"; }

# ---------------------------------------------------------------------------
# Host baseline
# ---------------------------------------------------------------------------
MEMTOTAL=$(awk '/MemTotal/{print $2}' /proc/meminfo)
MEMAVAIL=$(awk '/MemAvailable/{print $2}' /proc/meminfo)
SWAPTOTAL=$(awk '/SwapTotal/{print $2}' /proc/meminfo)
SWAPFREE=$(awk '/SwapFree/{print $2}' /proc/meminfo)
COMMITTED_AS=$(awk '/Committed_AS/{print $2}' /proc/meminfo)
COMMIT_LIMIT=$(awk '/CommitLimit/{print $2}' /proc/meminfo)
OVERCOMMIT=$(cat /proc/sys/vm/overcommit_memory 2>/dev/null || echo "-")
OVERCOMMIT_RATIO=$(cat /proc/sys/vm/overcommit_ratio 2>/dev/null || echo "-")
SWAPPINESS=$(cat /proc/sys/vm/swappiness 2>/dev/null || echo "-")
ARC_MAX=$(cat /sys/module/zfs/parameters/zfs_arc_max 2>/dev/null || echo 0)
ARC_SIZE=$(kstat "$(cat /proc/spl/kstat/zfs/arcstats 2>/dev/null || echo '')" size)
ARC_SIZE=${ARC_SIZE:-0}

# ---------------------------------------------------------------------------
# Guest discovery — deliberately avoids per-guest `pct config` / `qm config`:
# `pct config` hangs intermittently in a 100 % CPU perl busy-loop on this host.
# Names/status come from `pct list` / `qm list`, the CT allocation from the live
# cgroup memory.max, the VM allocation from `qm list`. `pct config` is used
# only for stopped CTs, and every external call is wrapped in `timeout`.
# ---------------------------------------------------------------------------
SUDO="timeout 20 sudo -n"
PARTIAL=0

# `pct list` / `qm list` take 5-9 s each on this host (weak CPU, loaded
# pvestatd), so they are fetched in parallel. Results via temp files to keep
# the parallel jobs free of shell state.
mkdir -p "$TMP_BASE"
PF="$TMP_BASE/mem-audit-pct.$$"; QF="$TMP_BASE/mem-audit-qm.$$"
$SUDO pct list >"$PF" 2>/dev/null & P1=$!
$SUDO qm list  >"$QF" 2>/dev/null & P2=$!
wait $P1 || true; wait $P2 || true
PCT_RAW=$(cat "$PF" 2>/dev/null || true)
QM_RAW=$(cat "$QF" 2>/dev/null || true)
rm -f "$PF" "$QF"
if [ -z "$PCT_RAW" ] && [ -z "$QM_RAW" ]; then
    echo "WARN: 'pct list' / 'qm list' returned nothing (sudo -n or timeout problem)" >&2
    PARTIAL=1
fi

declare -a IDS=() TYPES=() NAMES=() ALLOCS=() STATES=()
declare -A VMPID=()

add_guest(){ # id type state alloc name
    IDS+=("$1"); TYPES+=("$2"); STATES+=("$3")
    ALLOCS+=("${4:-0}"); NAMES+=("${5:--}")
}

# CT: last field is the name (an optional "Lock" column may sit in between)
while read -r id state name; do
    [ -z "$id" ] && continue
    alloc=""
    if [ "$state" = "running" ]; then
        alloc=$(cat "/sys/fs/cgroup/lxc/$id/memory.max" 2>/dev/null || true)
        case "${alloc:-}" in ''|*[!0-9]*) alloc=0 ;; esac
        alloc=$((alloc / 1048576))   # memory.max is bytes; table is MiB
    else
        # stopped CTs have no cgroup; only resolve via `pct config` when they
        # are actually going to be displayed (--all), and never fail the run
        alloc="-"
        if [ "$ALL" = 1 ]; then
            cfg=$(timeout 8 sudo -n pct config "$id" 2>/dev/null || true)
            a=$(field "$cfg" memory)
            case "${a:-}" in ''|*[!0-9]*) ;; *) alloc="$a" ;; esac
        fi
    fi
    add_guest "$id" ct "$state" "${alloc:-0}" "${name:--}"
done < <(awk 'NR>1 && $1 ~ /^[0-9]+$/ { nm=$NF; if (nm==$2) nm="-"; print $1, $2, nm }' <<<"$PCT_RAW")

# VM: name sits between the id and the status -> rebuild it from the fields
while read -r id name state mem pid; do
    [ -z "$id" ] && continue
    add_guest "$id" vm "$state" "${mem:-0}" "${name:--}"
    [ -n "${pid:-}" ] && VMPID["$id"]="$pid"
done < <(awk 'NR>1 && $1 ~ /^[0-9]+$/ {
        st=""; si=0
        for (i=2; i<=NF; i++) if ($i=="running" || $i=="stopped") { st=$i; si=i; break }
        if (si==0) next
        nm=""; for (i=2; i<si; i++) nm = (nm=="" ? $i : nm" "$i)
        printf "%s %s %s %s %s\n", $1, nm, st, $(si+1), $NF
    }' <<<"$QM_RAW")

for ((i=0; i<${#IDS[@]}; i++)); do
    case "${ALLOCS[$i]}" in ''|*[!0-9]*) ALLOCS[$i]="-" ;; esac
    [ -n "${NAMES[$i]}" ] || NAMES[$i]="-"
done

# ---------------------------------------------------------------------------
# Metrics
# ---------------------------------------------------------------------------
# cgroup v2 (CT) — globals, filled by read_ct
C_PVE=0; C_CUR=0; C_FILE=0; C_ANON=0; C_SHMEM=0
C_SWAP=0; C_SWAPMAX=0; C_PEAK=0
C_REF=0; C_WACT=0; C_MAJFLT=0; C_SCAN=0; C_STEAL=0
C_EVMAX=0; C_OOMKILL=0; C_RATIO=""

read_ct(){
    local id="$1" base="/sys/fs/cgroup/lxc/$1" stat ev
    C_CUR=$(cat "$base/memory.current" 2>/dev/null || echo 0)
    C_PEAK=$(cat "$base/memory.peak" 2>/dev/null || echo 0)
    C_SWAP=$(cat "$base/memory.swap.current" 2>/dev/null || echo 0)
    C_SWAPMAX=$(cat "$base/memory.swap.max" 2>/dev/null || echo 0)
    stat=$(cat "$base/memory.stat" 2>/dev/null || echo "")
    ev=$(cat "$base/memory.events" 2>/dev/null || echo "")
    C_FILE=$(field "$stat" file);                       C_FILE=${C_FILE:-0}
    C_ANON=$(field "$stat" anon);                       C_ANON=${C_ANON:-0}
    C_SHMEM=$(field "$stat" shmem);                     C_SHMEM=${C_SHMEM:-0}
    C_MAJFLT=$(field "$stat" pgmajfault);               C_MAJFLT=${C_MAJFLT:-0}
    C_SCAN=$(field "$stat" pgscan);                     C_SCAN=${C_SCAN:-0}
    C_STEAL=$(field "$stat" pgsteal);                   C_STEAL=${C_STEAL:-0}
    C_REF=$(field "$stat" workingset_refault_anon);     C_REF=${C_REF:-0}
    C_WACT=$(field "$stat" workingset_activate_anon);   C_WACT=${C_WACT:-0}
    C_EVMAX=$(field "$ev" max);                         C_EVMAX=${C_EVMAX:-0}
    C_OOMKILL=$(field "$ev" oom_kill);                  C_OOMKILL=${C_OOMKILL:-0}
    for v in C_CUR C_PEAK C_SWAP C_FILE C_ANON C_SHMEM C_MAJFLT C_SCAN C_STEAL C_REF C_WACT C_EVMAX C_OOMKILL; do
        [[ "${!v}" =~ ^[0-9]+$ ]] || printf -v "$v" 0
    done
    C_PVE=$((C_CUR - C_FILE))
    if [ "$((C_REF + C_WACT))" -gt 0 ]; then
        C_RATIO=$(awk -v r="$C_REF" -v a="$C_WACT" 'BEGIN{printf "%.0f", 100*r/(r+a)}')
    else
        C_RATIO=""
    fi
    if [[ ! "$C_SWAPMAX" =~ ^[0-9]+$ ]] || [ "$C_SWAPMAX" -ge 9223372036854775807 ]; then
        C_SWAPMAX="max"
    fi
}

# QEMU RSS (VM) = real host footprint, from the PID reported by `qm list`
# (falls back to a pgrep anchored on the QEMU binary: a bare `kvm -id N`
# would also match the shell that ran the audit).
V_RSS=0
read_vm(){ # $1 = vmid, $2 = pid (optional)
    local id="$1" pid="${2:-}"
    if [ -z "$pid" ]; then
        pid=$(pgrep -f "^/usr/bin/kvm -id $id " 2>/dev/null | head -1 || true)
    fi
    V_RSS=0
    if [ -n "$pid" ] && [ -r "/proc/$pid/status" ]; then
        V_RSS=$(awk '/^VmRSS:/{printf "%.0f", $2*1024}' "/proc/$pid/status" 2>/dev/null || echo 0)
        [[ "$V_RSS" =~ ^[0-9]+$ ]] || V_RSS=0
    fi
}

show_guest(){ # index -> 1 if it belongs in the output
    local i="$1"
    [ -n "$TARGET" ] && [ "${IDS[$i]}" != "$TARGET" ] && return 1
    [ "$ALL" = 0 ] && [ "${STATES[$i]}" != "running" ] && return 1
    return 0
}

# ---------------------------------------------------------------------------
# Delta sampling (CTs only)
# ---------------------------------------------------------------------------
S1=""; S2=""; NAMESFILE=""
sample_cts(){ # $1 = target file
    : >"$1"; : >"${1}.names"
    local i
    for ((i=0; i<${#IDS[@]}; i++)); do
        [ "${TYPES[$i]}" = "ct" ] || continue
        show_guest "$i" || continue
        read_ct "${IDS[$i]}"
        printf '%s %s %s %s %s %s %s %s %s\n' \
            "${IDS[$i]}" "$C_SWAP" "$C_REF" "$C_WACT" "$C_SCAN" "$C_STEAL" \
            "$C_EVMAX" "$C_OOMKILL" "$C_CUR" >>"$1"
        printf '%s %s\n' "${IDS[$i]}" "${NAMES[$i]}" >>"${1}.names"
    done
}

if [ "$DELTA" -gt 0 ]; then
    mkdir -p "$TMP_BASE"
    S1="$TMP_BASE/mem-audit-s1.$$"; S2="$TMP_BASE/mem-audit-s2.$$"
    sample_cts "$S1"
    sleep "$DELTA"
    sample_cts "$S2"
    NAMESFILE="${S1}.names"
fi

# ---------------------------------------------------------------------------
# Renderers
# ---------------------------------------------------------------------------
render_json(){
    printf '{'
    printf '"partial":%s,' "$([ "$PARTIAL" = 1 ] && echo true || echo false)"
    printf '"host":{"memtotal_gb":%s,"memavail_gb":%s,"swaptotal_gb":%s,"swapfree_gb":%s,' \
        "$(b2gb "$((MEMTOTAL*1024))")" "$(b2gb "$((MEMAVAIL*1024))")" \
        "$(b2gb "$((SWAPTOTAL*1024))")" "$(b2gb "$((SWAPFREE*1024))")"
    printf '"committed_as_gb":%s,"commit_limit_gb":%s,"overcommit_memory":%s,"overcommit_ratio":%s,' \
        "$(b2gb "$((COMMITTED_AS*1024))")" "$(b2gb "$((COMMIT_LIMIT*1024))")" \
        "$OVERCOMMIT" "$OVERCOMMIT_RATIO"
    printf '"swappiness":%s,"zfs_arc_size_gb":%s,"zfs_arc_max_gb":%s},' \
        "$SWAPPINESS" "$(b2gb "$ARC_SIZE")" "$(b2gb "${ARC_MAX:-0}")"
    printf '"guests":['
    local first=1 i
    for ((i=0; i<${#IDS[@]}; i++)); do
        show_guest "$i" || continue
        [ "$first" = 0 ] && printf ','
        first=0
        if [ "${TYPES[$i]}" = "ct" ] && [ "${STATES[$i]}" = "running" ]; then
            read_ct "${IDS[$i]}"
            local swapmax="$C_SWAPMAX"; [ "$swapmax" = "max" ] && swapmax=0
            printf '{"id":%s,"type":"ct","name":"%s","state":"%s","alloc_mb":%s,"pve_mb":%s,' \
                "${IDS[$i]}" "${NAMES[$i]}" "${STATES[$i]}" "${ALLOCS[$i]}" "$(b2mb "$C_PVE")"
            printf '"current_mb":%s,"file_mb":%s,"anon_mb":%s,"shmem_mb":%s,' \
                "$(b2mb "$C_CUR")" "$(b2mb "$C_FILE")" "$(b2mb "$C_ANON")" "$(b2mb "$C_SHMEM")"
            printf '"swap_mb":%s,"swap_max_mb":%s,"peak_mb":%s,"refault_anon":%s,' \
                "$(b2mb "$C_SWAP")" "$(b2mb "$swapmax")" "$(b2mb "$C_PEAK")" "$C_REF"
            printf '"workingset_activate_anon":%s,"refault_ratio_pct":%s,"pgscan":%s,"pgsteal":%s,' \
                "$C_WACT" "${C_RATIO:-null}" "$C_SCAN" "$C_STEAL"
            printf '"pgmajfault":%s,"events_max":%s,"oom_kill":%s}' \
                "$C_MAJFLT" "$C_EVMAX" "$C_OOMKILL"
        elif [ "${TYPES[$i]}" = "vm" ] && [ "${STATES[$i]}" = "running" ]; then
            read_vm "${IDS[$i]}"
            printf '{"id":%s,"type":"vm","name":"%s","state":"%s","alloc_mb":%s,"rss_mb":%s}' \
                "${IDS[$i]}" "${NAMES[$i]}" "${STATES[$i]}" "${ALLOCS[$i]}" "$(b2mb "$V_RSS")"
        else
            printf '{"id":%s,"type":"%s","name":"%s","state":"%s","alloc_mb":%s}' \
                "${IDS[$i]}" "${TYPES[$i]}" "${NAMES[$i]}" "${STATES[$i]}" "${ALLOCS[$i]}"
        fi
    done
    printf ']}\n'
}

readme(){
    cat <<'EOF'

Read me:
  PVE  = memory.current - memory.stat.file  -> what Proxmox shows. CAUTION: on
         cgroup v2 `file` includes tmpfs/shmem, so a guest's shared memory
         (e.g. postgres shared_buffers in /dev/shm) is hidden here. Watch `Shm`.
  Cur  = raw memory.current -> this is what memory.max actually caps.
  Refl% = refault_anon / (refault_anon + workingset_activate_anon), container
         lifetime. >50 % means the working set exceeds the limit - but only
         trust it together with `Reflt` (event count): 70 % over 255 events is
         noise, 70 % over 90k events is thrash. Use --delta for rates.
  Swap = stock, not pressure. Cold anon pages in swap are harmless; pressure is
         activity (pgscan/pgsteal, events max, oom_kill, swap growth) -> --delta.
  Peak = max since container start (reset on restart), NOT a calendar maximum.
  VM   = Alloc is config; Cur is QEMU process RSS (balloon + free-page-reporting
         active), not guest-internal usage.
EOF
}

render_table(){
    echo
    printf "=== %s v%s - RAM allocation vs usage (values in MiB) ===\n" "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf "Host RAM: %s GB total | %s GB available | swap %s GB (free %s GB) | swappiness %s\n" \
        "$(b2gb "$((MEMTOTAL*1024))")" "$(b2gb "$((MEMAVAIL*1024))")" \
        "$(b2gb "$((SWAPTOTAL*1024))")" "$(b2gb "$((SWAPFREE*1024))")" "$SWAPPINESS"
    printf "Committed_AS: %s GB vs CommitLimit: %s GB (overcommit=%s ratio=%s%%) | ZFS ARC: %s GB of %s GB max\n" \
        "$(b2gb "$((COMMITTED_AS*1024))")" "$(b2gb "$((COMMIT_LIMIT*1024))")" \
        "$OVERCOMMIT" "$OVERCOMMIT_RATIO" "$(b2gb "$ARC_SIZE")" "$(b2gb "${ARC_MAX:-0}")"
    printf -- "---\n"
    [ "$PARTIAL" = 1 ] && echo "WARN: partial data - a 'pct/qm' call timed out or returned nothing (Alloc/Name may be missing)"
    printf "%-4s %-18s %-3s %-8s %6s %6s %6s %6s %6s %9s %6s %7s %4s %6s\n" \
        "ID" "Name" "Typ" "State" "Alloc" "PVE" "Cur" "Anon" "Shm" "Swap/Max" "Refl%" "Reflt" "OOM" "Peak"
    printf -- "--------------------------------------------------------------------------------------------------------------\n"

    local tot_alloc=0 tot_used=0 tot_evmax=0 tot_oom=0 i
    local pve_disp cur_disp anon_disp shm_disp swap_disp ratio_disp refl_disp oom_disp peak_disp
    for ((i=0; i<${#IDS[@]}; i++)); do
        show_guest "$i" || continue
        pve_disp="-"; cur_disp="-"; anon_disp="-"; shm_disp="-"
        swap_disp="-"; ratio_disp="-"; refl_disp="-"; oom_disp="-"; peak_disp="-"

        if [ "${TYPES[$i]}" = "ct" ] && [ "${STATES[$i]}" = "running" ]; then
            read_ct "${IDS[$i]}"
            pve_disp=$(b2mb "$C_PVE")
            cur_disp=$(b2mb "$C_CUR")
            anon_disp=$(b2mb "$C_ANON")
            shm_disp=$(b2mb "$C_SHMEM")
            swap_disp="$(b2mb "$C_SWAP")/$(b2mb "$C_SWAPMAX")"
            peak_disp=$(b2mb "$C_PEAK")
            refl_disp=$(fmt_k "$C_REF")
            [ -n "$C_RATIO" ] && ratio_disp="${C_RATIO}%"
            oom_disp="$C_OOMKILL"
            tot_used=$((tot_used + C_PVE / 1048576))
            tot_evmax=$((tot_evmax + C_EVMAX))
            tot_oom=$((tot_oom + C_OOMKILL))
        elif [ "${TYPES[$i]}" = "vm" ] && [ "${STATES[$i]}" = "running" ]; then
            read_vm "${IDS[$i]}" "${VMPID[${IDS[$i]}]:-}"
            cur_disp=$(b2mb "$V_RSS")
            tot_used=$((tot_used + V_RSS / 1048576))
        fi

        printf "%-4s %-18s %-3s %-8s %6s %6s %6s %6s %6s %9s %6s %7s %4s %6s\n" \
            "${IDS[$i]}" "${NAMES[$i]}" "${TYPES[$i]}" "${STATES[$i]}" \
            "${ALLOCS[$i]}" "$pve_disp" "$cur_disp" "$anon_disp" "$shm_disp" \
            "$swap_disp" "$ratio_disp" "$refl_disp" "$oom_disp" "$peak_disp"
        case "${ALLOCS[$i]}" in ''|*[!0-9]*) ;; *) tot_alloc=$((tot_alloc + ${ALLOCS[$i]})) ;; esac
    done
    printf -- "--------------------------------------------------------------------------------------------------------------\n"
    printf "TOTALS: alloc %s MB (%.1f GB) | real usage %s MB (%.1f GB) | events_max %s | oom_kill %s\n" \
        "$tot_alloc" "$(awk "BEGIN{printf \"%.1f\", $tot_alloc/1024}")" \
        "$tot_used" "$(awk "BEGIN{printf \"%.1f\", $tot_used/1024}")" "$tot_evmax" "$tot_oom"
    readme
}

render_delta(){
    local secs="$1"
    echo
    printf "=== Delta rates over %s s (per minute) — pressure is activity, not stock ===\n" "$secs"
    printf "%-4s %-18s %11s %10s %10s %11s %8s %11s %7s\n" \
        "ID" "Name" "Swap MiB/m" "Reflt/m" "pgscan/m" "pgsteal/m" "max/m" "oom_kill/m" "Refl%"
    printf -- "----------------------------------------------------------------------------------------------------\n"
    awk -v s="$secs" '
        FNR==NR { name[$1]=$2; next }
        FILENAME==ARGV[2] {
            sw1[$1]=$2; r1[$1]=$3; sc1[$1]=$5; st1[$1]=$6; mx1[$1]=$7; ok1[$1]=$8
            next
        }
        {
            if (!($1 in sw1)) next
            m = s/60
            printf "%-4s %-18s %11.2f %10.1f %10.1f %11.1f %8.1f %11.1f %7s\n",
                $1, (($1 in name) ? name[$1] : "-"),
                ($2-sw1[$1])/m/1048576, ($3-r1[$1])/m, ($5-sc1[$1])/m, ($6-st1[$1])/m,
                ($7-mx1[$1])/m, ($8-ok1[$1])/m,
                (($3+$4)>0 ? sprintf("%.0f%%", 100*$3/($3+$4)) : "-")
        }
    ' "$NAMESFILE" "$S1" "$S2"
    cat <<'EOF'

Verdict guide: pgscan/pgsteal and max/m at 0 mean the kernel is NOT reclaiming
=> no memory pressure, even if Swap sits at several MiB. Rising Swap MiB/m with
refaults is pressure; falling Swap MiB/m is warm-up/drainage after a limit cut.
EOF
}

# ---------------------------------------------------------------------------
if [ "$JSON" = "1" ]; then
    render_json
else
    render_table
    [ "$DELTA" -gt 0 ] && render_delta "$DELTA"
fi

if [ "$DELTA" -gt 0 ]; then
    rm -f "$S1" "$S2" "$NAMESFILE" 2>/dev/null || true
fi

exit 0
