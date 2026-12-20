#!/bin/bash
#
# preflight.sh — Unified Proxmox health diagnostic for HP T630
# Location: .agents/skills/preflight/scripts/preflight.sh
#
# Modes:
#   --pre-change       Quick risk assessment before making changes (default)
#   --incident         Full forensics after a crash/reboot
#   --pre-update       Thermal & resource check before heavy updates
#   --target <ID>      Deep inspection of a specific CT/VM
#   --monitor          Continuous monitoring during operations
#   --log              Save output to /var/log/preflight_*.log
#
# Usage:
#   sudo ./preflight.sh [--mode] [--target ID] [--log] [--since "24h ago"]
#

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
SCRIPT_NAME="preflight"
SCRIPT_VERSION="2.0.0"

# Colors
C_RED='\033[0;31m'
C_GREEN='\033[0;32m'
C_YELLOW='\033[1;33m'
C_BLUE='\033[1;34m'
C_CYAN='\033[0;36m'
C_NC='\033[0m'

# Mode
MODE="pre-change"
TARGET=""
LOG_FLAG=0
SINCE=""
MONITOR_INTERVAL=30

# ---------------------------------------------------------------------------
# Argument Parsing
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --pre-change)     MODE="pre-change"; shift ;;
        --incident)       MODE="incident"; shift ;;
        --pre-update)     MODE="pre-update"; shift ;;
        --monitor)        MODE="monitor"; shift ;;
        --target)
            MODE="target"
            TARGET="${2:-}"
            shift 2
            ;;
        --log)            LOG_FLAG=1; shift ;;
        --since)
            SINCE="${2:-24 hours ago}"
            shift 2
            ;;
        --interval)
            MONITOR_INTERVAL="${2:-30}"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1"
            usage
            exit 1
            ;;
    esac
done

# Default since for incident mode
if [[ "$MODE" == "incident" && -z "$SINCE" ]]; then
    SINCE="48 hours ago"
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: sudo $0 [OPTIONS]

Proxmox health diagnostic for HP T630 (replaces preflight.sh)

Options:
  --pre-change          Quick risk assessment before changes (default)
  --incident            Full forensics after crash/reboot
  --pre-update          Thermal check before heavy updates
  --target <ID>         Deep inspection of CT/VM
  --monitor             Continuous monitoring
  --log                 Save output to /var/log/preflight_*.log
  --since "TIME"        Time window for log analysis (default: 24h)
  --interval <SEC>      Monitoring interval in seconds (default: 30)
  -h, --help            Show this help

Examples:
  sudo $0                          # Quick pre-change check
  sudo $0 --incident               # Post-crash forensics
  sudo $0 --pre-update             # Before HA OS update
  sudo $0 --target 106             # Inspect HA VM
  sudo $0 --monitor --interval 60  # Watch during update
EOF
}

header() {
    echo -e "${C_BLUE}=================================================${C_NC}"
    echo -e "${C_BLUE}  $1${C_NC}"
    echo -e "${C_BLUE}=================================================${C_NC}"
}

section() {
    echo -e "\n${C_YELLOW}[ $1 ]${C_NC}"
}

subsection() {
    echo -e "${C_CYAN}--- $1 ---${C_NC}"
}

ok()     { echo -e "${C_GREEN}  [OK]   $1${C_NC}"; }
warn()   { echo -e "${C_YELLOW}  [WARN] $1${C_NC}"; }
crit()   { echo -e "${C_RED}  [CRIT] $1${C_NC}"; }
info()   { echo -e "  [INFO] $1"; }

indent() { sed 's/^/    /'; }

# ---------------------------------------------------------------------------
# Core Checks (used by all modes)
# ---------------------------------------------------------------------------

check_root() {
    if [[ $EUID -ne 0 ]]; then
        crit "This script must run as root or with sudo."
        exit 1
    fi
}

check_system_overview() {
    section "System Overview"
    echo "  Hostname: $(hostname)"
    echo "  Proxmox:  $(pveversion 2>/dev/null || echo 'N/A')"
    echo "  Uptime:   $(uptime -p)"
    echo "  Mode:     ${MODE}"
    echo "  Time:     $(date)"
}

check_cpu_load() {
    section "CPU & Load"
    local load1 load5 load15 cpus load_per_core
    load1=$(cut -d' ' -f1 /proc/loadavg)
    load5=$(cut -d' ' -f2 /proc/loadavg)
    load15=$(cut -d' ' -f3 /proc/loadavg)
    cpus=$(nproc)
    load_per_core=$(awk "BEGIN {printf \"%.2f\", $load1 / $cpus}")

    echo "  Load:  $load1 (1m) / $load5 (5m) / $load15 (15m)"
    echo "  Cores: $cpus"

    if awk "BEGIN {exit !($load_per_core > 2.0)}"; then
        crit "Load per core very high: $load_per_core"
    elif awk "BEGIN {exit !($load_per_core > 1.0)}"; then
        warn "Load per core elevated: $load_per_core"
    else
        ok "Load normal: $load_per_core per core"
    fi
}

check_memory() {
    section "Memory"
    free -h | indent

    local mem_total mem_used mem_avail mem_pct swap_used
    mem_total=$(free -m | awk '/^Mem:/{print $2}')
    mem_used=$(free -m | awk '/^Mem:/{print $3}')
    mem_avail=$(free -m | awk '/^Mem:/{print $7}')
    mem_pct=$(awk "BEGIN {printf \"%.1f\", $mem_used / $mem_total * 100}")
    swap_used=$(free -m | awk '/^Swap:/{print $3}')

    if [[ "$mem_avail" -lt 500 ]]; then
        crit "Very low available memory: ${mem_avail}MB"
    elif [[ "$mem_avail" -lt 1024 ]]; then
        warn "Low available memory: ${mem_avail}MB"
    else
        ok "Memory OK (${mem_avail}MB available, ${mem_pct}% used)"
    fi

    if [[ "$swap_used" -gt 100 ]]; then
        warn "Swap in use: ${swap_used}MB"
    else
        ok "Swap minimal: ${swap_used}MB"
    fi
}

check_storage() {
    section "Storage"
    subsection "Proxmox Storage"
    pvesm status 2>/dev/null | indent || echo "    N/A"

    subsection "ZFS Pools"
    if command -v zpool &>/dev/null; then
        zpool list -H -o name,health,size,alloc,free,cap 2>/dev/null | while read -r name health size alloc free cap; do
            echo "  $name: $health (used: $cap%)"
            if [[ "$health" != "ONLINE" ]]; then
                crit "Pool $name is $health!"
            fi
        done
        echo ""
        zpool status -x 2>/dev/null | indent || true
    else
        warn "zpool not found"
    fi

    subsection "Disk Usage (Host)"
    df -h / /var/lib/vz /mnt/backups 2>/dev/null | indent || true
}

check_smart() {
    section "SMART / SSD Health"
    for disk in $(lsblk -nd -o NAME,TYPE 2>/dev/null | awk '$2=="disk"{print $1}' | grep -v '^zd'); do
        local result
        result=$(smartctl -H /dev/$disk 2>/dev/null | grep -E "test result|Health Status" | awk -F': ' '{print $2}' || echo "Not Supported")
        echo "  /dev/$disk: $result"
        if [[ "$result" != "PASSED" && "$result" != "Not Supported" ]]; then
            crit "SMART failure on /dev/$disk: $result"
        fi
    done
}

check_thermal() {
    section "Temperatures (T630 Critical)"

    if command -v sensors &>/dev/null; then
        sensors 2>/dev/null | indent || echo "    sensors command failed"

        local cpu_temp
        cpu_temp=$(sensors -j 2>/dev/null | jq -r '.. | objects | ."Tctl"? // empty | ."temp1_input" // empty' | head -n1)
        if [[ -n "$cpu_temp" ]]; then
            local cpu_temp_int=${cpu_temp%.*}
            if [[ "$cpu_temp_int" -gt 80 ]]; then
                crit "CPU temperature very high: ${cpu_temp}°C"
            elif [[ "$cpu_temp_int" -gt 65 ]]; then
                warn "CPU temperature elevated: ${cpu_temp}°C"
            else
                ok "CPU temperature OK: ${cpu_temp}°C"
            fi
        fi
    else
        warn "sensors not installed"
    fi

    for zone in /sys/class/thermal/thermal_zone*/temp; do
        if [[ -f "$zone" ]]; then
            local temp temp_c zone_name
            temp=$(cat "$zone" 2>/dev/null)
            if [[ -n "$temp" ]]; then
                temp_c=$((temp / 1000))
                zone_name=$(basename "$zone")
                echo "  $zone_name: ${temp_c}°C"
                if [[ "$temp_c" -gt 90 ]]; then
                    crit "Thermal zone $zone_name very hot: ${temp_c}°C"
                fi
            fi
        fi
    done
}

check_guests() {
    section "Proxmox Guests"
    subsection "Containers"
    pct list 2>/dev/null | indent || echo "    N/A"

    subsection "Virtual Machines"
    qm list 2>/dev/null | indent || echo "    N/A"

    local stopped_critical
    stopped_critical=$(pct list 2>/dev/null | awk '$2 == "stopped" && ($1 == 103 || $1 == 104) {print $1}')
    if [[ -n "$stopped_critical" ]]; then
        crit "Critical containers stopped: $stopped_critical"
    else
        ok "All critical containers (103, 104) running"
    fi
}

check_backups() {
    section "Backup Status"
    subsection "Recent vzdump tasks"
    if [[ -f /var/log/pve/tasks/index ]]; then
        grep "vzdump:" /var/log/pve/tasks/index | tail -n 5 | \
            perl -F: -lane 'my $t = scalar localtime hex $F[4]; my ($end, @msg) = split(" ", $F[8]); my $m = join(" ", @msg); print "  [$t] Target: " . ($F[6] || "All") . " -> Status: $m"' \
            || info "No recent backups found."
    else
        warn "PVE task index not found"
    fi
}

check_packages() {
    section "Package Updates"
    local upgrades
    upgrades=$(apt list --upgradable 2>/dev/null | grep -v "Listing..." | wc -l)
    if [[ "$upgrades" -gt 0 ]]; then
        warn "$upgrades packages can be upgraded"
    else
        ok "System packages are up to date"
    fi
}

check_kernel_errors() {
    section "Kernel & Driver Errors"
    echo "  Running Kernel: $(uname -r)"
    subsection "Recent dmesg (err/warn)"
    dmesg -T --level=err,warn 2>/dev/null | tail -n 5 | indent || echo "    None detected recently."
}

check_journal() {
    local since="${1:-24 hours ago}"
    section "Journal Analysis (since: $since)"

    subsection "ERROR-level entries"
    local errors
    errors=$(journalctl --since "$since" --priority=err --no-pager 2>/dev/null | tail -n 15 || true)
    if [[ -n "$errors" ]]; then
        echo "$errors" | indent
    else
        ok "No ERROR entries"
    fi

    subsection "OOM / Kill events"
    local oom
    oom=$(journalctl --since "$since" --no-pager 2>/dev/null | grep -iE "oom|out of memory|killed process" | tail -n 8 || true)
    if [[ -n "$oom" ]]; then
        echo "$oom" | indent
    else
        ok "No OOM events"
    fi

    subsection "Reboot / Shutdown"
    local reboots
    reboots=$(journalctl --since "$since" --no-pager 2>/dev/null | grep -iE "reboot|shutdown|poweroff" | tail -n 8 || true)
    if [[ -n "$reboots" ]]; then
        echo "$reboots" | indent
    else
        ok "No reboot/shutdown events"
    fi

    subsection "Thermal / Hardware"
    local thermal
    thermal=$(journalctl --since "$since" --no-pager 2>/dev/null | grep -iE "thermal|temperature|hardware error|machine check" | tail -n 8 || true)
    if [[ -n "$thermal" ]]; then
        echo "$thermal" | indent
    else
        ok "No thermal/hardware events"
    fi

    subsection "ZFS / txg_sync hangs"
    local zfs_hang
    zfs_hang=$(journalctl --since "$since" --no-pager 2>/dev/null | grep -iE "txg_sync|blocked for more than|zfs" | tail -n 8 || true)
    if [[ -n "$zfs_hang" ]]; then
        warn "ZFS-related events found:"
        echo "$zfs_hang" | indent
    else
        ok "No ZFS hang events"
    fi
}

check_ups() {
    section "UPS Status"
    if command -v upsc &>/dev/null; then
        local ups_name
        ups_name=$(upsc -l 2>/dev/null | head -n1)
        if [[ -n "$ups_name" ]]; then
            upsc "$ups_name" 2>/dev/null | grep -E "ups.status|battery.charge|input.voltage|ups.load" | indent || echo "    Could not query UPS"
        else
            info "No UPS configured in NUT"
        fi
    else
        info "NUT (upsc) not installed"
    fi
}

check_t630_specific() {
    section "T630-Specific Checks"

    local aspm_policy governor
    aspm_policy=$(cat /sys/module/pcie_aspm/parameters/policy 2>/dev/null || echo "unknown")
    echo "  ASPM Policy: $aspm_policy"
    if [[ "$aspm_policy" != *"powersave"* && "$aspm_policy" != *"[powersave]"* ]]; then
        warn "ASPM policy is '$aspm_policy' (should be powersave)"
        info "Fix: echo powersave > /sys/module/pcie_aspm/parameters/policy"
    else
        ok "ASPM policy is powersave"
    fi

    governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "unknown")
    echo "  CPU Governor: $governor"
    if [[ "$governor" == "performance" ]]; then
        warn "CPU governor is 'performance' — may cause higher temperatures"
    fi

    # Check VM 106 throttle
    if qm status 106 &>/dev/null; then
        local throttle
        throttle=$(qm config 106 2>/dev/null | grep -E "mbps_wr|iops_wr" || true)
        if [[ -n "$throttle" ]]; then
            ok "VM 106 has write throttling:"
            echo "$throttle" | indent
        else
            warn "VM 106 has NO write throttling applied"
        fi
    fi
}

check_target() {
    local id="$1"
    section "Target Inspection: $id"

    if pct status "$id" &>/dev/null; then
        echo "  Type: LXC Container"
        echo "  Status: $(pct status $id)"
        subsection "Disk Free Space (inside CT)"
        pct exec "$id" -- df -h / 2>/dev/null | indent || echo "    Unable to fetch"
        subsection "Recent Error Logs (inside CT)"
        pct exec "$id" -- journalctl -p 3 -xb -n 10 --no-pager 2>/dev/null | indent || echo "    Unable to fetch"
        subsection "CT Config"
        pct config "$id" 2>/dev/null | grep -E "mp0|rootfs|memory|cores" | indent || true
    elif qm status "$id" &>/dev/null; then
        echo "  Type: QEMU VM"
        echo "  Status: $(qm status $id)"
        subsection "VM Config"
        qm config "$id" 2>/dev/null | grep -E "memory|cores|scsi|ide|net" | indent || true
        subsection "Guest Agent"
        qm guest cmd "$id" get-osinfo 2>/dev/null | indent || echo "    Guest agent not available"
    else
        crit "Target $id is not a valid/running guest"
    fi
}

check_pve_tasks() {
    local since_mins="${1:-2880}" # 48h default
    section "Recent PVE Tasks"
    find /var/log/pve/tasks -type f -mmin -$since_mins 2>/dev/null | sort -r | head -n 15 | while read -r taskfile; do
        local task_time task_name
        task_time=$(stat -c %y "$taskfile" 2>/dev/null | cut -d'.' -f1)
        task_name=$(basename "$taskfile")
        echo "  $task_time - $task_name"
    done
}

# ---------------------------------------------------------------------------
# Mode Runners
# ---------------------------------------------------------------------------

run_pre_change() {
    header "PVE HEALTH CHECK — Pre-Change Assessment"
    check_system_overview
    check_cpu_load
    check_memory
    check_storage
    check_smart
    check_guests
    check_backups
    check_packages
    check_kernel_errors
    check_t630_specific

    section "Go / No-Go Recommendation"
    # Simple heuristic
    local load1 mem_avail issues=0
    load1=$(cut -d' ' -f1 /proc/loadavg)
    mem_avail=$(free -m | awk '/^Mem:/{print $7}')

    if awk "BEGIN {exit !($load1 > 3.0)}"; then
        crit "High load ($load1). Consider waiting."
        ((issues++))
    fi
    if [[ "$mem_avail" -lt 512 ]]; then
        crit "Low memory (${mem_avail}MB). Risk of OOM."
        ((issues++))
    fi

    if [[ "$issues" -eq 0 ]]; then
        ok "System looks healthy for changes. Proceed with caution."
    else
        warn "$issues blocker(s) found. Review above before making changes."
    fi
}

run_incident() {
    header "PVE HEALTH CHECK — Incident Forensics"
    check_system_overview
    check_cpu_load
    check_memory
    check_storage
    check_smart
    check_thermal
    check_guests

    section "System Timeline"
    echo "  last -x (recent boots/shutdowns):"
    last -x | head -n 10 | indent

    check_journal "${SINCE}"
    check_pve_tasks 2880
    check_kernel_errors
    check_t630_specific
    check_ups

    section "T630 Incident Notes"
    info "Thermal trips (>100°C SoC or SSD) cause hard reboots without logs."
    info "Check if ASPM=powersave and VM 106 has write throttling."
    info "If crash during HA update: consider --pre-update mode before next update."
}

run_pre_update() {
    header "PVE HEALTH CHECK — Pre-Update Thermal Assessment"
    check_system_overview
    check_cpu_load
    check_memory
    check_thermal
    check_storage
    check_smart
    check_t630_specific
    check_ups
    check_backups

    section "Pre-Update Recommendations"
    local aspm_policy governor load1
    aspm_policy=$(cat /sys/module/pcie_aspm/parameters/policy 2>/dev/null || echo "unknown")
    governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "unknown")
    load1=$(cut -d' ' -f1 /proc/loadavg)

    if [[ "$aspm_policy" != *"powersave"* ]]; then
        warn "ASPM not powersave. Run: echo powersave > /sys/module/pcie_aspm/parameters/policy"
    fi
    if [[ "$governor" != "powersave" ]]; then
        warn "CPU governor is '$governor'. Consider: cpupower frequency-set -g powersave"
    fi
    if awk "BEGIN {exit !($load1 > 1.5)}"; then
        warn "Load is $load1. Wait for lower load before update."
    fi

    ok "Pre-update checklist complete. See warnings above."
}

run_target() {
    header "PVE HEALTH CHECK — Target Inspection"
    check_system_overview
    check_target "$TARGET"
    check_t630_specific
}

run_monitor() {
    header "PVE HEALTH CHECK — Continuous Monitoring"
    echo "  Interval: ${MONITOR_INTERVAL}s"
    echo "  Press Ctrl+C to stop"
    echo ""

    local start_time
    start_time=$(date +%s)

    while true; do
        local now cpu_temp load1 mem_avail
        now=$(date '+%H:%M:%S')
        load1=$(cut -d' ' -f1 /proc/loadavg)
        mem_avail=$(free -m | awk '/^Mem:/{print $7}')

        # Get CPU temp if possible
        cpu_temp="N/A"
        if command -v sensors &>/dev/null; then
            cpu_temp=$(sensors -j 2>/dev/null | jq -r '.. | objects | ."Tctl"? // empty | ."temp1_input" // empty' | head -n1)
            cpu_temp="${cpu_temp:-N/A}°C"
        fi

        printf "  [%s] Load: %.2f | Mem: %dMB free | CPU: %s\n" "$now" "$load1" "$mem_avail" "$cpu_temp"

        # Alarms
        if awk "BEGIN {exit !($load1 > 3.0)}"; then
            crit "LOAD ALARM: $load1"
        fi
        if [[ "$mem_avail" -lt 300 ]]; then
            crit "MEMORY ALARM: ${mem_avail}MB free"
        fi
        if [[ "$cpu_temp" != "N/A" ]]; then
            local temp_num=${cpu_temp%°C}
            if awk "BEGIN {exit !($temp_num > 85)}"; then
                crit "THERMAL ALARM: $cpu_temp"
            fi
        fi

        # Check for new critical journal entries since start
        local new_errors
        new_errors=$(journalctl --since "@${start_time}" --priority=crit --no-pager 2>/dev/null | tail -n 3 || true)
        if [[ -n "$new_errors" ]]; then
            crit "New CRITICAL journal entries:"
            echo "$new_errors" | indent
        fi

        sleep "$MONITOR_INTERVAL"
    done
}

# ---------------------------------------------------------------------------
# Log wrapper
# ---------------------------------------------------------------------------
if [[ "$LOG_FLAG" -eq 1 ]]; then
    LOGFILE="/var/log/${SCRIPT_NAME}_$(date +%F_%H-%M-%S).log"
    echo -e "${C_BLUE}[Logging to $LOGFILE]${C_NC}"
    "$0" "${@/--log/}" | tee "$LOGFILE"
    echo -e "\n${C_BLUE}[Log saved to: $LOGFILE]${C_NC}"
    exit 0
fi

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
check_root

case "$MODE" in
    pre-change)   run_pre_change ;;
    incident)     run_incident ;;
    pre-update)   run_pre_update ;;
    target)       run_target ;;
    monitor)      run_monitor ;;
    *)
        echo "Unknown mode: $MODE"
        usage
        exit 1
        ;;
esac

header "Check Complete"
