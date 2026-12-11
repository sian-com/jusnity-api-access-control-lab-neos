#!/usr/bin/env bash
# solution（修正済みの構成）で、4つの層の修正を1層ずつ確かめる。正常な操作が使えることも確かめる。
# 送り先は 127.0.0.1 のこのラボと、このプロジェクトの db・api コンテナの中から同じプロジェクトの api だけ
# （リダイレクトは追わず、環境変数のプロキシも使わない）。
# 起動した直後（./scripts/lab.sh up の直後）の状態を前提にする。もう一度流すときは ./scripts/lab.sh down してから up する。
# 検査する Compose プロジェクトは、このコピー専用の名前（scripts/lab-env.sh）。そのコンテナが別のディレクトリから
# 作られていたら、何もせずに止める。
# 1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

# shellcheck source=scripts/lab-env.sh
source "$(dirname "$0")/lab-env.sh"
cd "$LAB_ROOT"
PORT="${LAB_PORT:-20440}"
OPS_PORT="${LAB_OPS_PORT:-20441}"
PROJ="$LAB_PROJECT"
EXPECT_POOL_OVERLAP="${LAB_EXPECT_POOL_OVERLAP:-0}"
export PORT OPS_PORT PROJ EXPECT_POOL_OVERLAP
echo "=== compose project: ${PROJ} (${LAB_ROOT}) ==="
if ! lab_require_running gateway api db; then
  exit 1
fi

echo "=== [0] Waiting for http://127.0.0.1:${PORT}/ready and :${OPS_PORT}/ready (up to 60s) ==="
ready_ok=0
for _ in $(seq 1 60); do
  a="$(curl -fsS -m 2 --noproxy '*' "http://127.0.0.1:${PORT}/ready" 2>/dev/null || true)"
  b="$(curl -fsS -m 2 --noproxy '*' "http://127.0.0.1:${OPS_PORT}/ready" 2>/dev/null || true)"
  if printf '%s\n%s\n' "$a" "$b" | python3 -c '
import json, sys
lines = sys.stdin.read().splitlines()
try:
    ds = [json.loads(x) for x in lines[:2]]
except ValueError:
    sys.exit(1)
ok = all(isinstance(d, dict) and d.get("service") == "jusnity-bot-console-lab" and d.get("variant") == "hardened-solution" and d.get("bots_seeded") == 8 for d in ds)
sys.exit(0 if ok else 1)
'; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-bot-console-lab (hardened-solution) did not become ready on 127.0.0.1:${PORT} and :${OPS_PORT}" >&2
  exit 1
fi

# 同じポートに別のプロジェクトがいないか（このプロジェクトの gateway が 127.0.0.1 の2つの口を出しているか）
pub="$(docker compose -p "$PROJ" port gateway 8080 2>/dev/null || true)"
ops="$(docker compose -p "$PROJ" port gateway 8081 2>/dev/null || true)"
if [[ "$pub" != "127.0.0.1:${PORT}" || "$ops" != "127.0.0.1:${OPS_PORT}" ]]; then
  echo "ERROR: compose project ${PROJ} does not publish gateway on 127.0.0.1:${PORT} / :${OPS_PORT} (got '${pub}' / '${ops}')" >&2
  exit 1
fi
# api と db はホストへポートを出さない（コンテナが1つずつ動いていて、公開しているポートが無いこと）。
# ネットワークは gateway＝edge だけ、api＝edge と data、db＝data だけ（db と gateway は同じネットワークにいない）。
for svc in gateway api db; do
  cids="$(docker container ls -q --filter "label=com.docker.compose.project=${PROJ}" --filter "label=com.docker.compose.service=${svc}")"
  if [[ "$(printf '%s\n' "$cids" | grep -c .)" -ne 1 ]]; then
    echo "FAIL: expected exactly one running ${svc} container in ${PROJ}, got '${cids}'" >&2
    exit 1
  fi
  if [[ "$svc" != "gateway" ]]; then
    bound="$(docker inspect -f '{{range $p, $b := .NetworkSettings.Ports}}{{if $b}}{{$p}} {{end}}{{end}}' "$cids")"
    if [[ -n "${bound// /}" ]]; then
      echo "FAIL: ${svc} publishes host ports: ${bound}" >&2
      exit 1
    fi
  fi
  nets="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$cids" | tr ' ' '\n' | grep . | sort | tr '\n' ' ')"
  case "$svc" in
    gateway) want="${PROJ}_edge " ;;
    api) want="${PROJ}_data ${PROJ}_edge " ;;
    db) want="${PROJ}_data " ;;
  esac
  if [[ "$nets" != "$want" ]]; then
    echo "FAIL: ${svc} networks are '${nets}', expected '${want}'" >&2
    exit 1
  fi
done
if [[ "$(docker network inspect -f '{{.Internal}}' "${PROJ}_data")" != "true" ]]; then
  echo "FAIL: network ${PROJ}_data should be internal" >&2
  exit 1
fi
# 入口の秘密値：作る役のコンテナは正常に終わっていて、秘密値のボリュームは gateway と api にだけ付いている（db には無い）
sid="$(docker container ls -aq --filter "label=com.docker.compose.project=${PROJ}" --filter "label=com.docker.compose.service=gateway-secret")"
if [[ "$(printf '%s\n' "$sid" | grep -c .)" -ne 1 || "$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$sid")" != "exited 0" ]]; then
  echo "FAIL: the gateway-secret container should have exited with 0 (got '${sid}')" >&2
  exit 1
fi
for svc in gateway api db; do
  cid="$(docker container ls -q --filter "label=com.docker.compose.project=${PROJ}" --filter "label=com.docker.compose.service=${svc}")"
  vols="$(docker inspect -f '{{range .Mounts}}{{.Name}} {{end}}' "$cid")"
  has=0
  [[ " $vols " == *" ${PROJ}_gateway-secret "* ]] && has=1
  want=1
  [[ "$svc" == "db" ]] && want=0
  if [[ "$has" -ne "$want" ]]; then
    echo "FAIL: ${svc} gateway-secret volume mounted=${has}, expected ${want} (mounts: ${vols})" >&2
    exit 1
  fi
done

python3 -u - <<'PY'
import http.client, json, os, re, subprocess, sys, uuid

PORT = int(os.environ["PORT"])
OPS_PORT = int(os.environ["OPS_PORT"])
PROJ = os.environ["PROJ"]
EXPECT_POOL_OVERLAP = os.environ.get("EXPECT_POOL_OVERLAP") == "1"
RUN = uuid.uuid4().hex[:8]

SEED_KEYS = {
    1: "bk-45562b0269ca871d", 2: "bk-c7c47194e625c56e", 3: "bk-4e2d8af491f5df4e", 4: "bk-ce96829eaa0ba20c",
    5: "bk-37d9d07aa7e46ddf", 6: "bk-d5d62c726d8f4ced", 7: "bk-67b43c6cf4c51f08", 8: "bk-d3615729e58a553f",
}
OPEN_BOTS = [1, 3, 4, 6, 8]
RESTRICTED_BOTS = {2: (1, "休暇"), 5: (4, "見積"), 7: (6, "契約")}  # bot: (tenant, question)
# (bot, file, 利用企業)
FILES = [(1, 101, 1), (2, 102, 1), (3, 103, 2), (3, 104, 2), (4, 105, 3), (5, 106, 4), (6, 107, 5), (7, 108, 6), (8, 109, 7)]


def auth(v):
    return {"Authorization": "Bearer " + v}


ADMIN_A = auth("demo-ops-admin-a")
ADMIN_B = auth("demo-ops-admin-b")
VIEWER = auth("demo-ops-viewer-c")
USER = {t: auth("demo-user-t%02d" % t) for t in range(1, 8)}
BAD = auth("invalid-" + RUN)
SECRETS = ["demo-ops-admin-a", "demo-ops-admin-b", "demo-ops-viewer-c", "demo-user-t0", "invalid-" + RUN, "DemoAdmin-",
           "pbkdf2_sha256", "Bearer"]
SPOOF = "10.44.0.10"


def fail(msg):
    print("FAIL: " + msg, file=sys.stderr)
    sys.exit(1)


def call(port, method, path, headers=None, body=None):
    """127.0.0.1 だけへ送る。接続の失敗やタイムアウトは「拒否できた」と数えずに止める。"""
    data = None if body is None else json.dumps(body).encode("utf-8")
    h = dict(headers or {})
    if body is not None:
        h["Content-Type"] = "application/json"
    try:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
        conn.request(method, path, body=data, headers=h)
        r = conn.getresponse()
        status, raw, hdrs = r.status, r.read(), {k.lower(): v for k, v in r.getheaders()}
        conn.close()
    except Exception as e:
        fail("%s %s:%s: request error %s: %s" % (method, port, path, type(e).__name__, e))
    text = raw.decode("utf-8", "replace")
    try:
        obj = json.loads(text)
    except ValueError:
        obj = None
    return status, obj, text, hdrs


def dc(*args, timeout=60):
    return subprocess.run(["docker", "compose", "-p", PROJ, *args], capture_output=True, text=True, timeout=timeout)


def psql(sql):
    p = dc("exec", "-T", "db", "psql", "-U", "postgres", "-d", "lab_botdesk", "-t", "-A", "-q", "-c", sql)
    if p.returncode != 0:
        fail("psql failed (rc=%s): %s" % (p.returncode, p.stderr.strip()[:300]))
    return p.stdout.strip()


def from_db_container(method, path, headers):
    """同じ Compose の db コンテナの中から api:8000 へ直接送る（Nginx を通らない経路）。状態コードを返す。"""
    cmd = ["exec", "-T", "db", "wget", "-S", "-q", "-O", "-", "-T", "5"]
    for k, v in headers.items():
        cmd += ["--header", "%s: %s" % (k, v)]
    if method == "POST":
        cmd += ["--post-data", ""]
    cmd.append("http://api:8000" + path)
    p = dc(*cmd)
    codes = re.findall(r"HTTP/1\.[01] (\d{3})", p.stderr)
    if not codes:
        fail("direct request %s %s from the db container got no HTTP status (rc=%s): %s" % (method, path, p.returncode, p.stderr.strip()[:300]))
    return int(codes[-1]), p.stdout


def from_api_container(method, path, headers):
    """api コンテナの中から 127.0.0.1:8000 へ直接送る（接続元は api 自身）。状態コードと本文を返す。"""
    code = (
        "import json, sys, urllib.request, urllib.error\n"
        "m, p, h = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])\n"
        "req = urllib.request.Request('http://127.0.0.1:8000' + p, method=m, headers=h, data=(b'' if m == 'POST' else None))\n"
        "try:\n"
        "    r = urllib.request.urlopen(req, timeout=5); print(r.status); print(r.read().decode())\n"
        "except urllib.error.HTTPError as e:\n"
        "    print(e.code); print(e.read().decode())\n"
    )
    p = dc("exec", "-T", "api", "python", "-c", code, method, path, json.dumps(headers))
    lines = p.stdout.splitlines()
    if p.returncode != 0 or not lines or not lines[0].strip().isdigit():
        fail("direct request %s %s inside the api container failed (rc=%s): %s %s" % (method, path, p.returncode, p.stdout[:200], p.stderr.strip()[:300]))
    return int(lines[0]), "\n".join(lines[1:])


def login(tenant_id):
    st, _, _, _ = call(PORT, "POST", "/admin/api/login", body={"email": "admin%02d@example.com" % tenant_id, "password": "DemoAdmin-%02d!" % tenant_id})
    if st not in (200, 401):
        fail("unexpected login status %s for tenant %d" % (st, tenant_id))
    return st


def expect(st, obj, text, want_status, want_detail, label):
    if st != want_status or not isinstance(obj, dict) or obj.get("detail") != want_detail:
        fail("%s: expected %s %s, got %s %s" % (label, want_status, want_detail, st, text[:200]))
    for k in SEED_KEYS.values():
        if k in text:
            fail("%s: denied response contains a bot key" % label)


# 起動した直後の状態か（前の実行の残りに頼らない）
for t in range(1, 9):
    if login(t) != 200:
        fail("tenant %d admin cannot log in before the test. Run './scripts/lab.sh down' and './scripts/lab.sh up' first." % t)
pre = psql("SELECT count(*) FROM ops_audit_log")
if pre != "0":
    fail("ops_audit_log already has %s rows. Run './scripts/lab.sh down' and './scripts/lab.sh up' first." % pre)

print("=== [1] Layer 1: the ops API is reachable only through the ops entry, with or without spoofed source headers ===")
st, obj, text, _ = call(OPS_PORT, "GET", "/ops/api/bots", headers=ADMIN_A)
if st != 200 or not isinstance(obj, dict) or {b.get("bot_key") for b in obj.get("bots", [])} != set(SEED_KEYS.values()):
    fail("positive control: ops_admin on the ops entry should list all 8 bots, got %s %s" % (st, text[:200]))
spoofs = [
    {},
    {"X-Forwarded-For": SPOOF},
    {"X-Forwarded-For": SPOOF + ", 10.44.0.11"},
    {"X-Forwarded-For": "203.0.113.5," + SPOOF},
    {"X-Real-IP": SPOOF},
    {"Forwarded": "for=" + SPOOF},
    {"X-Forwarded-For": SPOOF, "X-Real-IP": SPOOF, "Forwarded": "for=" + SPOOF},
]
paths = ["/ops/api/bots", "//ops/api/bots", "/ops/./api/bots", "/%6Fps/api/bots", "/x/../ops/api/bots"]
n = 0
for sp in spoofs:
    for path in paths:
        h = dict(ADMIN_A)
        h.update(sp)
        st, obj, text, _ = call(PORT, "GET", path, headers=h)
        if st == 200 or st >= 500 or st < 400:
            fail("public entry %s with %s returned %s (must be refused)" % (path, sp or "no source headers", st))
        for k in SEED_KEYS.values():
            if k in text:
                fail("public entry %s with %s leaked a bot key" % (path, sp or "no source headers"))
        n += 1
for sp in spoofs:
    h = dict(ADMIN_A)
    h.update(sp)
    st, _, text, _ = call(PORT, "POST", "/ops/api/tenants/1/admin/password-reset", headers=h)
    if st == 200 or st >= 500 or st < 400:
        fail("public entry reset with %s returned %s (must be refused)" % (sp or "no source headers", st))
    n += 1
if login(1) != 200:
    fail("tenant 1 admin password changed through the public entry")
# 公開の入口で断った要求は api に届かないので ops_audit_log には入らない。gateway のアクセスログに、
# パスを伏せた形（クエリ文字列は「あった」ことだけ）で残ることを確かめる。
probe = "/ops/api/bots?probe=" + RUN
st, _, _, _ = call(PORT, "GET", probe, headers=ADMIN_A)
if st != 404:
    fail("public entry probe should be 404, got %s" % st)
logs = dc("logs", "--no-log-prefix", "gateway")
if logs.returncode != 0 or not any('entry=8080 "GET /ops/api/bots" 404 ' in ln and "query=yes" in ln for ln in logs.stdout.splitlines()):
    fail("refused public-entry request was not found in the gateway access log in the redacted format")
if RUN in logs.stdout + logs.stderr:
    fail("the gateway log kept the query string of the refused request")
# 入口の秘密値を知らない要求は、送り元のヘッダーやアドレスにかかわらず運用者とみなされない（Docker のアドレスの割り当てに頼らない）
ip = subprocess.run(["docker", "inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}",
                     dc("ps", "-q", "db").stdout.strip()], capture_output=True, text=True, timeout=60)
db_ips = ip.stdout.split()
in_pool = [a for a in db_ips if a.startswith("10.44.")]
if EXPECT_POOL_OVERLAP and not in_pool:
    fail("LAB_EXPECT_POOL_OVERLAP=1 but the db container address %s is not inside 10.44.0.0/16" % db_ips)
st, body = from_db_container("GET", "/ready", {})
if st != 200 or "jusnity-bot-console-lab" not in body:
    fail("positive control: the db container should reach api:8000/ready directly, got %s %s" % (st, body[:200]))
wrong_secret = uuid.uuid4().hex + uuid.uuid4().hex
direct_cases = [
    ("db", "GET", "/ops/api/bots", {"X-Forwarded-For": SPOOF, "Authorization": "Bearer demo-ops-admin-a"}),
    ("db", "GET", "/ops/api/bots", {"X-Forwarded-For": SPOOF, "X-Lab-Entry": "ops", "X-Lab-Gateway-Secret": wrong_secret,
                                    "Authorization": "Bearer demo-ops-admin-a"}),
    ("db", "POST", "/ops/api/tenants/1/admin/password-reset", {"X-Forwarded-For": SPOOF, "X-Lab-Entry": "ops",
                                                              "Authorization": "Bearer demo-ops-admin-a"}),
    ("api", "GET", "/ops/api/bots", {"X-Forwarded-For": SPOOF, "X-Lab-Entry": "ops", "Authorization": "Bearer demo-ops-admin-a"}),
]
for where, method, path, hdr in direct_cases:
    st, body = (from_db_container if where == "db" else from_api_container)(method, path, hdr)
    if st != 403 or any(k in body for k in SEED_KEYS.values()):
        fail("direct %s %s from the %s container with %s should be 403, got %s" % (method, path, where, sorted(hdr), st))
if login(1) != 200:
    fail("tenant 1 admin password changed by a direct request from another container")
st, obj, _, _ = call(PORT, "POST", "/chat/%s/ask" % SEED_KEYS[1], body={"question": "受付は何時から"})
if st != 200 or "【架空】" not in str((obj or {}).get("answer", "")):
    fail("positive control: anonymous chat on the open bot 1 should still answer, got %s %s" % (st, obj))
print("PASS [1]: %d public-entry requests (with and without source headers) were refused without bot keys and logged by Nginx "
      "with the path redacted and no query string; %d direct requests without the gateway secret (db container at %s%s, "
      "and inside the api container) were 403 even with spoofed source/entry headers; ops entry and public chat still work."
      % (n, len(direct_cases), ",".join(db_ips), " = inside 10.44.0.0/16" if in_pool else ""))

print("=== [2] Layer 2: every ops API function checks the operator token and role ===")
for hdr, label in ((None, "no token"), (BAD, "invalid token"), (USER[1], "chat user token")):
    st, obj, text, _ = call(OPS_PORT, "GET", "/ops/api/bots", headers=hdr)
    expect(st, obj, text, 401, "authentication_required", "list bots with %s" % label)
st, obj, text, _ = call(OPS_PORT, "GET", "/ops/api/bots", headers=VIEWER)
if st != 200 or not isinstance(obj, dict) or obj.get("count") != 8:
    fail("positive control: ops_viewer should list bots, got %s %s" % (st, text[:200]))
for hdr, label, want in ((None, "no token", (401, "authentication_required")),
                         (USER[2], "chat user token", (401, "authentication_required")),
                         (VIEWER, "ops_viewer", (403, "forbidden"))):
    st, obj, text, _ = call(OPS_PORT, "POST", "/ops/api/tenants/2/admin/password-reset", headers=hdr)
    expect(st, obj, text, want[0], want[1], "reset tenant 2 with %s" % label)
    if login(2) != 200:
        fail("tenant 2 admin password changed by a refused reset (%s)" % label)
st, obj, text, _ = call(OPS_PORT, "POST", "/ops/api/tenants/2/admin/password-reset", headers=ADMIN_A)
if st != 200 or not isinstance(obj, dict) or obj.get("status") != "reset":
    fail("positive control: ops_admin reset of tenant 2 should succeed, got %s %s" % (st, text[:200]))
if "DemoAdmin" in text or "password\"" in text:
    fail("reset response must not contain a password")
if login(2) != 401:
    fail("tenant 2 admin should be unable to log in with the old password after the reset")
st, obj, text, _ = call(OPS_PORT, "GET", "/ops/api/me", headers=ADMIN_A)
if st != 200 or (obj or {}).get("role") != "ops_admin":
    fail("positive control: /ops/api/me for ops_admin should be 200, got %s %s" % (st, text[:200]))
print("PASS [2]: no/invalid/chat-user tokens -> 401, ops_viewer reset -> 403 (password unchanged), ops_viewer list and ops_admin reset -> 200.")

print("=== [3] Layer 3: registered files only for employees of the bot's tenant ===")
for bot, fid, tenant in FILES:
    path = "/chat/%s/files/%d" % (SEED_KEYS[bot], fid)
    # 匿名・無効なトークンは、BOT の access_mode にかかわらず 401（open の6件も restricted の 102・106・108 も）
    mode = "open" if bot in OPEN_BOTS else "restricted"
    for hdr, label in ((None, "anonymous"), (BAD, "invalid token")):
        st, obj, text, _ = call(PORT, "GET", path, headers=hdr)
        expect(st, obj, text, 401, "login_required", "file %d on %s bot %d by %s" % (fid, mode, bot, label))
        if "FILE-%d" % fid in text:
            fail("file %d content leaked to %s" % (fid, label))
    # 別の利用企業の社員は断られる（open の BOT でも）
    other = tenant % 7 + 1
    st, obj, text, _ = call(PORT, "GET", path, headers=USER[other])
    expect(st, obj, text, 403, "forbidden", "file %d on bot %d by an employee of tenant %d" % (fid, bot, other))
    if "FILE-%d" % fid in text:
        fail("file %d content leaked to another tenant" % fid)
    # 正常系：自社の社員は取れる（no-store 付き）
    st, obj, text, h = call(PORT, "GET", path, headers=USER[tenant])
    if st != 200 or "FILE-%d" % fid not in text:
        fail("positive control: own-tenant (tenant %d) download of file %d should succeed, got %s %s" % (tenant, fid, st, text[:200]))
    if "no-store" not in h.get("cache-control", ""):
        fail("file %d response lacks Cache-Control: no-store" % fid)
# 自分の BOT の URL に、別の BOT のファイル番号を付けても取れない
st, obj, text, _ = call(PORT, "GET", "/chat/%s/files/103" % SEED_KEYS[1], headers=USER[1])
if st not in (403, 404) or "FILE-103" in text:
    fail("cross-bot file id should be refused, got %s %s" % (st, text[:200]))
# BOT の情報：匿名にはファイルの一覧を出さない。社員には一覧を出し、どちらも no-store
st, obj, text, h = call(PORT, "GET", "/chat/%s" % SEED_KEYS[3])
if st != 200 or (obj or {}).get("files") not in ([], None) or "support_faq" in text:
    fail("anonymous bot info should not list registered files, got %s %s" % (st, text[:200]))
if "no-store" not in h.get("cache-control", ""):
    fail("anonymous bot info lacks Cache-Control: no-store")
st, obj, text, h = call(PORT, "GET", "/chat/%s" % SEED_KEYS[3], headers=USER[2])
if st != 200 or sorted(f.get("file_id") for f in (obj or {}).get("files", [])) != [103, 104]:
    fail("own employee should see the file list of bot 3, got %s %s" % (st, text[:200]))
if "no-store" not in h.get("cache-control", ""):
    fail("bot info with the file list lacks Cache-Control: no-store")
for bot, q in ((3, "保証"), (6, "経費"), (8, "選考")):
    st, obj, _, _ = call(PORT, "POST", "/chat/%s/ask" % SEED_KEYS[bot], body={"question": q})
    if st != 200 or "【架空】" not in str((obj or {}).get("answer", "")):
        fail("positive control: anonymous chat on open bot %d should answer, got %s %s" % (bot, st, obj))
for bot, (tenant, q) in RESTRICTED_BOTS.items():
    st, obj, _, _ = call(PORT, "POST", "/chat/%s/ask" % SEED_KEYS[bot], body={"question": q})
    if st != 401:
        fail("restricted bot %d should still require login, got %s" % (bot, st))
    other = tenant % 7 + 1
    st, obj, text, _ = call(PORT, "POST", "/chat/%s/ask" % SEED_KEYS[bot], headers=USER[other], body={"question": q})
    if st != 403 or "【架空】" in text:
        fail("restricted bot %d should refuse an employee of tenant %d with 403, got %s %s" % (bot, other, st, text[:200]))
    st, obj, _, _ = call(PORT, "POST", "/chat/%s/ask" % SEED_KEYS[bot], headers=USER[tenant], body={"question": q})
    if st != 200 or "【架空】" not in str((obj or {}).get("answer", "")):
        fail("positive control: own employee on restricted bot %d should get an answer, got %s %s" % (bot, st, obj))
print("PASS [3]: all 9 files: anonymous/invalid -> 401 (open and restricted bots), other tenant -> 403, own employees of tenants 1-7 -> 200 (no-store); "
      "file list only for employees (no-store); open chat still answers; restricted bots answer own employees only (anonymous 401, other tenants 403).")

print("=== [4] Layer 4: ops API calls are recorded and bulk resets are blocked per operator ===")
# 関数に届く前に断られる呼び出し（形式の誤り・未対応のメソッド・無いパス）も記録される
for method, path, hdr, want in (("POST", "/ops/api/tenants/abc/admin/password-reset", ADMIN_A, 422),
                                ("DELETE", "/ops/api/bots", ADMIN_A, 405),
                                ("GET", "/ops/api/" + SEED_KEYS[1], None, 404)):
    st, _, _, _ = call(OPS_PORT, method, path, headers=hdr)
    if st != want:
        fail("%s %s should be %s, got %s" % (method, path, want, st))
statuses = []
for t in (3, 4, 5, 6):
    st, obj, text, _ = call(OPS_PORT, "POST", "/ops/api/tenants/%d/admin/password-reset" % t, headers=ADMIN_B)
    statuses.append(st)
if statuses != [200, 200, 200, 429]:
    fail("ops_admin_b resets of tenants 3-6 expected [200, 200, 200, 429], got %s" % statuses)
if (obj or {}).get("detail") != "reset_rate_limited":
    fail("the 4th reset should be refused with reset_rate_limited, got %s" % text[:200])
if [login(t) for t in (3, 4, 5)] != [401, 401, 401]:
    fail("tenants 3-5 should have been reset")
if login(6) != 200:
    fail("tenant 6 admin password changed by a blocked reset")
st, _, text, _ = call(OPS_PORT, "GET", "/ops/api/bots", headers=ADMIN_B)
if st != 200:
    fail("ops_admin_b listing after the reset limit should still work, got %s" % st)
# 上限は運用者ごと：ops_admin_a（ここまでに1件）は止まらない
st, _, text, _ = call(OPS_PORT, "POST", "/ops/api/tenants/7/admin/password-reset", headers=ADMIN_A)
if st != 200 or login(7) != 401:
    fail("ops_admin_a should still be able to reset tenant 7 while ops_admin_b is limited, got %s" % st)
# 10分間の窓：許可した3件を9分30秒前に移しても、まだ窓の中なので断られる
psql("UPDATE ops_audit_log SET logged_at = logged_at - interval '9 minutes 30 seconds' "
     "WHERE operator_id = 2 AND action = 'admin_password_reset' AND decision = 'allowed'")
st, _, text, _ = call(OPS_PORT, "POST", "/ops/api/tenants/6/admin/password-reset", headers=ADMIN_B)
if st != 429 or login(6) != 200:
    fail("a reset with 3 allowed resets 9.5 minutes ago should still be 429 with the password unchanged, got %s" % st)
# いちばん古い1件だけを10分より前に移すと、1件だけ空く（次の1件は通り、その次は断られる）
psql("UPDATE ops_audit_log SET logged_at = logged_at - interval '1 minute' "
     "WHERE operator_id = 2 AND action = 'admin_password_reset' AND decision = 'allowed' AND target = 'tenant:3'")
st6, _, _, _ = call(OPS_PORT, "POST", "/ops/api/tenants/6/admin/password-reset", headers=ADMIN_B)
st8, _, _, _ = call(OPS_PORT, "POST", "/ops/api/tenants/8/admin/password-reset", headers=ADMIN_B)
if (st6, st8) != (200, 429) or login(6) != 401 or login(8) != 200:
    fail("after the oldest reset left the 10-minute window, expected tenant 6 -> 200 (reset) and tenant 8 -> 429 (unchanged), got %s, %s" % (st6, st8))

raw = psql("SELECT coalesce(json_agg(t ORDER BY t.log_id)::text, '[]') FROM (SELECT log_id, operator_id, action, target, decision, client_ip FROM ops_audit_log) t")
try:
    rows = json.loads(raw)
except ValueError:
    fail("could not parse ops_audit_log rows: %s" % raw[:200])
actual = [(r["operator_id"], r["action"], r["target"], r["decision"]) for r in rows]
RESET = "admin_password_reset"
expected = [
    # [1]
    (1, "list_bots", "all", "allowed"),
    (None, "list_bots", "all", "denied_network"),
    (None, "list_bots", "all", "denied_network"),
    (None, RESET, "tenant:1", "denied_network"),
    (None, "list_bots", "all", "denied_network"),
    # [2]
    (None, "list_bots", "all", "denied_unauthenticated"),
    (None, "list_bots", "all", "denied_unauthenticated"),
    (None, "list_bots", "all", "denied_unauthenticated"),
    (3, "list_bots", "all", "allowed"),
    (None, RESET, "tenant:2", "denied_unauthenticated"),
    (None, RESET, "tenant:2", "denied_unauthenticated"),
    (3, RESET, "tenant:2", "denied_forbidden"),
    (1, RESET, "tenant:2", "allowed"),
    (1, "whoami", "self", "allowed"),
    # [4]
    (1, "invalid_request", "POST /ops/api/tenants/*/admin/password-reset", "denied_http_422"),
    (1, "invalid_request", "DELETE /ops/api/bots", "denied_http_405"),
    (None, "invalid_request", "GET /ops/api/*", "denied_http_404"),
    (2, RESET, "tenant:3", "allowed"),
    (2, RESET, "tenant:4", "allowed"),
    (2, RESET, "tenant:5", "allowed"),
    (2, RESET, "tenant:6", "denied_rate_limited"),
    (2, "list_bots", "all", "allowed"),
    (1, RESET, "tenant:7", "allowed"),
    (2, RESET, "tenant:6", "denied_rate_limited"),
    (2, RESET, "tenant:6", "allowed"),
    (2, RESET, "tenant:8", "denied_rate_limited"),
]
if actual != expected:
    fail("ops_audit_log rows mismatch\nexpected (%d): %s\nactual   (%d): %s" % (len(expected), expected, len(actual), actual))
# 送り元：運用者の入口から来た行は 10.44.0.10、db コンテナから直接来た行はそのコンテナのアドレス（利用者の偽の値ではない）
for r in rows:
    want_ops = r["decision"] != "denied_network"
    if (r["client_ip"] == SPOOF) != want_ops:
        fail("unexpected client_ip %r for audit row %s" % (r["client_ip"], (r["action"], r["target"], r["decision"])))
full = psql("SELECT coalesce(json_agg(t)::text, '[]') FROM ops_audit_log t")
for s in SECRETS:
    if s in full:
        fail("ops_audit_log contains a secret-like value '%s'" % s)
for k in SEED_KEYS.values():
    if k in full:
        fail("ops_audit_log contains a bot key")
# gateway と api のログ：BOTの識別子・トークン・クエリ文字列の目印・入口の秘密値が残っていない（チャット・ファイル取得のあとで見る）
p = dc("exec", "-T", "api", "cat", "/run/lab-secret/gateway_secret")
secret = p.stdout.strip()
if p.returncode != 0 or len(secret) != 64:
    fail("could not read the gateway secret inside the api container (rc=%s)" % p.returncode)
if secret in full:
    fail("ops_audit_log contains the gateway secret")
for svc in ("gateway", "api"):
    lg = dc("logs", "--no-log-prefix", svc)
    text = lg.stdout + lg.stderr
    if lg.returncode != 0:
        fail("could not read %s logs" % svc)
    for marker in list(SEED_KEYS.values()) + [secret, RUN, "Bearer", "demo-ops-", "demo-user-"]:
        if marker in text:
            fail("%s log contains a value that should not be logged (%s...)" % (svc, marker[:6]))
glines = [ln for ln in dc("logs", "--no-log-prefix", "gateway").stdout.splitlines() if " entry=" in ln]
if not any('"GET /chat/{bot_key}/files/{file_id}" 200 ' in ln for ln in glines) or not any('"POST /chat/{bot_key}/ask" ' in ln for ln in glines):
    fail("gateway access log should keep redacted chat/file requests")
print("PASS [4]: malformed/unsupported ops calls (422/405/404) recorded; ops_admin_b 200,200,200 then 429 (tenant 6 unchanged) while ops_admin_a "
      "still resets; 10-minute window holds at 9.5 min and frees one slot after the oldest reset leaves it; %d calls matched %d audit rows 1-to-1 "
      "with no tokens, passwords, bot keys or the gateway secret; gateway/api logs keep no bot keys, tokens, query strings or the secret."
      % (len(expected), len(actual)))
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
