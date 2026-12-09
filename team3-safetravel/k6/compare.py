#!/usr/bin/env python3
"""k6 결과 JSON 비교 (safetravel.js 시나리오 A 일반 조회 결과용)
사용: python3 compare.py results/before-steady-*.json -- results/after-steady-*.json
각 그룹(전/후)의 반복 실행 중앙값을 요청 종류별로 표로 출력한다.
처리량은 측정 구간 요청 수 / 측정 구간 길이(measure_seconds)로 계산한다(setup·워밍업 제외)."""
import json, statistics, sys

DUR = "http_req_duration{phase:measure,name:%s}"
KEYS = []
for n in ("emergency", "main", "search"):
    for label, stat in (("p50", "med"), ("p95", "p(95)"), ("p99", "p(99)")):
        KEYS.append((f"{n} {label} (ms)", DUR % n, stat))
KEYS += [
    ("TTFB p95 (ms)", "http_req_waiting{phase:measure}", "p(95)"),
    ("TLS handshake p95 (ms)", "http_req_tls_handshaking{phase:measure}", "p(95)"),
    ("오류율(상태코드)", "http_req_failed{phase:measure}", "rate"),
    ("본문 정상 비율", "body_ok{phase:measure}", "rate"),
    ("처리량 rps(측정 구간)", "@throughput", None),
    ("정상 처리량 rps(측정 구간)", "@good_throughput", None),
    ("세션 끊김", "session_lost", "count"),
    ("WAF 403", "waf_blocked", "count"),
    ("dropped iterations", "dropped_iterations", "count"),
]


def load(paths):
    runs = []
    for p in paths:
        with open(p, encoding="utf-8") as f:
            d = json.load(f)
        if d.get("scenario", "lookup") != "lookup":
            sys.exit(f"{p}: 시나리오 A(lookup) 결과만 비교합니다")
        runs.append(d)
    return runs


def value(run, metric, stat):
    m = run["data"]["metrics"]
    sec = run.get("measure_seconds")
    if metric == "@throughput":
        c = m.get("http_reqs{phase:measure}", {}).get("values", {}).get("count")
        return c / sec if c is not None and sec else None
    if metric == "@good_throughput":
        p = m.get("body_ok{phase:measure}", {}).get("values", {}).get("passes")
        return p / sec if p is not None and sec else None
    return m.get(metric, {}).get("values", {}).get(stat)


def median(runs, metric, stat):
    vals = [v for v in (value(r, metric, stat) for r in runs) if v is not None]
    return statistics.median(vals) if vals else None


def main(argv):
    if "--" not in argv:
        sys.exit(__doc__)
    i = argv.index("--")
    before, after = load(argv[:i]), load(argv[i + 1:])
    for name, runs in (("전", before), ("후", after)):
        profiles = {(r.get("profile"), r.get("rate"), r.get("mix")) for r in runs}
        if len(profiles) > 1:
            print(f"[경고] {name} 그룹 안에 조건이 다른 실행이 섞여 있음: {profiles}")
    if {(r.get("profile"), r.get("rate"), r.get("mix")) for r in before} != {(r.get("profile"), r.get("rate"), r.get("mix")) for r in after}:
        print("[경고] 전/후 실행 조건(profile·rate·mix)이 다릅니다")
    print(f"| 지표 | 개선 전 (n={len(before)}) | 개선 후 (n={len(after)}) | 변화 |")
    print("| --- | --- | --- | --- |")
    for label, metric, stat in KEYS:
        b, a = median(before, metric, stat), median(after, metric, stat)
        rate = stat == "rate"
        fmt = lambda v: "-" if v is None else (f"{v:.4f}" if rate else f"{v:.1f}")
        delta = "-" if not b or a is None else f"{(a - b) / b * 100:+.1f}%"
        print(f"| {label} | {fmt(b)} | {fmt(a)} | {delta} |")


if __name__ == "__main__":
    main(sys.argv[1:])
