"""教材用の小さな AI チャットボット運用サービス（架空）。

- 公開の入口（チャット画面・管理者ログイン）と、運用者だけが使う運用管理 API を1つのアプリで提供する。
- 運用管理 API は「運用者のネットワーク（10.44.0.0/16）」から来た通信だけを受ける作り。
- このブランチ（solution）は、4つの層を直した構成。
  層1 入口の制限：運用管理 API は、gateway と api だけが知る起動ごとの秘密値（X-Lab-Gateway-Secret）を付けて
                 運用者の入口（X-Lab-Entry: ops）から来た要求だけを受ける。送り元のヘッダーも、秘密値が一致した
                 要求でだけ見る（Docker のアドレスの割り当てには頼らない。公開の入口は /ops/ を通さない。gateway/nginx.conf）
  層2 機能ごとの認可：運用管理 API はすべて運用者のトークンと役割を確かめる
  層3 登録ファイル：ファイルの取得は、BOT の設定にかかわらずその利用企業の社員だけ
  層4 記録と遮断：運用管理 API の呼び出し（形式の誤り・未対応のメソッドを含む）を ops_audit_log に残し、
                 リセットは運用者ごとに10分間3件まで
"""
import hashlib
import hmac
import ipaddress
import os
import posixpath
import re

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel
from starlette.concurrency import run_in_threadpool

SERVICE = "jusnity-bot-console-lab"
VARIANT = "hardened-solution"
DATABASE_URL = os.environ["DATABASE_URL"]
OPS_NETWORK = ipaddress.ip_network("10.44.0.0/16")
RESET_LIMIT = 3
RESET_WINDOW_MINUTES = 10
NO_STORE = {"Cache-Control": "no-store"}
# gateway と api だけが読める入口の秘密値（docker-compose.yml の gateway-secret ボリューム）
GATEWAY_SECRET_FILE = os.environ.get("LAB_GATEWAY_SECRET_FILE", "/run/lab-secret/gateway_secret")
_gateway_secret: str | None = None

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
def gateway_secret() -> str | None:
    """入口の秘密値。読めない・短すぎるときは None（運用管理 API は誰にも開けない＝閉じる側に倒す）。"""
    global _gateway_secret
    if _gateway_secret is None:
        try:
            with open(GATEWAY_SECRET_FILE, encoding="ascii") as f:
                value = f.read().strip()
        except OSError:
            return None
        if len(value) < 32:
            return None
        _gateway_secret = value
    return _gateway_secret


def via_gateway(request: Request) -> bool:
    # 層1：自分の Nginx（gateway）を通った要求か。接続元のアドレスではなく、秘密値の一致で決める。
    # 同じ Docker ネットワークの別のコンテナや api のコンテナの中から直接来た要求は、秘密値を知らないので False。
    expected = gateway_secret()
    got = request.headers.get("x-lab-gateway-secret", "")
    return bool(expected) and bool(got) and hmac.compare_digest(got.encode("utf-8"), expected.encode("utf-8"))


def client_ip(request: Request) -> str:
    # 送り元：gateway を通った要求では、利用者が足した値ではなく、Nginx が最後に付けた値（いちばん右）だけを見る。
    # それ以外（直接来た要求）は、接続元そのものを送り元とみなす（記録用。運用者かどうかの判定には使わない）。
    peer = request.client.host if request.client else ""
    xff = request.headers.get("x-forwarded-for", "")
    if xff and via_gateway(request):
        return xff.split(",")[-1].strip()
    return peer


def from_ops_network(request: Request) -> bool:
    # 運用者の入口（gateway の 8081）を通った要求だけ。gateway が付けた X-Lab-Entry と送り元の両方を確かめる。
    if not via_gateway(request) or request.headers.get("x-lab-entry", "") != "ops":
        return False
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
    # 層3：社員にはファイルの一覧を含めて返すので、共有のキャッシュに残さない。
    return JSONResponse(
        {
            "bot_key": bot["bot_key"],
            "bot_name": bot["bot_name"],
            "tenant_name": bot["tenant_name"],
            "access_mode": bot["access_mode"],
            "files": files,
        },
        headers=NO_STORE,
    )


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
    request.state.ops_audited = True


# 記録に残してよいパスの部分（それ以外は * に置き換え、BOTの識別子や利用者が入れた値を残さない）
SAFE_SEGMENTS = {"ops", "api", "me", "bots", "tenants", "admin", "password-reset"}


def is_ops_path(path: str) -> bool:
    norm = posixpath.normpath("/" + re.sub(r"/+", "/", path).lstrip("/"))
    return norm == "/ops" or norm.startswith("/ops/")


def redacted_target(request: Request) -> str:
    norm = posixpath.normpath("/" + re.sub(r"/+", "/", request.url.path).lstrip("/"))
    segs = [seg if seg in SAFE_SEGMENTS else "*" for seg in norm.strip("/").split("/") if seg]
    method = re.sub(r"[^A-Z]", "", request.method.upper())[:10] or "?"
    return "%s /%s" % (method, "/".join(segs))


def audit_unhandled(request: Request, status: int) -> None:
    with db() as conn:
        op = find_operator(conn, request)
        audit(conn, request, op["operator_id"] if op else None, "invalid_request", redacted_target(request),
              "denied_http_%d" % status if status >= 400 else "unaudited_http_%d" % status)


@app.middleware("http")
async def audit_ops_requests(request: Request, call_next):
    """層4：関数に届く前に断られた運用管理 API の呼び出し（形式の誤り 422、未対応のメソッド 405、無いパス 404）も記録する。"""
    if not is_ops_path(request.url.path):
        return await call_next(request)
    request.state.ops_audited = False
    try:
        response = await call_next(request)
    except Exception:
        await run_in_threadpool(audit_unhandled, request, 500)
        raise
    if not getattr(request.state, "ops_audited", False):
        await run_in_threadpool(audit_unhandled, request, response.status_code)
    return response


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
