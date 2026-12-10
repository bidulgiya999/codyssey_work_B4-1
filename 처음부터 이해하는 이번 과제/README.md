# 처음부터 이해하는 이번 과제

서버 운영을 처음 해보는 사람을 위한 코디세이 B4-1 실습 안내다. 단계마다 증빙 링크를 누르면 GitHub가 수행 내역서의 해당 줄을 강조한다. `🟥`는 관련 범위의 첫 줄이다.

## 1. 왜 이 과제를 하나요?

서버에서 장애가 발생하면 앱이 꺼졌는지, 연결을 받을 포트가 열리지 않았는지, 자원이 부족했는지부터 확인한다. 장애 이후의 화면만 보면 문제가 생기기 전 상태를 알기 어렵다. 이 과제에서는 앱을 배포한 뒤 상태를 매분 확인하고, 결과를 저장해 장애 전후를 비교할 수 있게 했다.

제공된 `agent-app-linux-x86`은 감시 대상이고, 우리가 작성한 `monitor.sh`는 앱과 서버 상태를 검사해 기록하는 Bash 스크립트다. [실제 상태 확인과 기록 예시](https://github.com/bidulgiya999/codyssey_work_B4-1/blob/ca2e7ed2bb983a4978b2d3ad9bbe807d533e4228/verification.txt#L160-L179)

## 2. Windows에서 Ubuntu 실습 환경 열기

Windows PowerShell에서 `wsl -d Ubuntu-22.04`로 Ubuntu를 열었다. WSL 2는 Windows에서 리눅스를 실행하는 기능이다. `sudo`, `ss`, `chmod` 같은 실습 명령은 Ubuntu 터미널에 입력했다. Ubuntu에서 `systemd`가 동작함을 확인했으므로 `systemctl`로 SSH와 cron 서비스를 관리할 수 있었다. [Ubuntu 버전과 systemd 출력](https://github.com/bidulgiya999/codyssey_work_B4-1/blob/ca2e7ed2bb983a4978b2d3ad9bbe807d533e4228/verification.txt#L19-L24)

## 3. 네트워크와 파일에 대한 접근 정하기

- **네트워크.** UFW에서 들어오는 연결을 기본 차단하고 TCP `20022`(SSH)와 `15034`(앱)만 허용했다. `PermitRootLogin no`로 최고 권한 계정의 직접 SSH 로그인을 막았다. `sshd -T`로 적용 설정을, `ss`로 실제 리슨 상태를 확인했다. [SSH 설정과 리슨 확인](https://github.com/bidulgiya999/codyssey_work_B4-1/blob/ca2e7ed2bb983a4978b2d3ad9bbe807d533e4228/verification.txt#L27-L42) · [UFW 활성화와 허용 규칙](https://github.com/bidulgiya999/codyssey_work_B4-1/blob/ca2e7ed2bb983a4978b2d3ad9bbe807d533e4228/verification.txt#L44-L57)
- **파일.** `agent-admin`은 운영과 cron, `agent-dev`는 스크립트 작성, `agent-test`는 QA를 맡았다. 세 계정은 `agent-common`으로 업로드 폴더를 공유하고, 운영·개발 계정만 `agent-core`로 키와 로그에 접근한다. `id`와 `getfacl`로 설정을 확인하고, QA 계정의 실제 접근도 시험했다. [계정·그룹·ACL 검증](https://github.com/bidulgiya999/codyssey_work_B4-1/blob/ca2e7ed2bb983a4978b2d3ad9bbe807d533e4228/verification.txt#L60-L119)

## 4. 앱을 배포하고 시작 상태 확인하기

다운로드한 실행 파일을 Ubuntu에 복사하고, `agent-admin`으로 실행했다. 앱에 사용할 포트와 업로드·키·로그 경로를 환경 변수로 전달했다. 제공 바이너리는 `AGENT_KEY_PATH`에 지정한 디렉토리 안에서 `secret.key`를 찾는다.

**5개 `[OK]`와 `Agent READY`**는 앱이 계정·환경 변수·키 파일·포트·로그 권한 검사를 마쳤다는 증거다. **`0.0.0.0:15034 LISTEN`**은 Ubuntu에서 앱이 해당 TCP 포트의 연결을 실제로 기다린다는 증거다. [부팅 5단계와 15034 리슨](https://github.com/bidulgiya999/codyssey_work_B4-1/blob/ca2e7ed2bb983a4978b2d3ad9bbe807d533e4228/verification.txt#L123-L157)

## 5. Bash로 앱 상태와 자원 사용량 검사하기

`pgrep`으로 앱 프로세스 후보를 찾고 `/proc/PID/exe`로 실제 실행 경로를 확인했다. `ss`에서 TCP `15034`를 리슨하는 PID를 읽어 앱의 PID와 대조했다. 이 과정을 거치면 앱이 실행 중인 상태와 서비스 포트까지 열린 상태를 구분할 수 있다.

프로세스가 없거나 앱이 지정 포트를 열지 않으면 `exit 1`로 종료한다. 상태 검사를 통과하면 UFW 상태와 CPU·메모리·디스크 사용률을 확인한다. 방화벽 비활성이나 임계값 초과는 경고를 출력하고 측정을 이어간다. 실제로 메모리 `11.1%` 경고 이후 측정값이 기록되고 `exit=0`이 나왔고, 앱을 끄거나 검사 포트를 바꿔 시험했을 때는 `exit=1`이 나왔다. [정상 종료와 경고 기록](https://github.com/bidulgiya999/codyssey_work_B4-1/blob/ca2e7ed2bb983a4978b2d3ad9bbe807d533e4228/verification.txt#L160-L179) · [포트와 프로세스 장애 시험](https://github.com/bidulgiya999/codyssey_work_B4-1/blob/ca2e7ed2bb983a4978b2d3ad9bbe807d533e4228/verification.txt#L182-L195)

CPU는 `/proc/stat`을 1초 간격으로 비교하고, 메모리는 `/proc/meminfo`의 전체·가용 메모리로 계산한다. 디스크는 `df -P /`에서 루트 파일시스템의 사용률을 읽는다. 같은 기준으로 측정한 값을 시간순으로 남겨 상태 변화를 추적한다.

## 6. 매분 기록하고 로그 용량 제한하기

- **cron 자동 실행.** `agent-admin`의 crontab에 `* * * * *`로 매분 실행을 등록했다. cron 저널에서 호출을 확인하고, 수동으로 스크립트를 실행하지 않은 채 70초를 기다렸다. `monitor.log`가 2줄에서 3줄로 늘고 새 시각의 측정값이 기록됐다. [cron 호출과 새 로그](https://github.com/bidulgiya999/codyssey_work_B4-1/blob/ca2e7ed2bb983a4978b2d3ad9bbe807d533e4228/verification.txt#L198-L218)
- **로그 회전.** 새 줄을 추가하면 10 MiB를 넘기기 직전에 기존 로그를 `monitor.log.1`로 옮기고 새 `monitor.log`를 사용한다. 이전 로그는 `.9`까지만 보관한다. 임시 폴더에서 시험했을 때 10 MiB 파일이 `.1`로 이동했고 새 로그를 포함해 10개가 남았다. [10 MiB·10개 회전 결과](https://github.com/bidulgiya999/codyssey_work_B4-1/blob/ca2e7ed2bb983a4978b2d3ad9bbe807d533e4228/verification.txt#L221-L235)

평가에서는 **무엇을 설정했는지 → 왜 했는지 → 어떤 출력으로 검증했는지** 순서로 답하면 된다. [평가 질문과 답변](../%EB%8B%B5%EB%B3%80%EC%A0%95%EB%A6%AC.md)
