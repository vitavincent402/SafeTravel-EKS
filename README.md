# SafeTravel-EKS · 3조 3차 프로젝트

재난으로 접속이 폭주하고 그 틈에 공격이 들어와도 멈추지 않고, 공격은 탐지한 뒤 차단하는 AWS 인프라를 재현하는 저장소입니다.

- 따라하기: [team3-safetravel/GUIDE.md](team3-safetravel/GUIDE.md)
- 시나리오: [team3-safetravel/SCENARIO.md](team3-safetravel/SCENARIO.md)
- 구성: WAF + ALB, EC2 Auto Scaling(메인), Amazon EKS(긴급 정보, HPA), RDS MariaDB, Secrets Manager, CloudWatch Logs · CloudFormation(`stack.yaml`)

## 출처

`team3-safetravel` 폴더는 멘토 저장소 [kimjhtlzk/hannctl_mentoring](https://github.com/kimjhtlzk/hannctl_mentoring/tree/main/team3-safetravel) 의 `team3-safetravel` 을 받아 사용한 것이며, 아래 항목을 추가했습니다.

- WAF 규칙: `IOC-BlockList`(SOC 가 확인한 공격 IP 차단), `AWS-IpReputation`(AWS IP 평판 목록), `All-RateLimit`(봇 대량 요청 관찰, 항상 Count)
- VPC Flow Logs(거부된 접속만 기록)
- EKS API 공개 엔드포인트 허용 IP 파라미터 `EksApiAllowedCidrs`
- GUIDE.md: 내려받기 주소, 6-1단계(IOC 차단), EKS 허용 IP 안내

## 팀

① 네트워크·보안 손영서, 혜진 · ② 서버·데이터 박유진, 최성림 · ③ 컨테이너 김만수 · ④ SOC 최준일
