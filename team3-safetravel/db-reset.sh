#!/usr/bin/env bash
# SafeTravel DB 되돌리기: 시험으로 쌓인 회원·로그인·체크 기록만 비운다
# 사용법: 부하 시험이 끝난 뒤 AWS CloudShell 에서  bash db-reset.sh
# 비우는 테이블: users, sessions, user_checklist (직접 가입한 계정도 지워진다)
# 남기는 테이블: checklist, travel_alerts
# 필요한 권한: DB 관리자 비밀 읽기, 웹 서버에 SSM 포트 전달 세션 시작
set -euo pipefail
export AWS_REGION=ap-northeast-2 AWS_DEFAULT_REGION=ap-northeast-2 AWS_PAGER=""
STACK=hannctl-team3
PORT=13306

step() { echo; echo "━━━ [$1] $2"; }
out()  { aws cloudformation describe-stacks --stack-name "$STACK" \
           --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text; }
secret() { aws secretsmanager get-secret-value --secret-id "$1" --query SecretString --output text | jq -r ".$2"; }

read -r -p "회원·로그인·체크 기록을 모두 지웁니다. 계속하려면 yes 를 입력하세요: " ANSWER
[ "$ANSWER" = "yes" ] || { echo "취소했습니다. 지운 것이 없습니다."; exit 0; }
SECONDS=0   # 확인을 입력한 뒤부터 걸린 시간을 잰다

step 1/3 "필요한 도구 확인"
command -v mariadb >/dev/null || sudo dnf install -y mariadb105 >/dev/null
command -v session-manager-plugin >/dev/null || { echo "  session-manager-plugin 이 없습니다. 설치한 뒤 다시 실행하세요."; exit 1; }

step 2/3 "웹 서버를 거쳐 DB 로 가는 통로 열기"
HOST=$(out DbEndpoint)
WEB=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$(out WebAsgName)" \
        --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService']|[0].InstanceId" --output text)
[ -n "$WEB" ] && [ "$WEB" != "None" ] || { echo "  실행 중인 웹 서버가 없습니다."; exit 1; }
TMP=$(mktemp -d); chmod 700 "$TMP"
aws ssm start-session --target "$WEB" --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters "{\"host\":[\"$HOST\"],\"portNumber\":[\"3306\"],\"localPortNumber\":[\"$PORT\"]}" >"$TMP/ssm.log" 2>&1 &
SSM=$!
trap 'kill $SSM 2>/dev/null || true; rm -rf "$TMP"' EXIT
for i in $(seq 1 30); do
  (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null && break
  [ "$i" = 30 ] && { echo "  통로를 열지 못했습니다."; cat "$TMP/ssm.log"; exit 1; }
  sleep 1
done

step 3/3 "회원·로그인·체크 기록 비우기"
# 비밀번호는 명령줄에 남지 않게 임시 파일로 넘기고, 끝나면 지운다
( umask 077
  printf '[client]\nhost=127.0.0.1\nport=%s\nprotocol=tcp\nuser=%s\npassword=%s\nssl\ndefault-character-set=utf8mb4\n' \
    "$PORT" "$(secret hannctl-team3-db username)" "$(secret hannctl-team3-db password)" >"$TMP/admin.cnf" )
db() { mariadb --defaults-extra-file="$TMP/admin.cnf" safetravel "$@"; }
count() {
  db -e "SELECT 'users' AS table_name, COUNT(*) AS row_count FROM users
         UNION ALL SELECT 'sessions', COUNT(*) FROM sessions
         UNION ALL SELECT 'user_checklist', COUNT(*) FROM user_checklist
         UNION ALL SELECT 'checklist', COUNT(*) FROM checklist
         UNION ALL SELECT 'travel_alerts', COUNT(*) FROM travel_alerts"
}
echo "  [지우기 전 행 수]"
count
db -e "TRUNCATE TABLE sessions; TRUNCATE TABLE user_checklist; TRUNCATE TABLE users"
echo "  [지운 뒤 행 수]"
count
echo
echo "완료. users, sessions, user_checklist 가 0 이면 정상입니다."
echo "걸린 시간: ${SECONDS}초"
