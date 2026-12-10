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
# 입력 — 실행 계정의 프로세스, 커널 카운터, 포트·디스크·UFW 명령의 결과다.
# 이유 — 프로세스와 소켓을 함께 보면 이름이 같은 다른 앱이나 포트 선점을 구분할 수 있다.
# 이유 — 서비스 검사 실패는 호출자에게 종료값으로 알린다. 자원 경고 때는 해당 시점의 수치가 필요해 측정을 계속한다.
# 이유 — cron으로 사람이 없어도 측정하고, 용량과 보관 수를 제한해 로그로 디스크가 차는 일을 막는다.
# 출력 — 검사와 경고는 콘솔에 표시하고 서비스 검사 통과 시 시각과 측정값을 파일에 남긴다.
#
set -euo pipefail  # 실패한 명령, 미정의 변수, 파이프 중간 실패를 드러내 잘못된 측정값이 쌓이는 것을 막는다.
export LC_ALL=C  # 언어와 숫자 형식을 고정해 UFW 상태와 사용률을 일관되게 읽는다.
umask 0007  # 새 로그와 잠금 파일에 기타 사용자(other) 권한을 주지 않는다.

# cron의 작업 디렉토리나 로그인 셸 환경에 의존하지 않도록 절대 경로를 사용한다.
# 이유: cron은 터미널과 다른 위치에서 실행할 수 있으므로 상대 경로를 쓰면 앱이나 로그를 찾지 못할 수 있다.
app_home=/home/agent-admin/agent-app  # 입력 — 배포 디렉토리다. PID 후보의 실행 경로를 이 위치와 비교한다.
port=15034  # 입력 — 앱이 연결을 받아야 하는 TCP 포트다.
log_file=/var/log/agent-app/monitor.log  # 입력 — 측정 행을 누적할 로그의 절대 경로다.
max_log_bytes=$((10 * 1024 * 1024))  # 입력 — 크기 한도 10 MiB를 10,485,760바이트로 계산한다.
max_archives=9  # 입력 — 이전 로그 9개와 현재 로그 1개를 보관한다.
app_pattern='(^|/)agent-app-linux-(x86|arm64)([[:space:]]|$)'  # 입력 — x86·ARM64 실행 파일을 찾고 이름 경계로 유사 이름을 걸러낸다.
app_pids=()  # 중간값 — 실제 경로를 확인한 프로세스의 PID만 모은다.

# pgrep으로 실행 계정의 후보 PID를 얻고, /proc의 실행 경로로 실제 배포 파일인지 확인한다.
# 이유: 이름만 검색하면 같은 이름의 다른 실행 파일을 앱으로 잘못 판단할 수 있다.
while IFS= read -r pid; do  # 입력 — pgrep이 반환한 PID를 한 줄씩 그대로 읽는다.
    executable=$(readlink -- "/proc/$pid/exe" 2>/dev/null) || continue  # 출력 — PID의 실제 실행 경로다. 검사 중 종료된 후보는 건너뛴다.
    case "$executable" in  # 입력 — 얻은 실제 경로를 배포 경로 후보와 비교한다.
        "$app_home"/agent-app-linux-x86|"$app_home"/agent-app-linux-arm64)
            app_pids+=("$pid")  # 출력 — 경로가 일치하는 PID를 후보 배열에 넣는다.
            ;;
    esac
done < <(pgrep -u "$EUID" -f "$app_pattern")  # 입력 — -u는 현재 실행 계정, -f는 전체 명령줄을 기준으로 PID를 찾는다.

# 프로세스가 없으면 서비스 상태 검사 실패로 처리하고 측정 로그를 남기기 전에 종료한다.
# 이유: 프로세스가 없다면 유효한 앱 PID를 기록할 수 없으므로 호출자가 실패를 알 수 있게 exit 1을 반환한다.
if (( ${#app_pids[@]} == 0 )); then  # 입력 — 실제 경로까지 확인한 후보가 하나라도 있는지 검사한다.
    printf '[FAIL] Agent process is not running.\n' >&2  # 출력 — 앱 프로세스가 없다는 원인을 표준 오류로 표시한다.
    exit 1  # 종료값 — 호출자에게 상태 검사 실패를 알리고 수집을 시작하기 전에 멈춘다.
fi

# 포트 번호와 리스너 PID를 함께 조회해 다른 프로그램이 포트를 열어 둔 경우를 걸러낸다.
# 이유: 앱 프로세스가 있어도 초기화가 덜 끝났을 수 있고, 다른 프로세스가 해당 포트를 선점할 수도 있다.
if ! listeners=$(ss -H -ltnp "sport = :$port"); then  # 출력 — 지정 TCP 포트의 리슨 행과 PID다. -H는 헤더를 생략한다.
    printf '[FAIL] Unable to inspect TCP listeners.\n' >&2  # 출력 — ss 호출이 실패해 리스너를 확인할 수 없음을 알린다.
    exit 1  # 종료값 — 포트 상태를 확인할 수 없어 실패로 종료한다.
fi

agent_pid=  # 중간값 — 리스너와 일치하는 앱 PID를 찾으면 저장한다.
for pid in "${app_pids[@]}"; do  # 입력 — 배포 경로를 확인한 후보 PID를 각각 검사한다.
    if [[ $listeners == *"pid=$pid,"* ]]; then  # 입력 — PID 뒤 쉼표까지 대조해 12와 123이 혼동되지 않게 한다.
        agent_pid=$pid  # 출력 — 실제 리슨 중인 앱 PID를 지정해 로그에도 사용한다.
        break  # 이유 — 일치하는 PID를 찾았으므로 검색을 끝낸다.
    fi
done

if [[ -z $agent_pid ]]; then  # 입력 — 지정 포트를 직접 연 앱 PID를 찾았는지 확인한다.
    printf '[OK] Agent process found (PID(s): %s)\n' "${app_pids[*]}"  # 출력 — 앱 프로세스 자체는 발견했음을 표시한다.
    printf '[FAIL] Agent is not listening on TCP %s.\n' "$port" >&2  # 출력 — 앱이 지정 포트를 열지 않았다는 원인을 표시한다.
    exit 1  # 종료값 — 포트 상태 검사 실패를 알린다.
fi
printf '[OK] Agent process (PID: %s)\n' "$agent_pid"  # 출력 — 프로세스 검사에 통과한 PID다.
printf '[OK] Agent is listening on TCP %s.\n' "$port"  # 출력 — 해당 앱 PID가 TCP 포트를 열고 있음을 확인했다는 뜻이다.

# cron에서 암호 입력 없이 UFW 상태만 조회한다. 조회 실패나 비활성 상태는 경고를 출력한다.
# 이유: cron에는 암호를 입력할 터미널이 없다. 방화벽 상태에 문제가 있어도 앱과 자원 상태는 계속 기록할 수 있다.
if ! ufw_status=$(sudo -n /usr/sbin/ufw status 2>/dev/null); then  # 입력 — sudo -n으로 암호를 묻지 않고 허용된 UFW 상태 명령을 실행한다.
    printf '[WARNING] Unable to verify UFW status.\n' >&2  # 출력 — UFW 상태를 읽지 못했지만 수집을 계속한다는 경고다.
elif [[ $ufw_status == 'Status: active'* ]]; then  # 입력 — UFW 결과가 Status: active로 시작하는지 비교한다.
    printf '[OK] UFW is active.\n'  # 출력 — 방화벽이 활성 상태임을 알린다.
else
    printf '[WARNING] UFW is not active.\n' >&2  # 출력 — 방화벽이 비활성이지만 수집은 계속한다는 경고다.
fi

# /proc/stat의 전체 CPU 카운터와 유휴 카운터를 읽는다. guest 값은 user·nice에
# 이미 포함되어 있으므로 합계에 다시 더하지 않는다.
# 이유: 중복된 guest 시간을 더하면 전체 CPU 시간의 분모가 부풀어 사용률 계산이 달라진다.
cpu_counters() {
    local label user nice system idle iowait irq softirq steal guest_fields  # 입력 필드 — 함수 안에서 사용할 /proc/stat의 카운터 이름을 선언한다.
    read -r label user nice system idle iowait irq softirq steal guest_fields < /proc/stat  # 입력 — 첫 cpu 행에서 전체 CPU의 누적 카운터를 읽는다.
    # 출력 — 전체 누적 시간과 유휴(idle+iowait) 누적 시간을 공백으로 구분해 돌려준다.
    printf '%s %s\n' "$((user + nice + system + idle + iowait + irq + softirq + steal))" \
        "$((idle + iowait))"
}

# 누적 카운터를 1초 간격으로 읽고, 관측 구간에서 유휴 시간(idle과 iowait)을 뺀 비율을 계산한다.
# 이유: 한 번 읽은 누적 값에는 부팅 이후 시간이 포함된다. 두 시점의 차이를 써야 이번 관측 구간의 사용률을 구할 수 있다.
read -r total_before idle_before < <(cpu_counters)  # 출력 — 관측 시작 시점의 전체·유휴 시간을 얻는다.
sleep 1  # 이유 — 1초 구간을 두고 실제 변화량을 측정한다.
read -r total_after idle_after < <(cpu_counters)  # 출력 — 관측 종료 시점의 전체·유휴 시간을 얻는다.
elapsed=$((total_after - total_before))  # 중간값 — 관측 구간의 전체 시간 변화량이다.
idle=$((idle_after - idle_before))  # 중간값 — 같은 구간의 유휴 시간 변화량이다.
# 입력 — 전체·유휴 변화량이다. 범위가 잘못됐으면 0으로 나누거나 잘못된 비율을 기록하지 않도록 실패한다.
# 출력 — 전체 변화량 중 유휴가 아닌 시간의 비율을 소수점 한 자리로 저장한다.
cpu=$(awk -v elapsed="$elapsed" -v idle="$idle" 'BEGIN {
    if (elapsed <= 0 || idle < 0 || idle > elapsed) exit 1
    printf "%.1f", 100 * (elapsed - idle) / elapsed
}')

# 회수 가능한 캐시 등을 반영한 MemAvailable을 전체 메모리에서 빼 사용률을 계산한다.
# 이유: 새 작업이 사용할 수 있는 메모리 여유를 추정할 때 당장 비어 있는 공간뿐 아니라 회수 가능한 공간도 고려해야 한다.
# 입력 — MemTotal과 MemAvailable을 찾는다. 필드가 없거나 전체가 0 이하면 계산을 중단한다.
# 출력 — (전체 − 가용) / 전체의 백분율을 소수점 한 자리로 저장한다.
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
# 입력 — df의 데이터 행 5번째 열을 검사한다. 숫자 뒤의 %를 떼면 임계값과 비교할 수 있다.
# 출력 — 루트 파일시스템의 사용률 숫자다. 유효한 행을 못 찾으면 실패로 처리한다.
disk=$(df -P / | awk 'NR == 2 && $5 ~ /^[0-9]+%$/ { sub(/%$/, "", $5); print $5; found = 1 }
    END { if (!found) exit 1 }')

printf 'CPU: %s%%  MEM: %s%%  DISK_USED: %s%%\n' "$cpu" "$mem" "$disk"  # 출력 — CPU·메모리·디스크 측정값을 퍼센트로 화면에 표시한다.
# 임계값 초과는 서비스 상태 검사와 구분한다. 경고 후에도 측정 로그를 남긴다.
# 이유: 순간적인 부하 상승만으로 앱 장애라고 판단하기 어렵다. 경고 시점의 수치까지 남겨 이후 추세를 분석할 수 있다.
# 입력 — CPU·메모리·디스크 사용률을 각각 20%, 10%, 80%와 비교한다.
# 출력 — 기준을 초과하면 자원별 경고를 표준 오류에 적고 기록은 이어간다.
awk -v cpu="$cpu" -v mem="$mem" -v disk="$disk" 'BEGIN {
    if (cpu > 20)  printf "[WARNING] CPU %.1f%% > 20%%\n", cpu
    if (mem > 10)  printf "[WARNING] MEM %.1f%% > 10%%\n", mem
    if (disk > 80) printf "[WARNING] DISK_USED %d%% > 80%%\n", disk
}' >&2

# flock으로 회전과 추가 기록을 잠가 여러 실행이 같은 로그를 동시에 바꾸지 않게 한다.
# 이유: cron 실행과 수동 실행이 겹치면 같은 파일을 동시에 옮기거나 중복 회전할 수 있다.
(
    flock -x 9  # 입력 — 파일 설명자 9에 연결된 잠금 파일에 배타 잠금을 얻는다.
    printf -v timestamp '%(%Y-%m-%d %H:%M:%S)T' -1  # 출력 — 현재 시각(-1)을 로그용 날짜·시간 형식으로 저장한다.
    # 출력 — 날짜·시간, PID와 사용률을 고정된 순서의 한 줄로 만든다.
    # 이유 — 일정한 필드 순서를 유지하면 이전 측정값과 비교하거나 나중에 집계하기 쉽다.
    printf -v entry '[%s] PID:%s CPU:%s%% MEM:%s%% DISK_USED:%s%%' \
        "$timestamp" "$agent_pid" "$cpu" "$mem" "$disk"

    # 🟥 새 로그 한 줄의 바이트 수까지 더한 뒤 10 MiB를 넘기기 전에 회전한다.
    # 이전 로그는 큰 번호부터 이동한다. 가장 오래된 .9는 다음 회전에서 교체된다.
    # 이유: 작은 번호부터 옮기면 아직 보관할 이전 파일을 덮어쓸 수 있다. .9에서 제한해 총 10개만 유지한다.
    if [[ -f $log_file ]]; then  # 입력 — 기존 로그 파일이 있을 때만 크기를 검사한다.
        log_bytes=$(stat -c %s -- "$log_file")  # 출력 — 기록 전 현재 로그의 크기를 바이트로 읽는다.
        if (( log_bytes + ${#entry} + 1 > max_log_bytes )); then  # 입력 — 새 행과 줄바꿈까지 쓰면 한도를 넘는지 검사한다.
            for ((index = max_archives - 1; index >= 1; index--)); do  # 이유 — 큰 번호부터 옮겨 아직 옮기지 않은 이전 로그를 보존한다.
                if [[ -f $log_file.$index ]]; then  # 입력 — 해당 번호의 보관 로그가 있는지 확인한다.
                    mv -fT -- "$log_file.$index" "$log_file.$((index + 1))"  # 출력 — 이전 로그 번호를 하나 올린다. 가장 오래된 .9는 교체된다.
                fi
            done
            mv -fT -- "$log_file" "$log_file.1"  # 출력 — 기존 현재 로그를 가장 최근 보관본인 .1로 옮긴다.
        fi
    fi

    # 🟥 기존 측정값을 유지하며 현재 로그 뒤에 새 기록을 추가한다.
    # 이유: >>를 사용해야 장애 직전 값과 이후 값을 같은 로그에서 시간순으로 비교할 수 있다.
    printf '%s\n' "$entry" >> "$log_file"  # 출력 — >>로 측정 한 줄을 추가하고 이전 내용을 보존한다.
) 9>>"${log_file%/*}/.monitor.lock"  # 입력 — 로그 폴더의 잠금 파일을 열어 파일 설명자 9에 연결한다.

printf '[INFO] Log appended: %s\n' "$log_file"  # 출력 — 기록을 마친 로그 경로를 화면에 표시한다.
