# [3조 추가] 평일 자동 생성·삭제 Lambda
# 이벤트
#   {"action": "create"}  평일 09:05  스택 생성 시작 (이미 있으면 건너뜀)
#   {"action": "warn"}    평일 17:20  "10분 뒤 삭제" 알림
#   {"action": "delete"}  평일 17:30  노드 그룹-ALB 연결 해제 후 스택 삭제
#   CloudFormation 상태 변경 이벤트  생성 완료 → 조원·준비 작업 역할 EKS 등록, 준비 작업(CodeBuild: db-setup.sh·eks-setup.sh) 시작, 알림
#                                    삭제 완료 → DB 비밀값 정리·알림
# 자동 삭제를 하루 건너뛰려면: SSM 파라미터 /hannctl/team3/auto-delete 값을 off 로 바꾼다 (다음 날 09:05 에 자동으로 on)
import json, os, urllib.request
import boto3

STACK = 'hannctl-team3'
REGION = 'ap-northeast-2'
TEMPLATE_URL = os.environ['TEMPLATE_URL']        # GitHub main 의 stack.yaml (raw)
BUCKET = os.environ['TEMPLATE_BUCKET']          # 템플릿을 올려 두는 S3 버킷(스택 밖)
DEPLOY_ROLE = os.environ['DEPLOY_ROLE_ARN']      # CloudFormation 이 생성·삭제에 쓰는 역할
TOPIC = os.environ['TOPIC_ARN']
ADMINS = [a for a in os.environ.get('EKS_ADMIN_ARNS', '').split(',') if a]
SKIP_PARAM = '/hannctl/team3/auto-delete'
DOMAIN = os.environ.get('DOMAIN', 'www.travelsafe.click')

cfn = boto3.client('cloudformation', region_name=REGION)
sns = boto3.client('sns', region_name=REGION)


def notify(subject, body):
    sns.publish(TopicArn=TOPIC, Subject=f'[team3 스택] {subject}'[:100], Message=body)
    print(subject, body)


def status():
    try:
        return cfn.describe_stacks(StackName=STACK)['Stacks'][0]['StackStatus']
    except cfn.exceptions.ClientError:
        return None


def outputs():
    st = cfn.describe_stacks(StackName=STACK)['Stacks'][0]
    return {o['OutputKey']: o['OutputValue'] for o in st.get('Outputs', [])}


def create():
    boto3.client('ssm', region_name=REGION).put_parameter(Name=SKIP_PARAM, Value='on', Type='String', Overwrite=True)
    st = status()
    if st:
        return notify('생성 건너뜀', f'스택이 이미 있습니다 (상태 {st}).')
    params, https = https_params()
    cfn.create_stack(StackName=STACK, TemplateURL=upload_template(), RoleARN=DEPLOY_ROLE, Parameters=params,
                     Capabilities=['CAPABILITY_NAMED_IAM'],
                     Tags=[{'Key': 'Project', 'Value': 'hannctl'}, {'Key': 'hannctl:scenario', 'Value': 'team3'},
                           {'Key': 'hannctl:auto', 'Value': 'scheduler'}])
    notify('생성 시작', f'스택 생성을 시작했습니다({https}). 약 13분 뒤 "생성 완료" 알림이 갑니다.')


def upload_template():  # 템플릿이 직접 전달 한도(51,200자)를 넘어서 S3 에 올린 뒤 주소로 넘긴다
    body = urllib.request.urlopen(TEMPLATE_URL, timeout=20).read()
    boto3.client('s3', region_name=REGION).put_object(Bucket=BUCKET, Key='stack.yaml', Body=body)
    return f'https://{BUCKET}.s3.{REGION}.amazonaws.com/stack.yaml'


def https_params():  # create-stack.sh 와 같은 방식: 발급된 인증서와 호스팅 영역이 있으면 HTTPS·도메인 연결을 켠다
    try:
        certs = boto3.client('acm', region_name=REGION).list_certificates(CertificateStatuses=['ISSUED'])['CertificateSummaryList']
        cert = next(c['CertificateArn'] for c in certs if c['DomainName'] == DOMAIN)
        zones = boto3.client('route53').list_hosted_zones_by_name(DNSName=DOMAIN)['HostedZones']
        zone = [z['Id'].split('/')[-1] for z in zones if z['Name'] == DOMAIN + '.' and not z['Config']['PrivateZone']]
        if len(zone) != 1:
            raise ValueError(f'hosted zones: {len(zone)}')
        return ([{'ParameterKey': 'CertificateArn', 'ParameterValue': cert},
                 {'ParameterKey': 'DomainName', 'ParameterValue': DOMAIN},
                 {'ParameterKey': 'HostedZoneId', 'ParameterValue': zone[0]}], f'HTTPS {DOMAIN}')
    except Exception as e:
        print('https off:', e)
        return [], 'HTTP 만, 인증서·호스팅 영역 없음'


def warn():
    if status() and not skip_today():
        notify('10분 뒤 삭제', '17:30 에 스택을 자동 삭제합니다. WAF 로그 그룹도 함께 지워지니 SOC 증적은 지금 저장해 주세요.\n'
               f'오늘 삭제를 건너뛰려면 SSM 파라미터 {SKIP_PARAM} 를 off 로 바꿔 주세요.')


def skip_today():
    try:
        v = boto3.client('ssm', region_name=REGION).get_parameter(Name=SKIP_PARAM)['Parameter']['Value']
        return v.strip().lower() == 'off'
    except Exception:
        return False


def delete():
    st = status()
    if not st:
        return
    if skip_today():
        return notify('삭제 건너뜀', f'{SKIP_PARAM} 가 off 입니다. 스택이 켜진 채로 남습니다 (시간당 약 0.4달러).')
    detach_nodes()
    cfn.delete_stack(StackName=STACK, RoleARN=DEPLOY_ROLE)
    notify('삭제 시작', '스택 삭제를 시작했습니다. 약 12~20분 뒤 "삭제 완료" 알림이 갑니다.')


def detach_nodes():  # cleanup.sh 1단계: eks-setup.sh 가 붙인 노드 그룹 ASG ↔ ALB 대상 그룹 연결 해제
    try:
        o = outputs()
        eks = boto3.client('eks', region_name=REGION)
        asg = eks.describe_nodegroup(clusterName=o['ClusterName'], nodegroupName=o['NodeGroupName'])[
            'nodegroup']['resources']['autoScalingGroups'][0]['name']
        boto3.client('autoscaling', region_name=REGION).detach_load_balancer_target_groups(
            AutoScalingGroupName=asg, TargetGroupARNs=[o['EmergencyTargetGroupArn']])
    except Exception as e:
        print('detach skipped:', e)


def after_create():  # 자동 생성은 이 역할이 클러스터 관리자가 되므로 조원을 EKS 관리자로 등록한다
    eks = boto3.client('eks', region_name=REGION)
    o = outputs()
    for arn in ADMINS:
        try:
            eks.create_access_entry(clusterName=o['ClusterName'], principalArn=arn)
        except eks.exceptions.ResourceInUseException:
            pass
        eks.associate_access_policy(clusterName=o['ClusterName'], principalArn=arn,
                                    policyArn='arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy',
                                    accessScope={'type': 'cluster'})
    setup = os.environ.get('SETUP_PROJECT')
    if setup:  # db-setup.sh·eks-setup.sh 를 CodeBuild 에서 자동 실행 (약 5분, 끝나면 "준비 작업" 알림)
        boto3.client('codebuild', region_name=REGION).start_build(projectName=setup)
    notify('생성 완료', f'인프라 생성 완료. 서비스 주소: {o.get("AlbUrl", "-")}\n'
           'DB 준비와 긴급 정보 구성을 자동으로 시작했습니다(약 5분, 끝나면 "준비 작업" 알림). SOC 는 5분쯤 뒤 연결 확인하세요.')


def after_delete():  # cleanup.sh 3단계: DB 비밀값을 보관 기간 없이 지워 다음 날 같은 이름으로 다시 만들 수 있게 한다
    sm = boto3.client('secretsmanager', region_name=REGION)
    for s in ['hannctl-team3-db', 'hannctl-team3-db-app']:
        try:
            sm.delete_secret(SecretId=s, ForceDeleteWithoutRecovery=True)
        except Exception:
            pass
    notify('삭제 완료', '스택과 WAF 로그 그룹이 삭제되었습니다. 더 이상 요금이 나가지 않습니다.')


def handler(event, context):
    if event.get('source') == 'aws.cloudformation':
        d = event['detail']
        if STACK not in d.get('stack-id', ''):
            return
        s = d['status-details']['status']
        if s == 'CREATE_COMPLETE':
            after_create()
        elif s == 'DELETE_COMPLETE':
            after_delete()
        elif s in ('CREATE_FAILED', 'ROLLBACK_COMPLETE', 'ROLLBACK_FAILED', 'DELETE_FAILED'):
            notify(f'오류 {s}', 'CloudFormation 콘솔의 이벤트 탭을 확인하세요. 삭제 실패면 CloudShell 에서 bash cleanup.sh 를 실행하세요.')
        return
    {'create': create, 'warn': warn, 'delete': delete}[event['action']]()
