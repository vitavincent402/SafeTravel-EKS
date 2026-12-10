#!/usr/bin/env bash
# SafeTravel DB 설정: 테이블·초기 데이터·앱 전용 DB 계정(safetravel_app)을 만든다
# 사용법: 스택이 CREATE_COMPLETE 가 된 뒤 AWS CloudShell 에서  bash db-setup.sh
# 필요한 권한: 두 DB 비밀 읽기, 웹 서버에 SSM 포트 전달 세션 시작
# 여러 번 실행해도 같은 결과가 된다.
set -euo pipefail
export AWS_REGION=ap-northeast-2 AWS_DEFAULT_REGION=ap-northeast-2 AWS_PAGER=""
STACK=hannctl-team3
PORT=13306

step() { echo; echo "━━━ [$1] $2"; }
out()  { aws cloudformation describe-stacks --stack-name "$STACK" \
           --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text; }
secret() { aws secretsmanager get-secret-value --secret-id "$1" --query SecretString --output text | jq -r ".$2"; }

step 1/4 "필요한 도구 확인"
command -v mariadb >/dev/null || sudo dnf install -y mariadb105 >/dev/null
command -v session-manager-plugin >/dev/null || { echo "  session-manager-plugin 이 없습니다. 설치한 뒤 다시 실행하세요."; exit 1; }

step 2/4 "웹 서버를 거쳐 DB 로 가는 통로 열기"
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

step 3/4 "테이블·초기 데이터·앱 계정 만들기"
# 비밀번호는 명령줄에 남지 않게 임시 파일로 넘기고, 끝나면 지운다
( umask 077
  printf '[client]\nhost=127.0.0.1\nport=%s\nprotocol=tcp\nuser=%s\npassword=%s\nssl\ndefault-character-set=utf8mb4\n' \
    "$PORT" "$(secret hannctl-team3-db username)" "$(secret hannctl-team3-db password)" >"$TMP/admin.cnf" )
APP_PW=$(secret hannctl-team3-db-app password)
# 스택의 EnableDbTls 값에 맞춰 앱 계정의 암호화 접속 요구를 정한다
DB_TLS=$(aws cloudformation describe-stacks --stack-name "$STACK" \
           --query "Stacks[0].Parameters[?ParameterKey=='EnableDbTls'].ParameterValue" --output text)
if [ "$DB_TLS" = "true" ]; then REQ=SSL; else REQ=NONE; fi
echo "  앱 계정의 암호화 접속 요구: $REQ (EnableDbTls=$DB_TLS)"
mariadb --defaults-extra-file="$TMP/admin.cnf" safetravel <<SQL
CREATE TABLE IF NOT EXISTS checklist (id INT PRIMARY KEY, item VARCHAR(200) NOT NULL) DEFAULT CHARSET=utf8mb4;
CREATE TABLE IF NOT EXISTS users (
  id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(50) NOT NULL, username VARCHAR(30) NOT NULL UNIQUE,
  salt VARBINARY(16) NOT NULL, pw_hash VARBINARY(32) NOT NULL, locked TINYINT NOT NULL DEFAULT 0) DEFAULT CHARSET=utf8mb4;
ALTER TABLE users ADD COLUMN IF NOT EXISTS locked TINYINT NOT NULL DEFAULT 0;
CREATE TABLE IF NOT EXISTS sessions (
  token_hash CHAR(64) PRIMARY KEY, user_id INT NOT NULL, expires_at DATETIME NOT NULL);
CREATE TABLE IF NOT EXISTS user_checklist (
  user_id INT NOT NULL, item_id INT NOT NULL, checked TINYINT NOT NULL, PRIMARY KEY (user_id, item_id));
CREATE TABLE IF NOT EXISTS travel_alerts (
  country VARCHAR(50) PRIMARY KEY, level TINYINT NOT NULL, guide VARCHAR(200) NOT NULL) DEFAULT CHARSET=utf8mb4;

INSERT IGNORE INTO checklist VALUES (1,'여권 사본과 사진 2장 챙기기'),(2,'여행자 보험 가입'),
  (3,'목적지 안전 정보 확인'),(4,'현지 대사관 연락처 저장'),(5,'가족에게 일정 공유');
-- 시연용 가상 데이터 (실제 경보가 아니다)
INSERT IGNORE INTO travel_alerts VALUES ('가상국가 A',3,'출국 권고'),('가상국가 B',1,'여행 유의'),
  ('가상국가 C',2,'여행 자제'),('가상국가 D',4,'여행 금지');

CREATE USER IF NOT EXISTS 'safetravel_app'@'%' IDENTIFIED BY '$APP_PW' REQUIRE $REQ;
ALTER USER 'safetravel_app'@'%' IDENTIFIED BY '$APP_PW' REQUIRE $REQ;
GRANT SELECT ON safetravel.checklist TO 'safetravel_app'@'%';
GRANT SELECT ON safetravel.travel_alerts TO 'safetravel_app'@'%';
GRANT SELECT, INSERT ON safetravel.users TO 'safetravel_app'@'%';
GRANT UPDATE (locked) ON safetravel.users TO 'safetravel_app'@'%';
GRANT SELECT, INSERT, DELETE ON safetravel.sessions TO 'safetravel_app'@'%';
GRANT SELECT, INSERT, UPDATE ON safetravel.user_checklist TO 'safetravel_app'@'%';
SQL

step 4/4 "확인"
mariadb --defaults-extra-file="$TMP/admin.cnf" -e "SHOW GRANTS FOR 'safetravel_app'@'%'"
echo
echo "완료. 메인 화면을 새로고침해 'DB 연결: 정상' 을 확인하세요."
