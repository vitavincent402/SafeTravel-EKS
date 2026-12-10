#!/usr/bin/env bash
# SafeTravel 스택 생성 (도메인·HTTPS 연결 포함)
# 인증서 ARN 과 호스팅 영역 ID 는 파일에 적지 않고, 로그인한 계정에서 조회한다.
# 사용법: team3-safetravel 폴더에서  bash create-stack.sh
#   EKS API 허용 IP 지정:  EKS_CIDRS="IP1/32,IP2/32" bash create-stack.sh
#   다른 도메인 사용:      DOMAIN=www.example.com bash create-stack.sh
set -euo pipefail
export AWS_REGION=ap-northeast-2 AWS_DEFAULT_REGION=ap-northeast-2 AWS_PAGER=""
STACK=hannctl-team3
DOMAIN=${DOMAIN:-www.travelsafe.click}
cd "$(dirname "$0")"
fail() { echo "중단: $*" >&2; exit 1; }

CERT=$(aws acm list-certificates --certificate-statuses ISSUED \
         --query "CertificateSummaryList[?DomainName=='$DOMAIN'].CertificateArn" --output text)
CERT=$(awk '{print $1; exit}' <<<"$CERT")
[ -n "$CERT" ] && [ "$CERT" != None ] || fail "서울 리전에 $DOMAIN 의 발급된 인증서가 없습니다. 로그인한 계정을 확인하세요."

ZONES=$(aws route53 list-hosted-zones-by-name --dns-name "$DOMAIN" \
          --query "HostedZones[?Name=='$DOMAIN.' && Config.PrivateZone==\`false\`].Id" --output text)
read -r -a ZONE <<<"${ZONES//None/}"
[ "${#ZONE[@]}" -eq 1 ] || fail "$DOMAIN 의 퍼블릭 호스팅 영역이 ${#ZONE[@]}개입니다. 1개여야 합니다."
ZONE_ID=${ZONE[0]##*/}

PARAMS=("ParameterKey=CertificateArn,ParameterValue=$CERT"
        "ParameterKey=DomainName,ParameterValue=$DOMAIN"
        "ParameterKey=HostedZoneId,ParameterValue=$ZONE_ID")
[ -z "${EKS_CIDRS:-}" ] || PARAMS+=("ParameterKey=EksApiAllowedCidrs,ParameterValue=\"$EKS_CIDRS\"")

echo "도메인: $DOMAIN / 인증서·호스팅 영역 확인 완료. 스택 생성을 시작합니다."
# 템플릿이 직접 전달 한도(51,200자)를 넘어서 S3 에 올린 뒤 주소로 넘긴다
BUCKET=hannctl-team3-cfn-$(aws sts get-caller-identity --query Account --output text)
aws s3api head-bucket --bucket "$BUCKET" 2>/dev/null || aws s3 mb "s3://$BUCKET" --region ap-northeast-2
aws s3 cp stack.yaml "s3://$BUCKET/stack.yaml" --only-show-errors
aws cloudformation create-stack --stack-name "$STACK" \
  --template-url "https://$BUCKET.s3.ap-northeast-2.amazonaws.com/stack.yaml" --capabilities CAPABILITY_NAMED_IAM \
  --tags Key=Project,Value=hannctl Key=hannctl:scenario,Value=team3 \
  --parameters "${PARAMS[@]}"
