# SafeTravel-EKS · 3조 3차 프로젝트

재난으로 접속이 폭주하고 그 틈에 공격이 들어와도 멈추지 않고, 공격은 탐지한 뒤 차단하는 AWS 인프라를 재현하는 저장소입니다.

- 따라하기: [team3-safetravel/GUIDE.md](team3-safetravel/GUIDE.md)
- 시나리오·시연 결과: [team3-safetravel/SCENARIO.md](team3-safetravel/SCENARIO.md)
- 구성: Route 53, WAF + ALB, EC2 Auto Scaling(메인), Amazon EKS(긴급 정보, Envoy Gateway, HPA), RDS MariaDB, Secrets Manager, SQS(계정 잠금), CloudWatch Logs · CloudFormation(`stack.yaml`)
- 자동 운영: 평일 09:05 생성, 17:30 삭제(`team3-safetravel/automation/`)

![전체 구조](team3-safetravel/img/architecture.png)

## 출처

`team3-safetravel` 폴더는 **멘토 저장소 [kimjhtlzk/hannctl_mentoring](https://github.com/kimjhtlzk/hannctl_mentoring/tree/main/team3-safetravel) 의 `team3-safetravel`** (커밋 `ae0f0c0`)을 원본으로 사용합니다. 인프라 템플릿, 스크립트, 가이드, 시나리오, 화면 이미지의 원작자는 멘토님이며, 멘토님 안내에 따라 내려받아 사용했습니다.

| 파일 | 원본 | 3조 변경 |
|---|---|---|
| `stack.yaml` | 멘토 저장소 | WAF 규칙 6개(`IOC-BlockList`, `Scanner-Paths`, `AWS-IpReputation`, `AWS-KnownBadInputs`, `AWS-LinuxRules`, `All-RateLimit`), Login-RateLimit 에 `/signup` 포함, WAF 로그 쿠키 가림, VPC Flow Logs, EKS API 허용 IP 파라미터 추가 — 파일 안 `[3조 추가]` 표시. 서버·데이터: DB 설정·앱 전용 계정·암호화/Multi-AZ 파라미터·HTTPS 옵션·도메인 A 레코드·회원가입/로그인 |
| `GUIDE.md` | 멘토 저장소 | 내려받기 주소 변경, 6-1단계(IOC 차단), EKS 허용 IP 안내 추가 — 본문 `[3조 추가]`/`[3조 수정]` 표시. DB 준비 단계, 업데이트 명령, 보강 파라미터 안내 추가 |
| `SCENARIO.md` | 멘토 저장소 | 서버·데이터 동작 설명 반영 |
| `cleanup.sh` | 멘토 저장소 | 앱 전용 DB 비밀 삭제 추가 |
| `db-setup.sh`, `db-reset.sh` | 3조 작성 | 새 파일 |
| `create-stack.sh` | 3조 작성 | 인증서·호스팅 영역을 조회해 도메인·HTTPS 포함 스택 생성 |
| `eks-setup.sh` | 멘토 저장소 | Envoy Gateway, PDB, 로그 수집기 추가 |
| `automation/` | 3조 작성 | 자동 생성·삭제, 자동 차단 |
| `img/` | 멘토 저장소 | 전체 구조도(`architecture.png`) 3조 추가 |

원본과의 차이는 이 저장소의 커밋 기록에서 볼 수 있습니다. 첫 커밋은 원본 그대로이고, 이후 커밋이 3조 변경분입니다.

## 팀

① 네트워크·보안 손영서, 혜진 · ② 서버·데이터 박유진, 최성림 · ③ 컨테이너 김만수 · ④ SOC 최준일
