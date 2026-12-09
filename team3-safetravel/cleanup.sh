#!/usr/bin/env bash
# SafeTravel 실습 리소스 전체 삭제 스크립트
# 사용법: AWS CloudShell 에서  bash cleanup.sh
# 하는 일: 노드 그룹과 ALB 대상 그룹 연결 해제 → CloudFormation 스택 삭제(약 15~20분)
#          → 남은 비밀값 즉시 삭제 → 태그(hannctl:scenario=team3)로 남은 리소스가 없는지 확인
set -uo pipefail
export AWS_REGION=ap-northeast-2 AWS_DEFAULT_REGION=ap-northeast-2 AWS_PAGER=""
STACK=hannctl-team3
TAGKEY=hannctl:scenario
TAGVAL=team3

step() { echo; echo "━━━ [$1] $2"; }
out()  { aws cloudformation describe-stacks --stack-name "$STACK" \
           --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text 2>/dev/null; }

# ----------------------------------------------------------------------------
step 1/5 "노드 그룹과 ALB 대상 그룹 연결 해제 (eks-setup.sh 가 만든 연결)"
CLUSTER=$(out ClusterName); NG=$(out NodeGroupName); TG=$(out EmergencyTargetGroupArn)
if [ -n "$CLUSTER" ] && [ -n "$TG" ]; then
  ASG=$(aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" \
          --query 'nodegroup.resources.autoScalingGroups[0].name' --output text 2>/dev/null || true)
  if [ -n "$ASG" ] && [ "$ASG" != "None" ]; then
    aws autoscaling detach-load-balancer-target-groups --auto-scaling-group-name "$ASG" --target-group-arns "$TG" 2>/dev/null \
      && echo "  $ASG 연결 해제" || echo "  연결이 없음 (건너뜀)"
  fi
else
  echo "  스택이 없거나 이미 지워지는 중 (건너뜀)"
fi

# ----------------------------------------------------------------------------
step 2/5 "CloudFormation 스택 삭제 (약 15~20분, 끝날 때까지 기다린다)"
delete_stack() {
  aws cloudformation delete-stack --stack-name "$STACK" 2>/dev/null
  local t0=$SECONDS st
  while true; do
    st=$(aws cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo DELETED)
    case "$st" in
      DELETED|DELETE_COMPLETE) echo "  [$(( (SECONDS-t0)/60 ))분] 스택 삭제 완료"; return 0 ;;
      DELETE_FAILED)           echo "  [$(( (SECONDS-t0)/60 ))분] 삭제 실패"; return 1 ;;
      *)                       echo "  [$(( (SECONDS-t0)/60 ))분] $st …"; sleep 30 ;;
    esac
  done
}
if ! delete_stack; then
  echo "  삭제를 막는 리소스:"
  aws cloudformation describe-stack-events --stack-name "$STACK" \
    --query "StackEvents[?ResourceStatus=='DELETE_FAILED'].[LogicalResourceId,ResourceStatusReason]" --output text | head -5
  # VPC 안에 남은 네트워크 인터페이스(EKS 가 쓰던 것)를 지우고 다시 시도한다
  VPC=$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=hannctl-team3-vpc" --query 'Vpcs[0].VpcId' --output text 2>/dev/null)
  if [ -n "$VPC" ] && [ "$VPC" != "None" ]; then
    for eni in $(aws ec2 describe-network-interfaces --filters "Name=vpc-id,Values=$VPC" "Name=status,Values=available" \
                   --query 'NetworkInterfaces[].NetworkInterfaceId' --output text); do
      aws ec2 delete-network-interface --network-interface-id "$eni" && echo "  남은 네트워크 인터페이스 삭제: $eni"
    done
  fi
  echo "  다시 삭제합니다."
  delete_stack || { echo "  두 번째 삭제도 실패했습니다. CloudFormation 콘솔의 '이벤트' 탭에서 원인을 확인하세요."; exit 1; }
fi

# ----------------------------------------------------------------------------
step 3/5 "DB 비밀값 즉시 삭제 (기본 7일 보관 기간 없이)"
for S in hannctl-team3-db hannctl-team3-db-app; do
  if aws secretsmanager describe-secret --secret-id "$S" >/dev/null 2>&1; then
    aws secretsmanager delete-secret --secret-id "$S" --force-delete-without-recovery >/dev/null && echo "  $S 삭제"
  else
    echo "  남은 비밀값 없음: $S"
  fi
done

# ----------------------------------------------------------------------------
step 4/5 "kubectl 연결 정보 정리"
kubectl config delete-context hannctl-team3 >/dev/null 2>&1 && echo "  hannctl-team3 컨텍스트 삭제" || echo "  정리할 컨텍스트 없음"
rm -f ~/team3.env

# ----------------------------------------------------------------------------
step 5/5 "남은 리소스 확인"
left=0
chk() { # 이름 개수 → "  남은 개수  이름" 형식으로 출력
  printf '  %3s개  %s\n' "$2" "$1"; [ "$2" = "0" ] || left=1; }
chk "EKS 클러스터"        "$(aws eks list-clusters --query "length(clusters[?starts_with(@,'hannctl-team3')])" --output text)"
chk "EC2 인스턴스"        "$(aws ec2 describe-instances --filters "Name=tag:$TAGKEY,Values=$TAGVAL" "Name=instance-state-name,Values=pending,running,stopping,stopped" --query 'length(Reservations[].Instances[])' --output text)"
chk "RDS DB"              "$(aws rds describe-db-instances --query "length(DBInstances[?DBInstanceIdentifier=='hannctl-team3-db'])" --output text)"
chk "로드밸런서(ALB)"     "$(aws elbv2 describe-load-balancers --query "length(LoadBalancers[?LoadBalancerName=='hannctl-team3-alb'])" --output text)"
chk "NAT 게이트웨이"      "$(aws ec2 describe-nat-gateways --filter "Name=tag:Name,Values=hannctl-team3-nat" "Name=state,Values=pending,available,deleting" --query 'length(NatGateways)' --output text)"
chk "탄력적 IP"           "$(aws ec2 describe-addresses --filters "Name=tag:Name,Values=hannctl-team3-nat-eip" --query 'length(Addresses)' --output text)"
chk "VPC"                 "$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=hannctl-team3-vpc" --query 'length(Vpcs)' --output text)"
chk "WAF"                 "$(aws wafv2 list-web-acls --scope REGIONAL --query "length(WebACLs[?Name=='hannctl-team3-waf'])" --output text)"
chk "WAF 로그 그룹"       "$(aws logs describe-log-groups --log-group-name-prefix aws-waf-logs-hannctl-team3 --query 'length(logGroups)' --output text)"
chk "IAM 역할"            "$(aws iam list-roles --query "length(Roles[?starts_with(RoleName,'hannctl-team3')])" --output text)"
chk "Secrets Manager"     "$(aws secretsmanager list-secrets --include-planned-deletion --query "length(SecretList[?starts_with(Name,'hannctl-team3-db')])" --output text)"
echo
if [ "$left" = 0 ]; then
  echo "모든 리소스가 삭제되었습니다. 더 이상 요금이 나가지 않습니다."
else
  echo "아직 남은 리소스가 있습니다. 몇 분 뒤 bash cleanup.sh 를 한 번 더 실행하세요."
fi
