"""DB 설정 Job (배포 때마다, helm pre-install/pre-upgrade). 마스터 계정으로만 실행된다.

하는 일 (여러 번 실행해도 같은 결과):
  1. keeper_api, keeper_vault 계정을 만들고(없으면) 비밀번호를 Secrets Manager 값에 맞춘다
  2. public 스키마에서 PUBLIC의 CREATE 권한을 거두고, 두 계정에 USAGE·CONNECT를 준다
  3. schema.sql 적용 (테이블·함수 주인은 마스터)
  4. grants.sql 적용 (계정별 최소 권한)
  5. 권한 점검: api·vault가 감사 기록(audit_logs)을 읽거나 고치거나 지울 수 없는지 등. 어긋나면 실패(배포 중단)

비밀번호·비밀값은 출력하지 않는다. 앱 이미지(api)에 들어 있는 db.py·schema.sql·grants.sql을 쓴다.
"""
import json
import sys
import time

sys.path.insert(0, "/app")

import os

import psycopg
from psycopg import sql

import db  # /app/db.py (api 이미지)

REGION = os.environ["AWS_REGION"]
HOST = os.environ["DB_HOST"]
DBNAME = os.environ["DB_NAME"]
ACCOUNTS = [("api", os.environ["API_DB_SECRET_ARN"]), ("vault", os.environ["VAULT_DB_SECRET_ARN"])]
GRANTS_PATH = "/app/grants.sql"


def log(event, **kw):
    print(json.dumps({"event": event, **kw}, ensure_ascii=False), flush=True)


def wait_for_db(connect, tries=30):
    for i in range(tries):
        try:
            with connect() as conn:
                conn.execute("SELECT 1")
            return
        except Exception as e:  # DB가 아직 준비 중이면 기다린다
            log("db_wait", attempt=i + 1, error=type(e).__name__)
            time.sleep(10)
    raise SystemExit("DB에 접속하지 못했습니다")


def ensure_accounts(connect):
    with connect() as conn:
        for _, arn in ACCOUNTS:
            secret = db.read_secret_json(arn, REGION)
            user, password = secret["username"], secret["password"]
            exists = conn.execute("SELECT 1 FROM pg_roles WHERE rolname = %s", (user,)).fetchone()
            verb = "ALTER" if exists else "CREATE"
            conn.execute(sql.SQL(verb + " ROLE {} LOGIN PASSWORD {}").format(sql.Identifier(user), sql.Literal(password)))
            log("account_ready", account=user, existed=bool(exists))
        users = [sql.Identifier(db.read_secret_json(arn, REGION)["username"]) for _, arn in ACCOUNTS]
        conn.execute("REVOKE CREATE ON SCHEMA public FROM PUBLIC")
        conn.execute(sql.SQL("GRANT USAGE ON SCHEMA public TO {}").format(sql.SQL(", ").join(users)))
        conn.execute(sql.SQL("GRANT CONNECT ON DATABASE {} TO {}").format(sql.Identifier(DBNAME), sql.SQL(", ").join(users)))


def apply_grants(connect):
    with open(GRANTS_PATH, encoding="utf-8") as f:
        text = f.read()
    with connect() as conn:
        conn.execute("SELECT pg_advisory_xact_lock(%s)", (db.SCHEMA_LOCK_ID,))
        conn.execute(text)
    log("grants_applied")


# (계정, 테이블, 권한, 있어야 하는가)
CHECKS = [
    ("api", "audit_logs", "INSERT", True), ("api", "audit_logs", "SELECT", False),
    ("api", "audit_logs", "UPDATE", False), ("api", "audit_logs", "DELETE", False), ("api", "audit_logs", "TRUNCATE", False),
    ("api", "documents", "SELECT", False), ("api", "users", "DELETE", False),
    ("vault", "audit_logs", "INSERT", True), ("vault", "audit_logs", "SELECT", False),
    ("vault", "audit_logs", "UPDATE", False), ("vault", "audit_logs", "DELETE", False), ("vault", "audit_logs", "TRUNCATE", False),
    ("vault", "users", "SELECT", False), ("vault", "documents", "DELETE", False),
]


def verify(connect):
    names = {k: db.read_secret_json(arn, REGION)["username"] for k, arn in ACCOUNTS}
    bad = []
    with connect() as conn:
        for who, table, priv, want in CHECKS:
            got = conn.execute("SELECT has_table_privilege(%s, %s, %s)", (names[who], "public." + table, priv)).fetchone()[0]
            if got != want:
                bad.append(f"{who}:{table}:{priv}:{'있음' if got else '없음'}")
        can_create = conn.execute("SELECT has_schema_privilege(%s, 'public', 'CREATE')", (names["api"],)).fetchone()[0]
        if can_create:
            bad.append("api:schema public:CREATE:있음")
        fn = conn.execute("SELECT has_function_privilege(%s, 'delete_account(uuid)', 'EXECUTE'), has_function_privilege(%s, 'delete_account(uuid)', 'EXECUTE')",
                          (names["api"], names["vault"])).fetchone()
        if fn != (True, False):
            bad.append(f"delete_account 실행 권한 api/vault={fn}")
    if bad:
        log("verify_failed", problems=bad)
        raise SystemExit("권한 점검 실패: " + ", ".join(bad))
    log("verify_ok", checks=len(CHECKS) + 2)


def main():
    master = db.make_connect(HOST, DBNAME, os.environ["MASTER_DB_SECRET_ARN"], REGION)
    wait_for_db(master)
    ensure_accounts(master)
    db.apply_schema(master)
    log("schema_applied")
    apply_grants(master)
    verify(master)
    log("db_setup_done")


if __name__ == "__main__":
    main()
