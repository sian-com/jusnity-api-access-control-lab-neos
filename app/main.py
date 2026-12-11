"""教材用の小さな AI チャットボット運用サービス（架空）。

- 公開の入口（チャット画面・管理者ログイン）と、運用者だけが使う運用管理 API を1つのアプリで提供する。
- 運用管理 API は「運用者のネットワーク（10.44.0.0/16）」から来た通信だけを受ける作り。
- このブランチ（solution）は、4つの層を直した構成。
  層1 入口の制限：送り元は自分の Nginx が付けた値だけを見る（公開の入口は /ops/ を通さない。gateway/nginx.conf）
  層2 機能ごとの認可：運用管理 API はすべて運用者のトークンと役割を確かめる
  層3 登録ファイル：ファイルの取得は、BOT の設定にかかわらずその利用企業の社員だけ
  層4 記録と遮断：運用管理 API の呼び出しを ops_audit_log に残し、リセットは運用者ごとに10分間3件まで
"""
import hashlib
import hmac
import ipaddress
import os

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel

SERVICE = "jusnity-bot-console-lab"
VARIANT = "hardened-solution"
DATABASE_URL = os.environ["DATABASE_URL"]
OPS_NETWORK = ipaddress.ip_network("10.44.0.0/16")
RESET_LIMIT = 3
RESET_WINDOW_MINUTES = 10
NO_STORE = {"Cache-Control": "no-store"}

app = FastAPI(title="Lab Bot Console", docs_url=None, redoc_url=None, openapi_url=None)


def db():
    return psycopg.connect(DATABASE_URL, autocommit=True, row_factory=dict_row)


def err(status: int, detail: str) -> JSONResponse:
    return JSONResponse({"detail": detail}, status_code=status, headers=NO_STORE)


def bearer(request: Request) -> str | None:
    value = request.headers.get("authorization", "")
    if value.lower().startswith("bearer "):
        got = value[7:].strip()
        return got or None
    return None


def sha256_hex(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def verify_password(password: str, stored: str | None) -> bool:
    if not stored:
        return False
    try:
        algo, iterations, salt, expected = stored.split("$")
    except ValueError:
        return False
    if algo != "pbkdf2_sha256":
        return False
    got = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt.encode("utf-8"), int(iterations)).hex()
    return hmac.compare_digest(got, expected)


# ---------------------------------------------------------------------------
# 運用者のネットワークかどうか
# ---------------------------------------------------------------------------
def client_ip(request: Request) -> str:
    # 層1：api の前にいるのは自分の Nginx だけ（api はホストへポートを出さない）。
    # 利用者が足した値ではなく、Nginx が最後に付けた値（いちばん右）だけを送り元とみなす。
    xff = request.headers.get("x-forwarded-for", "")
    if xff:
        return xff.split(",")[-1].strip()
    return request.client.host if request.client else ""


def from_ops_network(request: Request) -> bool:
    try:
        return ipaddress.ip_address(client_ip(request)) in OPS_NETWORK
    except ValueError:
        return False


def find_operator(conn, request: Request):
    got = bearer(request)
    if not got:
        return None
    return conn.execute(
        "SELECT operator_id, login_name, role FROM operators WHERE token_sha256 = %s",
        (sha256_hex(got),),
    ).fetchone()


def find_chat_user(conn, request: Request):
    got = bearer(request)
    if not got:
        return None
    return conn.execute(
        "SELECT user_id, tenant_id, display_name FROM chat_users WHERE token_sha256 = %s",
        (sha256_hex(got),),
    ).fetchone()


@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute("SELECT count(*) AS n FROM bots").fetchone()["n"]
    return {"service": SERVICE, "variant": VARIANT, "bots_seeded": n}


# ---------------------------------------------------------------------------
# 公開の入口：管理者ログイン
# ---------------------------------------------------------------------------
class LoginIn(BaseModel):
    email: str
    password: str


@app.post("/admin/api/login")
def admin_login(body: LoginIn):
    with db() as conn:
        row = conn.execute(
            "SELECT tenant_id, password_hash FROM tenant_admins WHERE email = %s", (body.email,)
        ).fetchone()
    if not row or not verify_password(body.password, row["password_hash"]):
        return err(401, "invalid_credentials")
    return {"ok": True, "tenant_id": row["tenant_id"]}


# ---------------------------------------------------------------------------
# 公開の入口：BOT チャット画面
# ---------------------------------------------------------------------------
class AskIn(BaseModel):
    question: str


def load_bot(conn, bot_key: str):
    return conn.execute(
        "SELECT b.bot_id, b.tenant_id, b.bot_key, b.bot_name, b.access_mode, t.tenant_name "
        "FROM bots b JOIN tenants t USING (tenant_id) WHERE b.bot_key = %s",
        (bot_key,),
    ).fetchone()


def chat_gate(conn, request: Request, bot):
    """チャット画面のアクセス制限。open の BOT は誰でも使える。"""
    if bot["access_mode"] == "open":
        return None
    user = find_chat_user(conn, request)
    if user is None:
        return err(401, "login_required")
    if user["tenant_id"] != bot["tenant_id"]:
        return err(403, "forbidden")
    return None


@app.get("/chat/{bot_key}")
def chat_info(bot_key: str, request: Request):
    with db() as conn:
        bot = load_bot(conn, bot_key)
        if bot is None:
            return err(404, "not_found")
        denied = chat_gate(conn, request, bot)
        if denied:
            return denied
        # 層3：登録ファイルの一覧も、その利用企業の社員にだけ見せる。
        user = find_chat_user(conn, request)
        files = []
        if user is not None and user["tenant_id"] == bot["tenant_id"]:
            files = conn.execute(
                "SELECT file_id, file_name FROM bot_files WHERE bot_id = %s ORDER BY file_id", (bot["bot_id"],)
            ).fetchall()
    return {
        "bot_key": bot["bot_key"],
        "bot_name": bot["bot_name"],
        "tenant_name": bot["tenant_name"],
        "access_mode": bot["access_mode"],
        "files": files,
    }


@app.post("/chat/{bot_key}/ask")
def chat_ask(bot_key: str, body: AskIn, request: Request):
    with db() as conn:
        bot = load_bot(conn, bot_key)
        if bot is None:
            return err(404, "not_found")
        denied = chat_gate(conn, request, bot)
        if denied:
            return denied
        rows = conn.execute("SELECT keyword, answer FROM bot_faq WHERE bot_id = %s", (bot["bot_id"],)).fetchall()
    for r in rows:
        if r["keyword"] in body.question:
            return {"answer": r["answer"]}
    return {"answer": "該当する回答が見つかりませんでした。"}


@app.get("/chat/{bot_key}/files/{file_id}")
def chat_file(bot_key: str, file_id: int, request: Request):
    with db() as conn:
        bot = load_bot(conn, bot_key)
        if bot is None:
            return err(404, "not_found")
        # 層3：登録ファイルは、BOT の access_mode にかかわらず、その利用企業の社員だけに渡す。
        user = find_chat_user(conn, request)
        if user is None:
            return err(401, "login_required")
        if user["tenant_id"] != bot["tenant_id"]:
            return err(403, "forbidden")
        f = conn.execute(
            "SELECT file_id, file_name, content FROM bot_files WHERE file_id = %s AND bot_id = %s",
            (file_id, bot["bot_id"]),
        ).fetchone()
    if f is None:
        return err(404, "not_found")
    return JSONResponse(f, headers=NO_STORE)


# ---------------------------------------------------------------------------
# 運用管理 API（運用者だけが使う）
# ---------------------------------------------------------------------------
def audit(conn, request: Request, operator_id, action: str, target: str, decision: str) -> None:
    """層4：運用管理 API の呼び出しを記録する。トークン・パスワードは入れない。"""
    conn.execute(
        "INSERT INTO ops_audit_log (operator_id, action, target, decision, client_ip) VALUES (%s, %s, %s, %s, %s)",
        (operator_id, action, target, decision, client_ip(request)),
    )


def ops_guard(conn, request: Request, action: str, target: str, roles: set[str]):
    """層1＋層2：運用者のネットワークか、運用者のトークンか、役割が足りるかを確かめる。断ったら記録して応答を返す。"""
    if not from_ops_network(request):
        audit(conn, request, None, action, target, "denied_network")
        return None, err(403, "ops_network_only")
    op = find_operator(conn, request)
    if op is None:
        audit(conn, request, None, action, target, "denied_unauthenticated")
        return None, err(401, "authentication_required")
    if op["role"] not in roles:
        audit(conn, request, op["operator_id"], action, target, "denied_forbidden")
        return None, err(403, "forbidden")
    return op, None


@app.get("/ops/api/me")
def ops_me(request: Request):
    with db() as conn:
        op, denied = ops_guard(conn, request, "whoami", "self", {"ops_admin", "ops_viewer"})
        if denied:
            return denied
        audit(conn, request, op["operator_id"], "whoami", "self", "allowed")
    return JSONResponse({"operator": op["login_name"], "role": op["role"]}, headers=NO_STORE)


@app.get("/ops/api/bots")
def ops_list_bots(request: Request):
    with db() as conn:
        op, denied = ops_guard(conn, request, "list_bots", "all", {"ops_admin", "ops_viewer"})
        if denied:
            return denied
        rows = conn.execute(
            "SELECT b.bot_id, b.tenant_id, t.tenant_name, b.bot_key, b.bot_name, b.access_mode "
            "FROM bots b JOIN tenants t USING (tenant_id) ORDER BY b.bot_id"
        ).fetchall()
        audit(conn, request, op["operator_id"], "list_bots", "all", "allowed")
    return JSONResponse({"count": len(rows), "bots": rows}, headers=NO_STORE)


@app.post("/ops/api/tenants/{tenant_id}/admin/password-reset")
def ops_reset_admin_password(tenant_id: int, request: Request):
    action, target = "admin_password_reset", "tenant:%d" % tenant_id
    with db() as conn:
        op, denied = ops_guard(conn, request, action, target, {"ops_admin"})
        if denied:
            return denied
        with conn.transaction():
            # 層4：同じ運用者のリセットを順に数える（同時に来ても上限を超えないように、運用者ごとにロックする）。
            conn.execute("SELECT pg_advisory_xact_lock(4403, %s)", (op["operator_id"],))
            done = conn.execute(
                "SELECT count(*) AS n FROM ops_audit_log WHERE operator_id = %s AND action = %s "
                "AND decision = 'allowed' AND logged_at > now() - make_interval(mins => %s)",
                (op["operator_id"], action, RESET_WINDOW_MINUTES),
            ).fetchone()["n"]
            if done >= RESET_LIMIT:
                audit(conn, request, op["operator_id"], action, target, "denied_rate_limited")
                return err(429, "reset_rate_limited")
            admin = conn.execute("SELECT email FROM tenant_admins WHERE tenant_id = %s", (tenant_id,)).fetchone()
            if admin is None:
                audit(conn, request, op["operator_id"], action, target, "denied_not_found")
                return err(404, "not_found")
            # パスワードを無効にし、管理者へ再発行の案内を積む（新しいパスワードは応答に含めない）。
            conn.execute("UPDATE tenant_admins SET password_hash = NULL WHERE tenant_id = %s", (tenant_id,))
            conn.execute(
                "INSERT INTO notice_outbox (tenant_id, to_addr, subject) VALUES (%s, %s, %s)",
                (tenant_id, admin["email"], "管理者パスワードがリセットされました。再発行の手続きをしてください"),
            )
            audit(conn, request, op["operator_id"], action, target, "allowed")
    return JSONResponse({"status": "reset", "tenant_id": tenant_id}, headers=NO_STORE)
