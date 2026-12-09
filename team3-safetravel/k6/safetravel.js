// SafeTravel 4차 성능 측정 스크립트 (k6) — 회원가입·로그인이 들어간 새 앱 기준
// 기준 코드: vitavincent402/SafeTravel-EKS main 10c2c90 (team3-safetravel/stack.yaml 안 app.py, eks-setup.sh)
// 상태: 문법 검사만 함. 실제 k6 실행·AWS 대상 실행은 아직 안 함
//
// ▣ 측정 전·후 공통: CloudShell 에서 db-reset.sh 실행 (reset 하면 k6 계정도 지워지므로 setup 에서 매번 새로 가입한다)
//
// ▣ 시나리오 A 일반 조회 (본 지표, 전후 비교에 쓰는 값)
//   k6 run -e BASE_URL=http://<ALB-DNS> -e PROFILE=smoke  -e RUN_LABEL=before-smoke-1 safetravel.js
//   k6 run -e BASE_URL=https://<도메인> -e PROFILE=steady -e RATE=100 -e RUN_LABEL=after-steady-1 safetravel.js
//   PROFILE : smoke | step | steady | autoscale(확장 시연용, 선택 — 확장 시연을 할지는 미정)
//   RATE    : steady 의 초당 요청 수, autoscale 의 점프 후 목표(평시는 RATE/10)
//   MIX     : 요청 비율. 기본 emergency=0.5,main=0.3,search=0.2 [추측: 실제 비율 근거 없음]
//             EC2 만 겨냥하려면 -e MIX=main=0.6,search=0.4
//   ACCOUNTS: setup 에서 만드는 측정용 계정 수(기본 5, 최대 8). 모든 VU 가 이 계정들의 세션을 나눠 쓴다
//
// ▣ 시나리오 B 가입·로그인 (참고용, 별도 실행, 소량)
//   k6 run -e BASE_URL=... -e SCENARIO=signup -e RUN_LABEL=after-signup-1 safetravel.js
//   8초마다 가입 1회 + 로그인 1회 = 분당 15회. WAF Login-RateLimit(같은 IP 1분 20회, /login·/signup 합산) 아래로 맞춤
//
// 측정 루프 안에서는 로그인하지 않는다(로그인 비율 0%). 이유:
//   - 가입·로그인은 비밀번호 확인 계산이 무거워 t3.micro CPU 를 크게 쓴다 → 일반 조회 지표가 로그인 비용에 묻힌다
//   - /login·/signup 은 같은 IP 1분 20회 제한(WAF)에 걸린다
import http from 'k6/http';
import { check, sleep } from 'k6';
import { Counter, Rate } from 'k6/metrics';
import exec from 'k6/execution';

const BASE_URL = (__ENV.BASE_URL || '').replace(/\/$/, '');
if (!BASE_URL) throw new Error('BASE_URL 환경변수가 필요합니다');
const SCENARIO = __ENV.SCENARIO || 'lookup';
if (SCENARIO !== 'lookup' && SCENARIO !== 'signup') throw new Error(`알 수 없는 SCENARIO: ${SCENARIO}`);
const PROFILE = __ENV.PROFILE || 'smoke';
const RATE = parseInt(__ENV.RATE || '50', 10);
const RUN_LABEL = __ENV.RUN_LABEL || `${SCENARIO}-${PROFILE}-${Date.now()}`;
const ACCOUNTS = Math.min(8, Math.max(1, parseInt(__ENV.ACCOUNTS || '5', 10)));
const MIX_TEXT = __ENV.MIX || 'emergency=0.5,main=0.3,search=0.2';
const MIX = parseMix(MIX_TEXT);
// travel_alerts 시드(db-setup.sh)의 나라 이름. 결과 0건인 검색도 섞는다
const SEARCH_WORDS = ['가상국가 A', '가상국가 B', '가상국가 C', '가상국가 D', '가상국가', '없는나라'];
const FORM = { 'Content-Type': 'application/x-www-form-urlencoded' };

const wafBlocked = new Counter('waf_blocked');     // 403 = WAF 차단. 성능 오류와 분리
const sessionLost = new Counter('session_lost');   // 로그인 세션을 보냈는데 로그아웃 화면·401 이 나온 경우
const bodyOk = new Rate('body_ok');                // 상태코드뿐 아니라 본문까지 '정상'인 비율

function parseMix(s) {
  const out = [];
  let sum = 0;
  for (const part of s.split(',')) {
    const [k, v] = part.split('=');
    if (!['emergency', 'main', 'search'].includes(k)) throw new Error(`MIX 에 모르는 요청 종류: ${k}`);
    sum += parseFloat(v);
    out.push([k, sum]);
  }
  if (Math.abs(sum - 1) > 0.001) throw new Error(`MIX 합계가 1 이 아닙니다: ${sum}`);
  return out;
}

// ---- 부하 모양 (도착률 고정: 서버가 느려져도 보내는 속도는 그대로)
const STEP_LEVELS = [10, 25, 50, 100, 150, 200]; // [추측] smoke·첫 실행 결과를 보고 조정
function lookupScenario() {
  const base = { executor: 'ramping-arrival-rate', timeUnit: '1s', exec: 'lookup' };
  switch (PROFILE) {
    case 'smoke':
      return { ...base, executor: 'constant-arrival-rate', rate: 2, duration: '1m', preAllocatedVUs: 5, maxVUs: 20 };
    case 'step': { // 단계당 10초 올리고 110초 유지. stage 태그로 단계별 값을 따로 본다
      const stages = [];
      for (const s of STEP_LEVELS) stages.push({ target: s, duration: '10s' }, { target: s, duration: '110s' });
      return { ...base, startRate: STEP_LEVELS[0], stages, preAllocatedVUs: 50, maxVUs: 1000 };
    }
    case 'steady': // 워밍업 2분(phase:warmup) + 측정 8분
      return { ...base, startRate: Math.ceil(RATE / 4),
        stages: [{ target: RATE, duration: '2m' }, { target: RATE, duration: '8m' }],
        preAllocatedVUs: Math.max(20, RATE), maxVUs: Math.max(200, RATE * 10) };
    case 'autoscale': { // 확장 시연용(선택). 평시 RATE/10 3분 → 즉시 RATE 로 점프 → 12분 유지
      const low = Math.max(1, Math.round(RATE / 10));
      return { ...base, startRate: low,
        stages: [{ target: low, duration: '3m' }, { target: RATE, duration: '0s' }, { target: RATE, duration: '12m' }],
        preAllocatedVUs: Math.max(20, RATE), maxVUs: Math.max(200, RATE * 10) };
    }
    default:
      throw new Error(`알 수 없는 PROFILE: ${PROFILE}`);
  }
}

// 측정 구간 길이(초). compare.py 가 측정 구간 처리량을 계산할 때 쓴다
const MEASURE_SECONDS = { smoke: 60, step: 720, steady: 480, autoscale: 900 }[PROFILE];
const WARMUP_MS = PROFILE === 'steady' ? 120000 : 0;
const pad = (n) => String(n).padStart(3, '0');

function stageOf(elapsedMs) {
  if (PROFILE === 'step') return `s${pad(STEP_LEVELS[Math.min(STEP_LEVELS.length - 1, Math.floor(elapsedMs / 120000))])}`;
  if (PROFILE === 'autoscale') return elapsedMs < 180000 ? 'low' : `high${Math.min(3, Math.floor((elapsedMs - 180000) / 180000))}`; // 점프 후 3분 단위
  return 'all';
}

function lookupThresholds() {
  const t = {
    // 합격 기준 초안 [추측]. 측정 구간만 판단
    'http_req_duration{phase:measure,name:emergency}': ['p(95)<500', 'p(99)<1500'],
    'http_req_duration{phase:measure,name:main}': ['p(95)<500', 'p(99)<1500'],
    'http_req_duration{phase:measure,name:search}': ['p(95)<500', 'p(99)<1500'],
    'http_req_failed{phase:measure}': ['rate<0.01'],
    'body_ok{phase:measure}': ['rate>0.99'],
    'http_req_waiting{phase:measure}': ['p(95)<500'],
    'http_req_tls_handshaking{phase:measure}': ['p(95)<1000'],
    'http_reqs{phase:measure}': ['count>0'],
    'session_lost': ['count<1'],
    'waf_blocked': ['count<1'],        // 403 이 하나라도 있으면 이 실행은 무효
    'dropped_iterations': ['count<1'], // 발생기가 목표 도착률을 못 낸 경우(무효)
  };
  // 단계별 값이 요약 JSON 에 남도록 항상 통과하는 기준을 붙인다
  const stages = PROFILE === 'step' ? STEP_LEVELS.map((s) => `s${pad(s)}`)
    : PROFILE === 'autoscale' ? ['low', 'high0', 'high1', 'high2', 'high3'] : [];
  for (const s of stages) {
    for (const n of ['emergency', 'main', 'search']) t[`http_req_duration{stage:${s},name:${n}}`] = ['max>=0'];
    t[`http_req_failed{stage:${s}}`] = ['rate>=0'];
    t[`body_ok{stage:${s}}`] = ['rate>=0'];
    t[`http_reqs{stage:${s}}`] = ['count>=0'];
  }
  return t;
}

const COMMON = { summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'], tags: { run: RUN_LABEL } };
export const options = SCENARIO === 'signup' ? {
  ...COMMON,
  scenarios: { signup: { executor: 'constant-arrival-rate', exec: 'signupLogin', rate: 1, timeUnit: '8s',
    duration: __ENV.SIGNUP_DURATION || '3m', preAllocatedVUs: 2, maxVUs: 4 } },
  thresholds: {
    'http_req_duration{name:signup}': ['max>=0'],
    'http_req_duration{name:login}': ['max>=0'],
    'body_ok{name:signup}': ['rate>0.99'],
    'body_ok{name:login}': ['rate>0.99'],
    'waf_blocked': ['count<1'],
  },
} : {
  ...COMMON,
  scenarios: { lookup: lookupScenario() },
  setupTimeout: '3m',
  thresholds: lookupThresholds(),
};

// 403 은 WAF 차단이므로 http_req_failed 에서 빼고 waf_blocked 로 따로 센다. 303(로그인 성공 후 이동)은 정상
http.setResponseCallback(http.expectedStatuses({ min: 200, max: 399 }, 403));

// ---- 가입·로그인 (setup 과 시나리오 B 가 함께 쓴다)
function newUser(tag) {
  // 아이디 규칙: 영문·숫자 4~30자. 실행마다 겹치지 않게 시각·난수를 넣는다. 비밀번호는 실행 중에만 쓰고 버린다
  const id = `k6${tag}${Date.now().toString(36)}${Math.floor(Math.random() * 1e6).toString(36)}`.slice(0, 30);
  const pw = `Pw${Math.random().toString(36).slice(2)}${Date.now().toString(36)}`.slice(0, 40);
  return { id, pw };
}

function signup(u, tags) {
  const t = { ...tags, name: 'signup' };
  const res = http.post(`${BASE_URL}/signup`, { name: 'k6 측정', user: u.id, pw: u.pw, pw2: u.pw },
    { headers: FORM, redirects: 0, timeout: '30s', responseType: 'text', tags: t });
  if (res.status === 403) wafBlocked.add(1, t);
  const ok = res.status === 200 && String(res.body).includes('가입했습니다');
  bodyOk.add(ok, t);
  check(res, { 'signup 200 가입했습니다': () => ok }, t);
  return ok;
}

function login(u, tags) {
  // 성공: 303 + Set-Cookie sid (유효 1시간). 실패: 401
  const t = { ...tags, name: 'login' };
  const res = http.post(`${BASE_URL}/login`, { user: u.id, pw: u.pw },
    { headers: FORM, redirects: 0, timeout: '30s', tags: t });
  if (res.status === 403) wafBlocked.add(1, t);
  const sid = res.cookies.sid && res.cookies.sid.length ? res.cookies.sid[0].value : '';
  const ok = res.status === 303 && sid !== '';
  bodyOk.add(ok, t);
  check(res, { 'login 303 + sid': () => ok }, t);
  return ok ? sid : '';
}

// 시나리오 A: 측정 시작 전에 계정 ACCOUNTS 개를 만들고 세션을 받아 둔다(VU 마다 로그인하지 않음).
// 가입+로그인 = 계정당 2회 → 5개면 10회(WAF 1분 20회 아래). 계정 사이 3초 쉼
// setup 요청은 phase:setup 태그라 합격 기준·비교 값에 들어가지 않는다
export function setup() {
  if (SCENARIO !== 'lookup') return {};
  const sids = [];
  for (let i = 0; i < ACCOUNTS; i++) {
    const u = newUser(`s${i}`);
    if (!signup(u, { phase: 'setup' })) throw new Error(`setup 가입 실패(${i}). db-reset.sh 이후 DB·WAF 상태를 확인하세요`);
    const sid = login(u, { phase: 'setup' });
    if (!sid) throw new Error(`setup 로그인 실패(${i})`);
    sids.push(sid);
    sleep(3);
  }
  // 세션 유효시간 1시간: 가장 긴 프로필(autoscale 15분)보다 길다
  return { sids };
}

function pick() {
  const r = Math.random();
  for (const [k, upTo] of MIX) if (r < upTo) return k;
  return MIX[MIX.length - 1][0];
}

export function lookup(data) {
  const elapsed = Date.now() - exec.scenario.startTime;
  const phase = elapsed < WARMUP_MS ? 'warmup' : 'measure';
  const name = pick();
  const tags = { name, phase, stage: stageOf(elapsed) };
  const sid = data.sids[exec.vu.idInTest % data.sids.length];
  const params = { tags, timeout: '10s', redirects: 0, responseType: 'text' };
  let res;
  let ok = false;

  if (name === 'emergency') { // EKS nginx 정적 화면. 로그인 불필요
    res = http.get(`${BASE_URL}/emergency/`, params);
    ok = res.status === 200 && String(res.body).includes('긴급 연락처');
  } else if (name === 'main') { // EC2. DB 실패여도 200 이 나오므로 본문으로 판정
    res = http.get(`${BASE_URL}/`, { ...params, headers: { Cookie: `sid=${sid}` } });
    const b = String(res.body);
    const loggedIn = b.includes('action=/logout');
    if (res.status === 200 && !loggedIn) sessionLost.add(1, tags); // 세션 조회 DB 실패도 여기로 온다
    ok = res.status === 200 && b.includes('DB 연결</b>: 정상') && loggedIn;
  } else { // search: 로그인 필요(없으면 401), DB 실패는 503
    const q = SEARCH_WORDS[Math.floor(Math.random() * SEARCH_WORDS.length)];
    res = http.get(`${BASE_URL}/search?q=${encodeURIComponent(q)}`, { ...params, headers: { Cookie: `sid=${sid}` } });
    if (res.status === 401) sessionLost.add(1, tags);
    ok = res.status === 200 && String(res.body).includes('검색 결과');
  }

  if (res.status === 403) wafBlocked.add(1, tags);
  bodyOk.add(ok, tags);
  check(res, { [`${name} 정상`]: () => ok }, tags);
}

// 시나리오 B: 가입 → 로그인 → 메인 1회(세션 확인). 소요시간은 참고값
export function signupLogin() {
  const tags = { phase: 'measure' };
  const u = newUser(`b${exec.vu.idInTest}`);
  if (!signup(u, tags)) return;
  const sid = login(u, tags);
  if (!sid) return;
  const t = { ...tags, name: 'main_after_login' };
  const res = http.get(`${BASE_URL}/`, { headers: { Cookie: `sid=${sid}` }, redirects: 0, timeout: '10s', responseType: 'text', tags: t });
  if (res.status === 403) wafBlocked.add(1, t);
  bodyOk.add(res.status === 200 && String(res.body).includes('action=/logout'), t);
}

export function handleSummary(data) {
  const out = {};
  out[`results/${RUN_LABEL}.json`] = JSON.stringify({
    run: RUN_LABEL, scenario: SCENARIO, profile: SCENARIO === 'lookup' ? PROFILE : null, rate: RATE,
    base_url: BASE_URL, mix: MIX_TEXT, accounts: ACCOUNTS,
    measure_seconds: SCENARIO === 'lookup' ? MEASURE_SECONDS : null,
    finished_at: new Date().toISOString(), data,
  }, null, 2);
  out.stdout = `\n[${RUN_LABEL}] 결과 저장: results/${RUN_LABEL}.json\n`;
  return out;
}
