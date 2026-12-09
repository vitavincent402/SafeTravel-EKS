# SafeTravel 4차 k6 부하 테스트 (서버·데이터)

새 앱(회원가입·로그인·DB 세션) 기준 성능 측정 스크립트. 기준 코드는 `team3-safetravel/stack.yaml` 안 app.py(main 10c2c90)와 `eks-setup.sh`.

> 상태: 문법 검사와 가짜 응답으로 흐름 점검만 했다. **실제 k6 실행·AWS 대상 실행은 아직 안 했다.** 첫 실행은 `PROFILE=smoke` 로 한다.

## 파일

| 파일 | 용도 |
| --- | --- |
| `safetravel.js` | 시나리오 A 일반 조회(본 지표) / 시나리오 B 가입·로그인(참고) |
| `login_ratelimit.js` | WAF Login-RateLimit 동작 확인(성능 측정과 분리) |
| `compare.py` | 전/후 결과 JSON 비교표(반복 실행 중앙값) |
| `run_conditions.md` | 실행마다 조건 한 줄 기록 |

## 측정 순서 (매 실행)

1. CloudShell 에서 `db-reset.sh` 실행 (측정 **전**)
2. k6 실행 (`results/` 폴더가 있어야 결과 JSON 이 저장된다: `mkdir -p results`)
3. CloudShell 에서 `db-reset.sh` 실행 (측정 **후**)
4. `run_conditions.md` 에 한 줄 기록

```bash
# 시나리오 A: 일반 조회 (본 지표)
k6 run -e BASE_URL=http://<ALB-DNS> -e PROFILE=smoke  -e RUN_LABEL=before-smoke-1  safetravel.js
k6 run -e BASE_URL=http://<ALB-DNS> -e PROFILE=step   -e RUN_LABEL=before-step-1   safetravel.js
k6 run -e BASE_URL=http://<ALB-DNS> -e PROFILE=steady -e RATE=100 -e RUN_LABEL=before-steady-1 safetravel.js

# 시나리오 B: 가입·로그인 (참고용, 따로 실행)
k6 run -e BASE_URL=http://<ALB-DNS> -e SCENARIO=signup -e RUN_LABEL=before-signup-1 safetravel.js

# 확장 시연 (선택)
k6 run -e BASE_URL=http://<ALB-DNS> -e PROFILE=autoscale -e RATE=<R> -e MIX=main=0.6,search=0.4 -e RUN_LABEL=demo-autoscale-1 safetravel.js

# 비교
python3 compare.py results/before-steady-*.json -- results/after-steady-*.json
```

## 설계

- **시나리오 A**: setup 에서 측정용 계정 `ACCOUNTS`개(기본 5)를 가입·로그인해 세션을 받고, 모든 VU 가 그 세션을 나눠 쓴다. 측정 루프 안 로그인 0%. 요청 종류는 `emergency`(EKS) / `main`(EC2, 로그인 상태) / `search`(EC2, 로그인 필요) 이고 `name` 태그로 나눈다.
- 도착률(arrival-rate) 고정. 목표 속도를 못 내면 `dropped_iterations` 가 0 보다 커지고 그 실행은 무효.
- **WAF 403** 은 오류율에서 빼고 `waf_blocked` 로 센다. 0 이 아니면 무효.
- **본문 검사**: 메인 화면은 DB 가 실패해도 200 이 나오므로 `DB 연결: 정상` + 로그아웃 버튼(로그인 유지)까지 봐야 `body_ok`. 검색은 `검색 결과` 문구, 긴급 정보는 `긴급 연락처` 문구.
- `session_lost`: 세션을 보냈는데 로그인 화면·401 이 나온 횟수(세션 조회 DB 실패 포함).
- 처리량은 측정 구간 요청 수 / 측정 구간 길이(setup·워밍업 제외). step·autoscale 은 `stage` 태그로 단계별 값이 결과 JSON 에 남는다.
- **시나리오 B** 는 8초마다 가입+로그인(분당 15회). WAF Login-RateLimit(같은 IP 1분 20회, `/login`·`/signup` 합산) 아래로 맞췄다. 가입·로그인 계산이 무거워 A 와 같이 돌리지 않는다.
- 세션 유효시간 1시간 > 가장 긴 프로필(15분).

## 미확정·담당자 확인 질문

- 요청 비율 `MIX`(기본 0.5/0.3/0.2)와 합격 기준(p95<500ms 등)은 근거 없는 초안 [추측].
- step 상한(200 RPS)·steady `RATE` 값은 smoke·step 결과를 보고 정한다.
- ① 네트워크·보안: k6 발생기 IP 가 All-RateLimit(1분 300회, 항상 Count)을 계속 넘겨 WAF 로그에 남는다. 측정 중 예외 처리할지, 그대로 둘지.
- ① / ③: k6 발생기를 어디서 돌릴지(CloudShell·별도 EC2·EKS 안) — 발생기 위치에 따라 지연·NAT 경유가 달라진다.
- 확장 시연(autoscale) 포함 여부는 팀 결정 대기. steady 측정 중에는 ASG·HPA 를 고정해 둘지도 확인 필요.
