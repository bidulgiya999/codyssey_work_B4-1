#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
umask 0007

app_home=/home/agent-admin/agent-app
port=15034
log_file=/var/log/agent-app/monitor.log
max_log_bytes=$((10 * 1024 * 1024))
max_archives=9
app_pattern='(^|/)agent-app-linux-(x86|arm64)([[:space:]]|$)'
app_pids=()

while IFS= read -r pid; do
    executable=$(readlink -- "/proc/$pid/exe" 2>/dev/null) || continue
    case "$executable" in
        "$app_home"/agent-app-linux-x86|"$app_home"/agent-app-linux-arm64)
            app_pids+=("$pid")
            ;;
    esac
done < <(pgrep -u "$EUID" -f "$app_pattern")

if (( ${#app_pids[@]} == 0 )); then
    printf '[FAIL] Agent process is not running.\n' >&2
    exit 1
fi

if ! listeners=$(ss -H -ltnp "sport = :$port"); then
    printf '[FAIL] Unable to inspect TCP listeners.\n' >&2
    exit 1
fi

agent_pid=
for pid in "${app_pids[@]}"; do
    if [[ $listeners == *"pid=$pid,"* ]]; then
        agent_pid=$pid
        break
    fi
done

if [[ -z $agent_pid ]]; then
    printf '[OK] Agent process found (PID(s): %s)\n' "${app_pids[*]}"
    printf '[FAIL] Agent is not listening on TCP %s.\n' "$port" >&2
    exit 1
fi
printf '[OK] Agent process (PID: %s)\n' "$agent_pid"
printf '[OK] Agent is listening on TCP %s.\n' "$port"

if ! ufw_status=$(sudo -n /usr/sbin/ufw status 2>/dev/null); then
    printf '[WARNING] Unable to verify UFW status.\n' >&2
elif [[ $ufw_status == 'Status: active'* ]]; then
    printf '[OK] UFW is active.\n'
else
    printf '[WARNING] UFW is not active.\n' >&2
fi

cpu_counters() {
    local label user nice system idle iowait irq softirq steal guest_fields
    read -r label user nice system idle iowait irq softirq steal guest_fields < /proc/stat
    printf '%s %s\n' "$((user + nice + system + idle + iowait + irq + softirq + steal))" \
        "$((idle + iowait))"
}

read -r total_before idle_before < <(cpu_counters)
sleep 1
read -r total_after idle_after < <(cpu_counters)
elapsed=$((total_after - total_before))
idle=$((idle_after - idle_before))
cpu=$(awk -v elapsed="$elapsed" -v idle="$idle" 'BEGIN {
    if (elapsed <= 0 || idle < 0 || idle > elapsed) exit 1
    printf "%.1f", 100 * (elapsed - idle) / elapsed
}')

mem=$(awk '
    $1 == "MemTotal:"     { total = $2 }
    $1 == "MemAvailable:" { available = $2; seen = 1 }
    END {
        if (total <= 0 || !seen) exit 1
        printf "%.1f", 100 * (total - available) / total
    }
' /proc/meminfo)

disk=$(df -P / | awk 'NR == 2 && $5 ~ /^[0-9]+%$/ { sub(/%$/, "", $5); print $5; found = 1 }
    END { if (!found) exit 1 }')

printf 'CPU: %s%%  MEM: %s%%  DISK_USED: %s%%\n' "$cpu" "$mem" "$disk"
awk -v cpu="$cpu" -v mem="$mem" -v disk="$disk" 'BEGIN {
    if (cpu > 20)  printf "[WARNING] CPU %.1f%% > 20%%\n", cpu
    if (mem > 10)  printf "[WARNING] MEM %.1f%% > 10%%\n", mem
    if (disk > 80) printf "[WARNING] DISK_USED %d%% > 80%%\n", disk
}' >&2

# Serialize rotation and append so overlapping runs cannot rotate the same file.
(
    flock -x 9
    printf -v timestamp '%(%Y-%m-%d %H:%M:%S)T' -1
    printf -v entry '[%s] PID:%s CPU:%s%% MEM:%s%% DISK_USED:%s%%' \
        "$timestamp" "$agent_pid" "$cpu" "$mem" "$disk"

    if [[ -f $log_file ]]; then
        log_bytes=$(stat -c %s -- "$log_file")
        if (( log_bytes + ${#entry} + 1 > max_log_bytes )); then
            for ((index = max_archives - 1; index >= 1; index--)); do
                if [[ -f $log_file.$index ]]; then
                    mv -fT -- "$log_file.$index" "$log_file.$((index + 1))"
                fi
            done
            mv -fT -- "$log_file" "$log_file.1"
        fi
    fi

    printf '%s\n' "$entry" >> "$log_file"
) 9>>"${log_file%/*}/.monitor.lock"

printf '[INFO] Log appended: %s\n' "$log_file"
