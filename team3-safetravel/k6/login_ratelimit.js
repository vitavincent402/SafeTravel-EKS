// WAF Login-RateLimit 검증 (성능 측정과 분리해서 실행)
// 기대: 같은 IP 에서 60초에 20회를 넘기면 Block 모드에서 403, Count 모드에서는 403 없음(로그에만 기록)
// 새 앱: 틀린 비밀번호 로그인은 401, 성공은 303. WAF 는 /login·/signup 을 합산해 센다(stack.yaml Login-RateLimit)
// 실행: k6 run -e BASE_URL=http://<ALB-DNS> -e EXPECT_MODE=block login_ratelimit.js
// /login 은 POST 폼 user=, pw= (새 앱 app.py 확인). 필요하면 LOGIN_METHOD, LOGIN_BODY 로 바꾼다
// 이 검증 직후 60초 안에 safetravel.js 를 같은 IP 에서 돌리면 setup 로그인이 막힐 수 있다
// 참고: AWS WAF rate 기반 규칙은 집계에 지연이 있어 정확히 21번째에서 막히지 않을 수 있음 [가능성 높음]
import http from 'k6/http';
import { check, sleep } from 'k6';
import { Counter } from 'k6/metrics';

const BASE_URL = (__ENV.BASE_URL || '').replace(/\/$/, '');
if (!BASE_URL) throw new Error('BASE_URL 환경변수가 필요합니다');
const METHOD = (__ENV.LOGIN_METHOD || 'POST').toUpperCase();
const BODY = __ENV.LOGIN_BODY || 'user=loadtest&pw=wrong-password';
const EXPECT_MODE = __ENV.EXPECT_MODE || 'block';

const blocked = new Counter('login_403');
const allowed = new Counter('login_not_403');

export const options = {
  scenarios: {
    login: { executor: 'constant-arrival-rate', rate: 1, timeUnit: '1s', duration: '90s',
             preAllocatedVUs: 2, maxVUs: 5 },
  },
  thresholds: EXPECT_MODE === 'block' ? { login_403: ['count>0'] } : { login_403: ['count<1'] },
};

http.setResponseCallback(http.expectedStatuses({ min: 200, max: 499 }));

export default function () {
  const params = { headers: { 'Content-Type': 'application/x-www-form-urlencoded' }, redirects: 0, tags: { name: 'login' } };
  const res = METHOD === 'GET' ? http.get(`${BASE_URL}/login`, params) : http.request(METHOD, `${BASE_URL}/login`, BODY, params);
  if (res.status === 403) blocked.add(1); else allowed.add(1);
  check(res, { 'no 5xx': (r) => r.status < 500 });
}
