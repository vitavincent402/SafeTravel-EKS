#!/usr/bin/env bash
# SafeTravel 긴급 정보(EKS) 구성 스크립트
# 사용법: AWS CloudShell 에서  bash eks-setup.sh
# 하는 일: kubectl 연결 → Namespace·ConfigMap·Deployment·Service·HPA·부하 발생기 생성
#          → 노드 그룹을 ALB 대상 그룹에 연결(/emergency → NodePort 30080) → 동작 확인
# 여러 번 실행해도 같은 결과가 된다.
set -euo pipefail
export AWS_REGION=ap-northeast-2 AWS_DEFAULT_REGION=ap-northeast-2 AWS_PAGER=""
STACK=hannctl-team3
NS=safetravel

step() { echo; echo "━━━ [$1] $2"; }
out()  { aws cloudformation describe-stacks --stack-name "$STACK" \
           --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text; }

# ----------------------------------------------------------------------------
step 1/6 "CloudFormation 스택 정보 읽기"
status=$(aws cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo "없음")
case "$status" in
  CREATE_COMPLETE|UPDATE_COMPLETE) ;;
  *) echo "  스택 상태가 '$status' 입니다. CloudFormation 콘솔에서 CREATE_COMPLETE 가 된 뒤 다시 실행하세요."; exit 1 ;;
esac
ALB=$(out AlbUrl); CLUSTER=$(out ClusterName); NG=$(out NodeGroupName); TG=$(out EmergencyTargetGroupArn)
FB_ROLE=$(out FluentBitRoleArn)   # [3조 추가] 로그 수집 Pod 에 붙일 IRSA 역할
echo "  서비스 주소 : $ALB"
echo "  EKS 클러스터: $CLUSTER  /  노드 그룹: $NG"

# ----------------------------------------------------------------------------
step 2/6 "kubectl 을 EKS 클러스터에 연결"
aws eks update-kubeconfig --name "$CLUSTER" --alias hannctl-team3 >/dev/null
kubectl wait --for=condition=Ready nodes --all --timeout=300s >/dev/null
kubectl get nodes -o wide

# ----------------------------------------------------------------------------
step 3/6 "Kubernetes 리소스 만들기 (Namespace · ConfigMap · Deployment · Service · HPA · 부하 발생기)"
# [3조 추가] Envoy Gateway 설치: 요청 하나하나를 Pod 에 나눠 주는 입구(Gateway API). 이미 있으면 그대로 둔다
EG_VERSION=v1.10.0
kubectl apply --server-side -f "https://github.com/envoyproxy/gateway/releases/download/${EG_VERSION}/install.yaml" >/dev/null
kubectl wait --for=condition=Available deployment/envoy-gateway -n envoy-gateway-system --timeout=300s
sed -e "s#__ALB__#${ALB}#g" -e "s#__FLUENTBIT_ROLE__#${FB_ROLE}#g" <<'YAML' | kubectl apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: safetravel
---
# 긴급 정보 화면(index.html)과 nginx 설정
apiVersion: v1
kind: ConfigMap
metadata:
  name: emergency-page
  namespace: safetravel
data:
  default.conf: |
    server {
      listen 80;
      absolute_redirect off;
      location = /emergency/healthz { default_type text/plain; return 200 "ok\n"; }
      location = /emergency/pod     { default_type text/plain; return 200 "$hostname\n"; }
      location = /emergency         { return 301 /emergency/; }
      location /emergency/          { alias /usr/share/nginx/html/emergency/; index index.html; }
    }
  index.html: |
    <!doctype html><html lang="ko"><meta charset="utf-8"><title>SafeTravel 긴급 정보</title>
    <style>body{font-family:sans-serif;max-width:720px;margin:30px auto;padding:0 16px}
    .alert{background:#c62828;color:#fff;border-radius:8px;padding:14px 16px}
    .box{background:#f2f5fa;border-radius:8px;padding:12px 16px;margin:12px 0} td,th{padding:6px 10px;border-bottom:1px solid #ddd;text-align:left}</style>
    <h1>🚨 SafeTravel 긴급 정보</h1>
    <div class="alert"><b>[여행경보 3단계 · 출국 권고]</b> 가상국가 A 에서 규모 7.1 지진 발생. 해안 지역은 즉시 고지대로 대피하세요.</div>
    <h3>긴급 연락처</h3>
    <table><tr><th>구분</th><th>번호</th></tr>
    <tr><td>외교부 영사콜센터 (24시간)</td><td>+82-2-3210-0404</td></tr>
    <tr><td>현지 경찰 · 구급 (가상국가 A)</td><td>112 · 119</td></tr></table>
    <h3>대피 안내</h3>
    <ol><li>건물 밖 넓은 곳으로 이동하고 엘리베이터는 쓰지 않습니다.</li>
    <li>해안가에서는 쓰나미에 대비해 고지대로 이동합니다.</li>
    <li>가족에게 현재 위치와 안전 여부를 알립니다.</li></ol>
    <div class="box">이 화면을 보낸 Pod: <b id="pod">확인 중…</b></div>
    <p><a href="/">← SafeTravel 메인으로</a></p>
    <script>fetch('/emergency/pod').then(r=>r.text()).then(t=>document.getElementById('pod').textContent=t)</script>
    </html>
---
# Deployment: 긴급 정보 화면을 보여 주는 nginx Pod 를 항상 지정한 개수만큼 유지한다
apiVersion: apps/v1
kind: Deployment
metadata:
  name: emergency
  namespace: safetravel
spec:
  replicas: 2
  selector:
    matchLabels: { app: emergency }
  template:
    metadata:
      labels: { app: emergency }
    spec:
      topologySpreadConstraints:
        # [3조 추가] 하드 규칙: 두 영역에 반드시 나눔. 비우는 중인 노드는 빼고, 같은 버전 파드끼리만 셈
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          whenUnsatisfiable: DoNotSchedule
          nodeTaintsPolicy: Honor
          matchLabelKeys: ["pod-template-hash"]
          labelSelector:
            matchLabels: { app: emergency }
      containers:
        - name: nginx
          image: public.ecr.aws/nginx/nginx:stable-alpine
          ports: [{ containerPort: 80 }]
          resources:
            requests: { cpu: 10m, memory: 32Mi }
            limits:   { cpu: 200m, memory: 64Mi }
          readinessProbe:
            httpGet: { path: /emergency/healthz, port: 80 }
            periodSeconds: 5
          livenessProbe:
            httpGet: { path: /emergency/healthz, port: 80 }
            periodSeconds: 10
            failureThreshold: 3
          # [3조 추가] 종료 전 10초 대기: Envoy 목록에서 먼저 빠진 뒤 꺼져서 503 이 안 남
          lifecycle:
            preStop:
              exec: { command: ["sh", "-c", "sleep 10"] }
          volumeMounts:
            - { name: conf, mountPath: /etc/nginx/conf.d }
            - { name: page, mountPath: /usr/share/nginx/html/emergency }
      volumes:
        - name: conf
          configMap: { name: emergency-page, items: [{ key: default.conf, path: default.conf }] }
        - name: page
          configMap: { name: emergency-page, items: [{ key: index.html, path: index.html }] }
---
# Service: [3조 추가] 클러스터 안에서만 쓰는 창구. 노드 30080 은 Envoy 가 받고, Envoy 가 요청마다 이 Service 의 Pod 에 나눠 준다
apiVersion: v1
kind: Service
metadata:
  name: emergency
  namespace: safetravel
spec:
  type: ClusterIP
  selector: { app: emergency }
  ports:
    - { port: 80, targetPort: 80 }
---
# [3조 추가] Envoy 설정: 노드 30080 으로 받고(로드밸런서 추가 생성 안 함), 2개를 가용 영역에 나눠 두고, 한 번에 1개씩만 내보낸다
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: emergency-proxy
  namespace: safetravel
spec:
  provider:
    type: Kubernetes
    kubernetes:
      envoyDeployment:
        replicas: 2
        pod:
          labels: { app: envoy-emergency }
          topologySpreadConstraints:
            # [3조 추가] 하드 규칙: Envoy 2개를 두 영역에 반드시 나눔 (노드 하나가 죽어도 입구가 남음)
            - maxSkew: 1
              topologyKey: topology.kubernetes.io/zone
              whenUnsatisfiable: DoNotSchedule
              nodeTaintsPolicy: Honor
              matchLabelKeys: ["pod-template-hash"]
              labelSelector:
                matchLabels: { app: envoy-emergency }
      envoyPDB:
        maxUnavailable: 1
      envoyService:
        type: NodePort
        externalTrafficPolicy: Cluster
        patch:
          type: StrategicMerge
          value:
            spec:
              ports:
                - port: 80
                  nodePort: 30080
---
# [3조 추가] 입구 종류: Envoy Gateway 가 관리한다
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: eg
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
---
# [3조 추가] 입구: 80 으로 받는다. 위 EnvoyProxy 설정대로 Envoy Pod 를 띄운다
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: emergency-gw
  namespace: safetravel
spec:
  gatewayClassName: eg
  infrastructure:
    parametersRef:
      group: gateway.envoyproxy.io
      kind: EnvoyProxy
      name: emergency-proxy
  listeners:
    - name: http
      protocol: HTTP
      port: 80
---
# [3조 추가] 안내판: /emergency 로 시작하는 요청은 emergency Service 로 보낸다 (요청마다 Pod 를 고른다)
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: emergency
  namespace: safetravel
spec:
  parentRefs: [{ name: emergency-gw }]
  rules:
    - matches: [{ path: { type: PathPrefix, value: /emergency } }]
      backendRefs: [{ name: emergency, port: 80 }]
---
# HPA: Pod CPU 평균이 요청량의 50% 를 넘으면 Pod 를 늘린다 (2개 ~ 8개)
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: emergency
  namespace: safetravel
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: emergency }
  minReplicas: 2
  maxReplicas: 8
  metrics:
    - type: Resource
      resource: { name: cpu, target: { type: Utilization, averageUtilization: 50 } }
  behavior:
    scaleDown: { stabilizationWindowSeconds: 60 }
---
# PDB: 노드를 비울 때 긴급 정보 Pod 를 한 번에 1개씩만 내보낸다
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: emergency-pdb
  namespace: safetravel
spec:
  maxUnavailable: 1
  selector:
    matchLabels: { app: emergency }
---
# 부하 발생기: 평소에는 0개. 재난 상황을 재현할 때 개수를 늘리면 ALB 로 요청을 쏟아낸다
apiVersion: apps/v1
kind: Deployment
metadata:
  name: loadgen
  namespace: safetravel
spec:
  replicas: 0
  selector:
    matchLabels: { app: loadgen }
  template:
    metadata:
      labels: { app: loadgen }
    spec:
      containers:
        - name: loadgen
          image: public.ecr.aws/docker/library/busybox:stable
          # 긴급 정보 화면으로 20줄, 메인 화면으로 10줄의 요청을 쉬지 않고 보낸다
          command: ["sh", "-c", "for i in $(seq 1 20); do (while true; do wget -q -O /dev/null __ALB__/emergency/; done) & done; for i in $(seq 1 10); do (while true; do wget -q -O /dev/null __ALB__/; done) & done; wait"]
          resources:
            requests: { cpu: 100m, memory: 32Mi }
            limits:   { cpu: 500m, memory: 128Mi }
---
# [3조 추가] 로그 수집용 방
apiVersion: v1
kind: Namespace
metadata:
  name: logging
---
# [3조 추가] 로그 수집 Pod 의 신분증. 명찰(annotation)로 IRSA 역할을 연결한다
apiVersion: v1
kind: ServiceAccount
metadata:
  name: fluent-bit
  namespace: logging
  annotations:
    eks.amazonaws.com/role-arn: __FLUENTBIT_ROLE__
---
# [3조 추가] 로그 수집기 설정: 긴급 정보 nginx 로그 파일을 읽어서 CloudWatch 로 보낸다
apiVersion: v1
kind: ConfigMap
metadata:
  name: fluent-bit-config
  namespace: logging
data:
  fluent-bit.conf: |
    [SERVICE]
        Flush         5
        Log_Level     info
        Parsers_File  /config/parsers.conf
    [INPUT]
        Name              tail
        Tag               emergency.*
        Path              /var/log/containers/emergency-*_safetravel_nginx-*.log
        Parser            cri
        DB                /var/fluent-bit/state/emergency.db
        Mem_Buf_Limit     5MB
        Refresh_Interval  10
    [FILTER]
        Name     grep
        Match    emergency.*
        # 요청 줄이 정확히 healthz 이고 200 인 상태 검사만 뺀다 (User-Agent 등에 넣은 글자로는 못 숨김)
        Exclude  log ^\S+\s-\s\S+\s\[[^\]]+\]\s"(GET|HEAD)\s/emergency/healthz\sHTTP/[0-9.]+"\s200\s
    [OUTPUT]
        Name               cloudwatch_logs
        Match              emergency.*
        region             ap-northeast-2
        log_group_name     /hannctl/team3/eks-emergency
        log_stream_prefix  eks-
        auto_create_group  false
  parsers.conf: |
    [PARSER]
        Name         cri
        Format       regex
        Regex        ^(?<time>[^ ]+) (?<stream>stdout|stderr) (?<logtag>[^ ]*) (?<log>.*)$
        Time_Key     time
        Time_Format  %Y-%m-%dT%H:%M:%S.%L%z
---
# [3조 추가] 로그 수집기: 노드마다 1개씩 떠서 그 노드의 긴급 정보 로그를 읽어 보낸다
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: fluent-bit
  namespace: logging
spec:
  selector:
    matchLabels: { app: fluent-bit }
  template:
    metadata:
      labels: { app: fluent-bit }
    spec:
      serviceAccountName: fluent-bit
      containers:
        - name: fluent-bit
          image: public.ecr.aws/aws-observability/aws-for-fluent-bit:stable
          command: ["/fluent-bit/bin/fluent-bit", "-c", "/config/fluent-bit.conf"]
          resources:
            requests: { cpu: 50m, memory: 64Mi }
            limits:   { cpu: 200m, memory: 128Mi }
          volumeMounts:
            - { name: config, mountPath: /config }
            - { name: varlog, mountPath: /var/log, readOnly: true }
            - { name: state, mountPath: /var/fluent-bit/state }
      volumes:
        - name: config
          configMap: { name: fluent-bit-config }
        - name: varlog
          hostPath: { path: /var/log }
        - name: state
          hostPath: { path: /var/fluent-bit/state, type: DirectoryOrCreate }
YAML

# ----------------------------------------------------------------------------
step 4/6 "긴급 정보 Pod 준비 대기"
kubectl -n "$NS" rollout status deploy/emergency --timeout=180s
# [3조 추가] Envoy 입구가 준비될 때까지 기다린다 (Envoy Pod 2개와 노드 30080 문이 만들어짐)
kubectl -n "$NS" wait --for=condition=Programmed gateway/emergency-gw --timeout=180s
kubectl -n logging rollout status ds/fluent-bit --timeout=120s   # [3조 추가] 노드마다 로그 수집기가 뜰 때까지 기다린다

# ----------------------------------------------------------------------------
step 5/6 "노드 그룹을 ALB 대상 그룹에 연결 (/emergency → 노드의 30080 포트)"
ASG=$(aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" \
        --query 'nodegroup.resources.autoScalingGroups[0].name' --output text)
aws autoscaling attach-load-balancer-target-groups --auto-scaling-group-name "$ASG" --target-group-arns "$TG"
echo "  노드 그룹 Auto Scaling 그룹: $ASG → 대상 그룹 연결 완료. 상태 검사 통과 대기…"
for i in $(seq 1 36); do
  healthy=$(aws elbv2 describe-target-health --target-group-arn "$TG" \
              --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)
  [ "$healthy" -ge 2 ] && break
  sleep 5
done
aws elbv2 describe-target-health --target-group-arn "$TG" \
  --query 'TargetHealthDescriptions[].[Target.Id,Target.Port,TargetHealth.State]' --output table

# ----------------------------------------------------------------------------
step 6/6 "동작 확인"
kubectl -n "$NS" get deploy,svc,hpa,pods -o wide
# [3조 추가] Envoy 입구 확인: 입구·안내판 상태, Envoy Pod 가 어느 노드에 있는지, 노드 30080 문
kubectl -n "$NS" get gateway,httproute
kubectl -n envoy-gateway-system get pods,svc -l gateway.envoyproxy.io/owning-gateway-name=emergency-gw -o wide
kubectl -n logging get ds,pods -o wide   # [3조 추가] 로그 수집기: 노드 수만큼 떠 있어야 한다
echo
printf '  메인 화면      %s/            → HTTP %s\n' "$ALB" "$(curl -s -o /dev/null -w '%{http_code}' "$ALB/")"
printf '  긴급 정보 화면 %s/emergency/  → HTTP %s\n' "$ALB" "$(curl -s -o /dev/null -w '%{http_code}' "$ALB/emergency/")"
# [3조 추가] 요청 분산 확인: 10번 요청해서 응답한 Pod 이름을 센다 (한 Pod 에 몰리지 않고 섞이면 정상)
echo "  긴급 정보 응답 Pod (10번 요청):"
for i in $(seq 1 10); do curl -s "$ALB/emergency/pod"; done | sort | uniq -c
# [3조 추가] 로그 수집 확인: 방금 보낸 요청 로그가 CloudWatch 에 도착했는지 본다
echo "  CloudWatch 로그 스트림 (fluent-bit 가 보낸 것):"
sleep 10
aws logs describe-log-streams --log-group-name /hannctl/team3/eks-emergency \
  --query 'logStreams[].logStreamName' --output text \
  || echo "  (로그 그룹 없음: 스택에 EksAppLogGroup 이 있는지 확인)"
# 운영 중에 쓸 서비스 주소(ALB)와 WAF 로그 요약 명령(waflog)을 저장한다
cat > ~/team3.env <<ENV
export AWS_REGION=ap-northeast-2 AWS_PAGER=""
export ALB=$ALB
ENV
cat >> ~/team3.env <<'ENV'
# waflog [분]: 최근 N분(기본 10분) 동안 WAF 가 탐지(COUNT)하거나 차단(BLOCK)한 요청을 규칙·IP·주소별로 센다
waflog() {
  aws logs filter-log-events --log-group-name aws-waf-logs-hannctl-team3 \
    --start-time $(( ($(date +%s) - ${1:-10} * 60) * 1000 )) \
    --filter-pattern '{ $.action = "BLOCK" || $.nonTerminatingMatchingRules[0].action = "COUNT" }' --output json |
  jq -r '.events[].message | fromjson |
    [ (if .action == "BLOCK" then "차단(BLOCK)" else "탐지(COUNT)" end),
      (if .action == "BLOCK" then .terminatingRuleId else (.nonTerminatingMatchingRules | map(.ruleId) | join(",")) end),
      .httpRequest.clientIp, .httpRequest.httpMethod, .httpRequest.uri ] | @tsv' |
  sort | uniq -c | sort -rn
}
ENV
echo
echo "완료. 서비스 주소와 waflog 명령을 불러온 뒤 GUIDE.md 의 다음 단계로 진행하세요:"
echo "  source ~/team3.env && echo \$ALB"
