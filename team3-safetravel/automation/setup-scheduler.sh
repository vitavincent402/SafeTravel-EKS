#!/usr/bin/env bash
# [3조 추가] 평일 자동 생성(09:05)·삭제 예고(17:20)·자동 삭제(17:30) 설치 스크립트
# 사용법: 관리자 계정(team3-netsec-1)의 CloudShell 에서  bash automation/setup-scheduler.sh
# 만드는 것 (모두 스택 밖, 이름은 team3-auto-* 라서 cleanup.sh 의 남은 리소스 확인에 걸리지 않는다)
#   IAM 역할 4개, SNS 주제 1개, Lambda 1개, CodeBuild 프로젝트 1개(생성 후 db-setup.sh·eks-setup.sh 실행), SSM 파라미터 1개, EventBridge 일정 3개 + 상태 변경 규칙 1개
# 일정만 멈추기: bash automation/setup-scheduler.sh disable   /  전부 지우기: ... remove
set -euo pipefail
export AWS_REGION=ap-northeast-2 AWS_DEFAULT_REGION=ap-northeast-2 AWS_PAGER=""
cd "$(dirname "$0")"
ACCT=$(aws sts get-caller-identity --query Account --output text)
TZ_NAME=Asia/Seoul
FN=team3-stack-scheduler
DEPLOY=team3-auto-cfn-deploy; LROLE=team3-auto-lambda; SROLE=team3-auto-scheduler; BROLE=team3-auto-setup; PROJECT=team3-stack-setup
TOPIC_NAME=team3-stack-alerts; PARAM=/hannctl/team3/auto-delete
TEMPLATE_URL=https://raw.githubusercontent.com/vitavincent402/SafeTravel-EKS/main/team3-safetravel/stack.yaml
BUCKET=hannctl-team3-cfn-$ACCT   # 템플릿을 올려 두는 버킷(스택 밖). 51,200자 한도를 피한다
aws s3api head-bucket --bucket $BUCKET 2>/dev/null || aws s3 mb s3://$BUCKET
ADMINS=arn:aws:iam::$ACCT:user/team3-netsec-1,arn:aws:iam::$ACCT:user/team3-container,arn:aws:iam::$ACCT:role/$BROLE

if [ "${1:-}" = disable ]; then   # 일정만 지운다 (다시 켜려면 이 스크립트를 인자 없이 다시 실행)
  for s in create warn delete; do aws scheduler delete-schedule --name team3-$s 2>/dev/null && echo "일정 team3-$s 멈춤" || true; done
  exit 0
fi
if [ "${1:-}" = remove ]; then
  for s in create warn delete; do aws scheduler delete-schedule --name team3-$s 2>/dev/null && echo "일정 team3-$s 삭제" || true; done
  aws events remove-targets --rule team3-stack-status --ids fn 2>/dev/null || true; aws events delete-rule --name team3-stack-status 2>/dev/null || true
  aws lambda delete-function --function-name $FN 2>/dev/null || true
  aws codebuild delete-project --name $PROJECT 2>/dev/null || true
  aws ssm delete-parameter --name $PARAM 2>/dev/null || true
  aws sns delete-topic --topic-arn arn:aws:sns:$AWS_REGION:$ACCT:$TOPIC_NAME 2>/dev/null || true
  for r in $LROLE $SROLE $BROLE $DEPLOY; do
    for p in $(aws iam list-role-policies --role-name $r --query PolicyNames --output text 2>/dev/null); do aws iam delete-role-policy --role-name $r --policy-name $p; done
    for p in $(aws iam list-attached-role-policies --role-name $r --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null); do aws iam detach-role-policy --role-name $r --policy-arn $p; done
    aws iam delete-role --role-name $r 2>/dev/null && echo "역할 $r 삭제" || true
  done
  exit 0
fi

echo "━━━ [1/6] CloudFormation 배포 역할 ($DEPLOY): 스택의 리소스를 만들고 지운다"
aws iam create-role --role-name $DEPLOY --description "CloudFormation service role for the team3 stack (auto create/delete)" \
  --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"cloudformation.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null 2>&1 || echo "  (이미 있음)"
aws iam attach-role-policy --role-name $DEPLOY --policy-arn arn:aws:iam::aws:policy/AdministratorAccess

echo "━━━ [2/6] 알림 주제 ($TOPIC_NAME)"
TOPIC=$(aws sns create-topic --name $TOPIC_NAME --query TopicArn --output text)
aws ssm put-parameter --name $PARAM --type String --value on --overwrite \
  --description "team3 auto delete switch: on = delete at 17:30, off = skip" >/dev/null

echo "━━━ [3/6] Lambda 역할 ($LROLE): 이 스택 하나만 생성·삭제, 조원 EKS 등록, 비밀값 정리, 알림"
aws iam create-role --role-name $LROLE --description "team3 stack scheduler Lambda" \
  --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null 2>&1 || echo "  (이미 있음)"
aws iam attach-role-policy --role-name $LROLE --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole
R=$AWS_REGION
aws iam put-role-policy --role-name $LROLE --policy-name team3-stack-scheduler --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[
 {\"Effect\":\"Allow\",\"Action\":[\"cloudformation:CreateStack\",\"cloudformation:DeleteStack\",\"cloudformation:DescribeStacks\"],\"Resource\":\"arn:aws:cloudformation:$R:$ACCT:stack/hannctl-team3/*\"},
 {\"Effect\":\"Allow\",\"Action\":\"iam:PassRole\",\"Resource\":\"arn:aws:iam::$ACCT:role/$DEPLOY\",\"Condition\":{\"StringEquals\":{\"iam:PassedToService\":\"cloudformation.amazonaws.com\"}}},
 {\"Effect\":\"Allow\",\"Action\":[\"eks:DescribeNodegroup\",\"eks:CreateAccessEntry\",\"eks:AssociateAccessPolicy\"],\"Resource\":[\"arn:aws:eks:$R:$ACCT:cluster/hannctl-team3-eks\",\"arn:aws:eks:$R:$ACCT:nodegroup/hannctl-team3-eks/*\",\"arn:aws:eks:$R:$ACCT:access-entry/hannctl-team3-eks/*\"]},
 {\"Effect\":\"Allow\",\"Action\":\"autoscaling:DetachLoadBalancerTargetGroups\",\"Resource\":\"*\"},
 {\"Effect\":\"Allow\",\"Action\":\"secretsmanager:DeleteSecret\",\"Resource\":\"arn:aws:secretsmanager:$R:$ACCT:secret:hannctl-team3-db*\"},
 {\"Effect\":\"Allow\",\"Action\":[\"acm:ListCertificates\",\"route53:ListHostedZonesByName\"],\"Resource\":\"*\"},
 {\"Effect\":\"Allow\",\"Action\":\"codebuild:StartBuild\",\"Resource\":\"arn:aws:codebuild:$R:$ACCT:project/$PROJECT\"},
 {\"Effect\":\"Allow\",\"Action\":\"sns:Publish\",\"Resource\":\"$TOPIC\"},
 {\"Effect\":\"Allow\",\"Action\":[\"s3:PutObject\",\"s3:GetObject\"],\"Resource\":\"arn:aws:s3:::$BUCKET/stack.yaml\"},
 {\"Effect\":\"Allow\",\"Action\":[\"ssm:GetParameter\",\"ssm:PutParameter\"],\"Resource\":\"arn:aws:ssm:$R:$ACCT:parameter$PARAM\"}]}"
sleep 10   # 새 역할이 퍼질 때까지

echo "━━━ [3b] 준비 작업 역할·CodeBuild ($BROLE, $PROJECT): 생성 완료 뒤 db-setup.sh·eks-setup.sh 실행"
aws iam create-role --role-name $BROLE --description "team3 post-create setup (db-setup.sh, eks-setup.sh) on CodeBuild" \
  --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"codebuild.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null 2>&1 || echo "  (이미 있음)"
aws iam attach-role-policy --role-name $BROLE --policy-arn arn:aws:iam::aws:policy/ReadOnlyAccess
aws iam put-role-policy --role-name $BROLE --policy-name team3-stack-setup --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[
 {\"Effect\":\"Allow\",\"Action\":\"secretsmanager:GetSecretValue\",\"Resource\":\"arn:aws:secretsmanager:$R:$ACCT:secret:hannctl-team3-db*\"},
 {\"Effect\":\"Allow\",\"Action\":\"ssm:StartSession\",\"Resource\":[\"arn:aws:ec2:$R:$ACCT:instance/*\",\"arn:aws:ssm:$R::document/AWS-StartPortForwardingSessionToRemoteHost\"],\"Condition\":{\"StringEqualsIfExists\":{\"ssm:resourceTag/hannctl:scenario\":\"team3\"}}},
 {\"Effect\":\"Allow\",\"Action\":[\"ssm:TerminateSession\",\"ssm:ResumeSession\"],\"Resource\":\"arn:aws:ssm:$R:$ACCT:session/*\"},
 {\"Effect\":\"Allow\",\"Action\":\"autoscaling:AttachLoadBalancerTargetGroups\",\"Resource\":\"*\"},
 {\"Effect\":\"Allow\",\"Action\":[\"logs:CreateLogGroup\",\"logs:CreateLogStream\",\"logs:PutLogEvents\"],\"Resource\":\"arn:aws:logs:$R:$ACCT:log-group:/aws/codebuild/$PROJECT*\"},
 {\"Effect\":\"Allow\",\"Action\":\"sns:Publish\",\"Resource\":\"$TOPIC\"}]}"
sleep 10
SRC=$(python3 -c "import json;print(json.dumps({'type':'NO_SOURCE','buildspec':open('buildspec-setup.yml',encoding='utf8').read()}))")
ENVB="{\"type\":\"LINUX_CONTAINER\",\"image\":\"aws/codebuild/amazonlinux-x86_64-standard:5.0\",\"computeType\":\"BUILD_GENERAL1_SMALL\",\"environmentVariables\":[{\"name\":\"TOPIC_ARN\",\"value\":\"$TOPIC\"}]}"
if aws codebuild batch-get-projects --names $PROJECT --query 'projects[0].name' --output text | grep -q $PROJECT; then
  aws codebuild update-project --name $PROJECT --source "$SRC" --environment "$ENVB" --service-role arn:aws:iam::$ACCT:role/$BROLE >/dev/null
else
  aws codebuild create-project --name $PROJECT --description "team3 post-create setup" --source "$SRC" --artifacts type=NO_ARTIFACTS \
    --environment "$ENVB" --service-role arn:aws:iam::$ACCT:role/$BROLE --timeout-in-minutes 20 >/dev/null
fi

echo "━━━ [4/6] Lambda ($FN)"
rm -f /tmp/fn.zip && zip -qj /tmp/fn.zip scheduler.py
ENV="{\"Variables\":{\"TEMPLATE_URL\":\"$TEMPLATE_URL\",\"TEMPLATE_BUCKET\":\"$BUCKET\",\"DEPLOY_ROLE_ARN\":\"arn:aws:iam::$ACCT:role/$DEPLOY\",\"TOPIC_ARN\":\"$TOPIC\",\"EKS_ADMIN_ARNS\":\"$ADMINS\",\"SETUP_PROJECT\":\"$PROJECT\"}}"
if aws lambda get-function --function-name $FN >/dev/null 2>&1; then
  aws lambda update-function-code --function-name $FN --zip-file fileb:///tmp/fn.zip >/dev/null
  aws lambda wait function-updated --function-name $FN
  aws lambda update-function-configuration --function-name $FN --environment "$ENV" >/dev/null
else
  aws lambda create-function --function-name $FN --runtime python3.12 --handler scheduler.handler --timeout 120 \
    --role arn:aws:iam::$ACCT:role/$LROLE --zip-file fileb:///tmp/fn.zip --environment "$ENV" \
    --description "team3 weekday stack create/delete" >/dev/null
fi
aws lambda wait function-active-v2 --function-name $FN
FN_ARN=arn:aws:lambda:$R:$ACCT:function:$FN

echo "━━━ [5/6] 평일 일정 (Asia/Seoul): 09:05 생성 · 17:20 예고 · 17:30 삭제"
aws iam create-role --role-name $SROLE --description "EventBridge Scheduler invokes the team3 stack scheduler" \
  --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"scheduler.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null 2>&1 || echo "  (이미 있음)"
aws iam put-role-policy --role-name $SROLE --policy-name invoke --policy-document \
  "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"lambda:InvokeFunction\",\"Resource\":\"$FN_ARN\"}]}"
sleep 10
mk() { # 이름 분 시 동작
  local args=(--name team3-$1 --schedule-expression "cron($2 $3 ? * MON-FRI *)" --schedule-expression-timezone $TZ_NAME
              --flexible-time-window Mode=OFF --target "{\"Arn\":\"$FN_ARN\",\"RoleArn\":\"arn:aws:iam::$ACCT:role/$SROLE\",\"Input\":\"{\\\"action\\\":\\\"$1\\\"}\"}" --state ENABLED)
  aws scheduler create-schedule "${args[@]}" >/dev/null 2>&1 || aws scheduler update-schedule "${args[@]}" >/dev/null
  echo "  team3-$1  평일 $3:$2"
}
mk create 05 9; mk warn 20 17; mk delete 30 17

echo "━━━ [6/6] 스택 상태 변경 → Lambda (생성 완료 시 조원 EKS 등록·알림, 삭제 완료 시 비밀값 정리·알림)"
RULE_ARN=$(aws events put-rule --name team3-stack-status --event-pattern \
  '{"source":["aws.cloudformation"],"detail-type":["CloudFormation Stack Status Change"]}' --query RuleArn --output text)
aws events put-targets --rule team3-stack-status --targets "Id=fn,Arn=$FN_ARN" >/dev/null
aws lambda add-permission --function-name $FN --statement-id team3-stack-status --action lambda:InvokeFunction \
  --principal events.amazonaws.com --source-arn "$RULE_ARN" >/dev/null 2>&1 || true

echo
echo "설치 완료. 알림 받을 메일 추가: aws sns subscribe --topic-arn $TOPIC --protocol email --notification-endpoint (메일 주소)"
echo "오늘 자동 삭제 건너뛰기: aws ssm put-parameter --name $PARAM --value off --overwrite  (다음 날 09:05 에 자동으로 on)"
aws scheduler list-schedules --name-prefix team3- --query 'Schedules[].[Name,State]' --output text
