#!/usr/bin/env bash
#
# 코디세이 B4-1 모니터링 자동화 스크립트
# 제공된 Agent 앱이 동작하는지 확인하고, 장애 분석에 필요한 자원 사용량을 기록한다.
# 앱 프로세스와 TCP 15034 리스너의 PID를 대조한다. 앱이 중지됐거나
# 해당 포트를 리슨하지 않으면 종료 코드 1을 반환한다.
# UFW 상태와 CPU·메모리·루트 디스크 사용률을 확인한다. 방화벽 비활성이나
# 사용률 임계값 초과는 경고를 출력한 뒤 측정과 기록을 계속한다.
# agent-admin의 cron에서 매분 실행하며, /var/log/agent-app/monitor.log에
# 시간·PID·사용률을 추가한다. 10 MiB 기준으로 회전해 현재 로그를 포함해
# 최대 10개를 보관한다.
# 이유: 장애가 난 뒤에도 앱이 응답을 받을 준비가 됐는지와 자원 사용량의 변화를 확인하기 위해서다.
#
set -euo pipefail
export LC_ALL=C
umask 0007

# cron의 작업 디렉토리나 로그인 셸 환경에 의존하지 않도록 절대 경로를 사용한다.
# 이유: cron은 터미널과 다른 위치에서 실행할 수 있으므로 상대 경로를 쓰면 앱이나 로그를 찾지 못할 수 있다.
app_home=/home/agent-admin/agent-app
port=15034
log_file=/var/log/agent-app/monitor.log
max_log_bytes=$((10 * 1024 * 1024))
max_archives=9
app_pattern='(^|/)agent-app-linux-(x86|arm64)([[:space:]]|$)'
app_pids=()

# pgrep으로 실행 계정의 후보 PID를 얻고, /proc의 실행 경로로 실제 배포 파일인지 확인한다.
# 이유: 이름만 검색하면 같은 이름의 다른 실행 파일을 앱으로 잘못 판단할 수 있다.
while IFS= read -r pid; do
    executable=$(readlink -- "/proc/$pid/exe" 2>/dev/null) || continue
    case "$executable" in
        "$app_home"/agent-app-linux-x86|"$app_home"/agent-app-linux-arm64)
            app_pids+=("$pid")
            ;;
    esac
done < <(pgrep -u "$EUID" -f "$app_pattern")

# 프로세스가 없으면 서비스 상태 검사 실패로 처리하고 측정 로그를 남기기 전에 종료한다.
# 이유: 프로세스가 없다면 유효한 앱 PID를 기록할 수 없으므로 호출자가 실패를 알 수 있게 exit 1을 반환한다.
if (( ${#app_pids[@]} == 0 )); then
    printf '[FAIL] Agent process is not running.\n' >&2
    exit 1
fi

# 포트 번호와 리스너 PID를 함께 조회해 다른 프로그램이 포트를 열어 둔 경우를 걸러낸다.
# 이유: 앱 프로세스가 있어도 초기화가 덜 끝났을 수 있고, 다른 프로세스가 해당 포트를 선점할 수도 있다.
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

# cron에서 암호 입력 없이 UFW 상태만 조회한다. 조회 실패나 비활성 상태는 경고를 출력한다.
# 이유: cron에는 암호를 입력할 터미널이 없다. 방화벽 상태에 문제가 있어도 앱과 자원 상태는 계속 기록할 수 있다.
if ! ufw_status=$(sudo -n /usr/sbin/ufw status 2>/dev/null); then
    printf '[WARNING] Unable to verify UFW status.\n' >&2
elif [[ $ufw_status == 'Status: active'* ]]; then
    printf '[OK] UFW is active.\n'
else
    printf '[WARNING] UFW is not active.\n' >&2
fi

# /proc/stat의 전체 CPU 카운터와 유휴 카운터를 읽는다. guest 값은 user·nice에
# 이미 포함되어 있으므로 합계에 다시 더하지 않는다.
# 이유: 중복된 guest 시간을 더하면 전체 CPU 시간의 분모가 부풀어 사용률 계산이 달라진다.
cpu_counters() {
    local label user nice system idle iowait irq softirq steal guest_fields
    read -r label user nice system idle iowait irq softirq steal guest_fields < /proc/stat
    printf '%s %s\n' "$((user + nice + system + idle + iowait + irq + softirq + steal))" \
        "$((idle + iowait))"
}

# 누적 카운터를 1초 간격으로 읽고, 관측 구간에서 유휴 시간(idle과 iowait)을 뺀 비율을 계산한다.
# 이유: 한 번 읽은 누적 값에는 부팅 이후 시간이 포함된다. 두 시점의 차이를 써야 이번 관측 구간의 사용률을 구할 수 있다.
read -r total_before idle_before < <(cpu_counters)
sleep 1
read -r total_after idle_after < <(cpu_counters)
elapsed=$((total_after - total_before))
idle=$((idle_after - idle_before))
cpu=$(awk -v elapsed="$elapsed" -v idle="$idle" 'BEGIN {
    if (elapsed <= 0 || idle < 0 || idle > elapsed) exit 1
    printf "%.1f", 100 * (elapsed - idle) / elapsed
}')

# 회수 가능한 캐시 등을 반영한 MemAvailable을 전체 메모리에서 빼 사용률을 계산한다.
# 이유: 새 작업이 사용할 수 있는 메모리 여유를 추정할 때 당장 비어 있는 공간뿐 아니라 회수 가능한 공간도 고려해야 한다.
mem=$(awk '
    $1 == "MemTotal:"     { total = $2 }
    $1 == "MemAvailable:" { available = $2; seen = 1 }
    END {
        if (total <= 0 || !seen) exit 1
        printf "%.1f", 100 * (total - available) / total
    }
' /proc/meminfo)

# df -P /에서 루트 파일시스템의 사용률만 읽어 숫자로 정리한다.
# 이유: /를 지정하면 다른 마운트가 섞이지 않고, POSIX 형식이면 스크립트가 사용률 열을 일정한 위치에서 읽을 수 있다.
disk=$(df -P / | awk 'NR == 2 && $5 ~ /^[0-9]+%$/ { sub(/%$/, "", $5); print $5; found = 1 }
    END { if (!found) exit 1 }')

printf 'CPU: %s%%  MEM: %s%%  DISK_USED: %s%%\n' "$cpu" "$mem" "$disk"
# 임계값 초과는 서비스 상태 검사와 구분한다. 경고 후에도 측정 로그를 남긴다.
# 이유: 순간적인 부하 상승만으로 앱 장애라고 판단하기 어렵다. 경고 시점의 수치까지 남겨 이후 추세를 분석할 수 있다.
awk -v cpu="$cpu" -v mem="$mem" -v disk="$disk" 'BEGIN {
    if (cpu > 20)  printf "[WARNING] CPU %.1f%% > 20%%\n", cpu
    if (mem > 10)  printf "[WARNING] MEM %.1f%% > 10%%\n", mem
    if (disk > 80) printf "[WARNING] DISK_USED %d%% > 80%%\n", disk
}' >&2

# flock으로 회전과 추가 기록을 잠가 여러 실행이 같은 로그를 동시에 바꾸지 않게 한다.
# 이유: cron 실행과 수동 실행이 겹치면 같은 파일을 동시에 옮기거나 중복 회전할 수 있다.
(
    flock -x 9
    printf -v timestamp '%(%Y-%m-%d %H:%M:%S)T' -1
    printf -v entry '[%s] PID:%s CPU:%s%% MEM:%s%% DISK_USED:%s%%' \
        "$timestamp" "$agent_pid" "$cpu" "$mem" "$disk"

    # 새 로그 한 줄의 바이트 수까지 더한 뒤 10 MiB를 넘기기 전에 회전한다.
    # 이전 로그는 큰 번호부터 이동한다. 가장 오래된 .9는 다음 회전에서 교체된다.
    # 이유: 작은 번호부터 옮기면 아직 보관할 이전 파일을 덮어쓸 수 있다. .9에서 제한해 총 10개만 유지한다.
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

    # 기존 측정값을 유지하며 현재 로그 뒤에 새 기록을 추가한다.
    # 이유: >>를 사용해야 장애 직전 값과 이후 값을 같은 로그에서 시간순으로 비교할 수 있다.
    printf '%s\n' "$entry" >> "$log_file"
) 9>>"${log_file%/*}/.monitor.lock"

printf '[INFO] Log appended: %s\n' "$log_file"
