#!/usr/bin/env bash
# [3조 추가] SOC 자동 차단 설치(스택 밖). 5분마다 WAF 차단 로그를 보고 10분에 20회 이상 막힌 IP 를 IOC 차단 목록에 넣는다.
# 사용법: 관리자 계정에서  bash automation/setup-autoblock.sh        (설치·갱신)
#   멈추기(시험 모드):  DRY_RUN=1 bash automation/setup-autoblock.sh
#   일정만 끄기:        bash automation/setup-autoblock.sh disable
#   전부 지우기:        bash automation/setup-autoblock.sh remove
# 허용 목록(절대 차단 안 함): ALLOWLIST="IP1,IP2" 로 추가. 우리 NAT IP 는 코드가 자동으로 뺀다.
set -euo pipefail
export AWS_REGION=ap-northeast-2 AWS_DEFAULT_REGION=ap-northeast-2 AWS_PAGER=""
cd "$(dirname "$0")"
ACCT=$(aws sts get-caller-identity --query Account --output text); R=$AWS_REGION
FN=team3-autoblock; ROLE=team3-autoblock-lambda; SROLE=team3-autoblock-scheduler; SCH=team3-autoblock
ALLOW="${ALLOWLIST:-43.203.34.76,112.221.246.164}"   # 112.221.246.164: 12.11 예외 추가; DRY="${DRY_RUN:-0}"

if [ "${1:-}" = disable ]; then aws scheduler update-schedule --name $SCH --state DISABLED >/dev/null 2>&1 || true; echo "일정 멈춤"; exit 0; fi
if [ "${1:-}" = remove ]; then
  aws scheduler delete-schedule --name $SCH 2>/dev/null || true
  aws lambda delete-function --function-name $FN 2>/dev/null || true
  for r in $ROLE $SROLE; do
    for p in $(aws iam list-role-policies --role-name $r --query PolicyNames --output text 2>/dev/null); do aws iam delete-role-policy --role-name $r --policy-name $p; done
    for p in $(aws iam list-attached-role-policies --role-name $r --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null); do aws iam detach-role-policy --role-name $r --policy-arn $p; done
    aws iam delete-role --role-name $r 2>/dev/null && echo "역할 $r 삭제" || true
  done
  exit 0
fi

aws iam create-role --role-name $ROLE --description "team3 SOC autoblock Lambda" \
  --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null 2>&1 || true
aws iam attach-role-policy --role-name $ROLE --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole
aws iam put-role-policy --role-name $ROLE --policy-name team3-autoblock --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[
 {\"Effect\":\"Allow\",\"Action\":\"wafv2:ListIPSets\",\"Resource\":\"*\"},
 {\"Effect\":\"Allow\",\"Action\":[\"wafv2:GetIPSet\",\"wafv2:UpdateIPSet\"],\"Resource\":\"arn:aws:wafv2:$R:$ACCT:regional/ipset/hannctl-team3-ioc-block/*\"},
 {\"Effect\":\"Allow\",\"Action\":\"wafv2:GetIPSet\",\"Resource\":\"arn:aws:wafv2:$R:$ACCT:regional/ipset/hannctl-team3-nat-ip/*\"},
 {\"Effect\":\"Allow\",\"Action\":\"logs:FilterLogEvents\",\"Resource\":\"arn:aws:logs:$R:$ACCT:log-group:aws-waf-logs-hannctl-team3:*\"}]}"
sleep 10

PY=$(command -v py || command -v python3)   # zip 명령이 없는 PC 에서도 돌도록 파이썬으로 묶는다
ZIP="${TMPDIR:-/tmp}/ab.zip"; ZIP=$(cygpath -m "$ZIP" 2>/dev/null || echo "$ZIP"); rm -f "$ZIP"
"$PY" -c "import sys,zipfile; z=zipfile.ZipFile(sys.argv[1],'w',zipfile.ZIP_DEFLATED); z.write('autoblock.py'); z.close()" "$ZIP"
ENV="{\"Variables\":{\"DRY_RUN\":\"$DRY\",\"ALLOWLIST\":\"$ALLOW\"}}"
if aws lambda get-function --function-name $FN >/dev/null 2>&1; then
  aws lambda update-function-code --function-name $FN --zip-file fileb://$ZIP >/dev/null
  aws lambda wait function-updated --function-name $FN
  aws lambda update-function-configuration --function-name $FN --environment "$ENV" >/dev/null
else
  aws lambda create-function --function-name $FN --runtime python3.12 --handler autoblock.handler --timeout 60 \
    --role arn:aws:iam::$ACCT:role/$ROLE --zip-file fileb://$ZIP --environment "$ENV" \
    --description "team3 SOC auto block (WAF 20 blocks in 10 min)" >/dev/null
fi
aws lambda wait function-active-v2 --function-name $FN
aws logs put-retention-policy --log-group-name /aws/lambda/$FN --retention-in-days 3 2>/dev/null || true
FN_ARN=arn:aws:lambda:$R:$ACCT:function:$FN

aws iam create-role --role-name $SROLE --description "EventBridge Scheduler invokes team3 autoblock" \
  --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"scheduler.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null 2>&1 || true
aws iam put-role-policy --role-name $SROLE --policy-name invoke --policy-document \
  "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"lambda:InvokeFunction\",\"Resource\":\"$FN_ARN\"}]}"
sleep 10
ARGS=(--name $SCH --schedule-expression "rate(5 minutes)" --flexible-time-window Mode=OFF --state ENABLED
      --target "{\"Arn\":\"$FN_ARN\",\"RoleArn\":\"arn:aws:iam::$ACCT:role/$SROLE\",\"Input\":\"{}\"}")
aws scheduler create-schedule "${ARGS[@]}" >/dev/null 2>&1 || aws scheduler update-schedule "${ARGS[@]}" >/dev/null
echo "설치 완료 (DRY_RUN=$DRY, 허용 목록=$ALLOW). 5분마다 실행."
