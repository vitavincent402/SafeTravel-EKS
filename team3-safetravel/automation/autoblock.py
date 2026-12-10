"""[3조 추가] SOC 자동 차단 Lambda.
10분 안에 WAF 차단이 THRESHOLD 회 이상 나온 공인 IPv4 를 IOC 차단 목록(IP 집합)에 넣는다.
안전장치: 한 번에 MAX_PER_RUN 개, 목록 전체 MAX_TOTAL 개까지 / ALLOWLIST·우리 NAT IP 는 절대 안 넣음 / DRY_RUN=1 이면 기록만 한다.
스택이 없으면(IP 집합이 없으면) 아무 일도 하지 않는다.
"""
import ipaddress
import json
import os
import time
from collections import Counter

import boto3

REGION = os.environ.get("AWS_REGION", "ap-northeast-2")
LOG_GROUP = os.environ.get("WAF_LOG_GROUP", "aws-waf-logs-hannctl-team3")
IOC_NAME = os.environ.get("IOC_SET_NAME", "hannctl-team3-ioc-block")
NAT_NAME = os.environ.get("NAT_SET_NAME", "hannctl-team3-nat-ip")
THRESHOLD = int(os.environ.get("THRESHOLD", "20"))
WINDOW_SEC = int(os.environ.get("WINDOW_SEC", "600"))
MAX_PER_RUN = int(os.environ.get("MAX_PER_RUN", "5"))
MAX_TOTAL = int(os.environ.get("MAX_TOTAL", "200"))
DRY_RUN = os.environ.get("DRY_RUN", "0") == "1"
ALLOWLIST = [x.strip() for x in os.environ.get("ALLOWLIST", "").split(",") if x.strip()]

waf = boto3.client("wafv2", region_name=REGION)
logs = boto3.client("logs", region_name=REGION)


def find_set(name):
    token = None
    while True:
        r = waf.list_ip_sets(Scope="REGIONAL", Limit=100, **({"NextMarker": token} if token else {}))
        for s in r["IPSets"]:
            if s["Name"] == name:
                return s["Id"]
        token = r.get("NextMarker")
        if not token:
            return None


def allowed_nets(nat_id):
    nets = []
    for a in ALLOWLIST:
        try:
            nets.append(ipaddress.ip_network(a, strict=False))
        except ValueError:
            pass
    if nat_id:
        for a in waf.get_ip_set(Name=NAT_NAME, Scope="REGIONAL", Id=nat_id)["IPSet"]["Addresses"]:
            nets.append(ipaddress.ip_network(a, strict=False))
    return nets


def candidates():
    start = int((time.time() - WINDOW_SEC) * 1000)
    counts, kw = Counter(), {}
    while True:
        r = logs.filter_log_events(logGroupName=LOG_GROUP, startTime=start,
                                   filterPattern='{ $.action = "BLOCK" }', **kw)
        for e in r["events"]:
            try:
                m = json.loads(e["message"])
            except ValueError:
                continue
            if m.get("terminatingRuleId") == "IOC-BlockList":   # 이미 목록에 있는 IP 의 차단은 세지 않는다
                continue
            ip = (m.get("httpRequest") or {}).get("clientIp")
            if ip:
                counts[ip] += 1
        kw = {"nextToken": r["nextToken"]} if r.get("nextToken") else None
        if not kw:
            break
    return [ip for ip, n in counts.most_common() if n >= THRESHOLD]


def handler(event=None, context=None):
    ioc_id = find_set(IOC_NAME)
    if not ioc_id:
        print(json.dumps({"autoblock": "no_ip_set"}))
        return
    nets = allowed_nets(find_set(NAT_NAME))
    cur = waf.get_ip_set(Name=IOC_NAME, Scope="REGIONAL", Id=ioc_id)
    addrs = list(cur["IPSet"]["Addresses"])
    existing = set(addrs)
    new = []
    for ip in candidates():
        try:
            a = ipaddress.ip_address(ip)
        except ValueError:
            continue
        if a.version != 4 or not a.is_global or any(a in n for n in nets):
            continue
        if f"{ip}/32" in existing:
            continue
        if len(new) >= MAX_PER_RUN or len(addrs) + len(new) >= MAX_TOTAL:
            break
        new.append(f"{ip}/32")
    print(json.dumps({"autoblock": {"dry_run": DRY_RUN, "new": new, "total": len(addrs)}}))
    if new and not DRY_RUN:
        waf.update_ip_set(Name=IOC_NAME, Scope="REGIONAL", Id=ioc_id, Addresses=addrs + new,
                          LockToken=cur["LockToken"])
