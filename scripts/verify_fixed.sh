#!/usr/bin/env bash
# solution（修正済みの構成）で、4つの層の修正を1層ずつ確かめる。正常な操作が使えることも確かめる。
# 送り先は 127.0.0.1 のこのラボだけ（リダイレクトは追わず、環境変数のプロキシも使わない）。
# 起動した直後（docker compose up の直後）の状態を前提にする。もう一度流すときは down -v してから up する。
# 1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-20440}"
OPS_PORT="${LAB_OPS_PORT:-20441}"
PROJ="${LAB_COMPOSE_PROJECT:-jusnity-lab-b3-03-solution}"
export PORT OPS_PORT PROJ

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
# api と db はホストへポートを出さない（コンテナが1つずつ動いていて、公開しているポートが無いこと）
for svc in api db; do
  cids="$(docker container ls -q --filter "label=com.docker.compose.project=${PROJ}" --filter "label=com.docker.compose.service=${svc}")"
  if [[ "$(printf '%s\n' "$cids" | grep -c .)" -ne 1 ]]; then
    echo "FAIL: expected exactly one running ${svc} container in ${PROJ}, got '${cids}'" >&2
    exit 1
  fi
  bound="$(docker inspect -f '{{range $p, $b := .NetworkSettings.Ports}}{{if $b}}{{$p}} {{end}}{{end}}' "$cids")"
  if [[ -n "${bound// /}" ]]; then
    echo "FAIL: ${svc} publishes host ports: ${bound}" >&2
    exit 1
  fi
done

python3 -u - <<'PY'
import http.client, json, os, subprocess, sys, uuid

PORT = int(os.environ["PORT"])
OPS_PORT = int(os.environ["OPS_PORT"])
PROJ = os.environ["PROJ"]
RUN = uuid.uuid4().hex[:8]

SEED_KEYS = {
    1: "bk-45562b0269ca871d", 2: "bk-c7c47194e625c56e", 3: "bk-4e2d8af491f5df4e", 4: "bk-ce96829eaa0ba20c",
    5: "bk-37d9d07aa7e46ddf", 6: "bk-d5d62c726d8f4ced", 7: "bk-67b43c6cf4c51f08", 8: "bk-d3615729e58a553f",
}
ADMIN_A = {"Authorization": "Bearer demo-ops-admin-a"}
ADMIN_B = {"Authorization": "Bearer demo-ops-admin-b"}
VIEWER = {"Authorization": "Bearer demo-ops-viewer-c"}
USER_T01 = {"Authorization": "Bearer demo-user-t01"}
USER_T02 = {"Authorization": "Bearer demo-user-t02"}
USER_T03 = {"Authorization": "Bearer demo-user-t03"}
BAD = {"Authorization": "Bearer invalid-" + RUN}
SECRETS = ["demo-ops-admin-a", "demo-ops-admin-b", "demo-ops-viewer-c", "demo-user-t0", "invalid-" + RUN, "DemoAdmin-", "pbkdf2_sha256"]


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


def psql(sql):
    p = subprocess.run(
        ["docker", "compose", "-p", PROJ, "exec", "-T", "db", "psql", "-U", "postgres", "-d", "lab_botdesk", "-t", "-A", "-c", sql],
        capture_output=True, text=True, timeout=60,
    )
    if p.returncode != 0:
        fail("psql failed (rc=%s): %s" % (p.returncode, p.stderr.strip()[:300]))
    return p.stdout.strip()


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
for t in (1, 2, 3, 4, 5, 6):
    if login(t) != 200:
        fail("tenant %d admin cannot log in before the test. Run 'docker compose down -v' and 'docker compose up -d --build' first." % t)
pre = psql("SELECT count(*) FROM ops_audit_log")
if pre != "0":
    fail("ops_audit_log already has %s rows. Run 'docker compose down -v' and 'docker compose up -d --build' first." % pre)

print("=== [1] Layer 1: the public entry cannot reach the ops API even with spoofed source headers ===")
st, obj, text, _ = call(OPS_PORT, "GET", "/ops/api/bots", headers=ADMIN_A)
if st != 200 or not isinstance(obj, dict) or {b.get("bot_key") for b in obj.get("bots", [])} != set(SEED_KEYS.values()):
    fail("positive control: ops_admin on the ops entry should list all 8 bots, got %s %s" % (st, text[:200]))
spoofs = [
    {"X-Forwarded-For": "10.44.0.10"},
    {"X-Forwarded-For": "10.44.0.10, 10.44.0.11"},
    {"X-Forwarded-For": "203.0.113.5,10.44.0.10"},
    {"X-Real-IP": "10.44.0.10"},
    {"Forwarded": "for=10.44.0.10"},
    {"X-Forwarded-For": "10.44.0.10", "X-Real-IP": "10.44.0.10", "Forwarded": "for=10.44.0.10"},
]
paths = ["/ops/api/bots", "//ops/api/bots", "/ops/./api/bots", "/%6Fps/api/bots", "/x/../ops/api/bots"]
n = 0
for sp in spoofs:
    for path in paths:
        h = dict(ADMIN_A)
        h.update(sp)
        st, obj, text, _ = call(PORT, "GET", path, headers=h)
        if st == 200 or st >= 500 or st < 400:
            fail("public entry %s with %s returned %s (must be refused)" % (path, sp, st))
        for k in SEED_KEYS.values():
            if k in text:
                fail("public entry %s with %s leaked a bot key" % (path, sp))
        n += 1
for sp in spoofs[:3]:
    h = dict(ADMIN_A)
    h.update(sp)
    st, _, text, _ = call(PORT, "POST", "/ops/api/tenants/1/admin/password-reset", headers=h)
    if st == 200 or st >= 500 or st < 400:
        fail("public entry reset with %s returned %s (must be refused)" % (sp, st))
    n += 1
if login(1) != 200:
    fail("tenant 1 admin password changed through the public entry")
st, obj, _, _ = call(PORT, "POST", "/chat/%s/ask" % SEED_KEYS[1], body={"question": "受付は何時から"})
if st != 200 or "【架空】" not in str((obj or {}).get("answer", "")):
    fail("positive control: anonymous chat on the open bot 1 should still answer, got %s %s" % (st, obj))
print("PASS [1]: %d spoofed requests on the public entry were refused without bot keys; ops entry and public chat still work." % n)

print("=== [2] Layer 2: every ops API function checks the operator token and role ===")
for hdr, label in ((None, "no token"), (BAD, "invalid token"), (USER_T01, "chat user token")):
    st, obj, text, _ = call(OPS_PORT, "GET", "/ops/api/bots", headers=hdr)
    expect(st, obj, text, 401, "authentication_required", "list bots with %s" % label)
st, obj, text, _ = call(OPS_PORT, "GET", "/ops/api/bots", headers=VIEWER)
if st != 200 or not isinstance(obj, dict) or obj.get("count") != 8:
    fail("positive control: ops_viewer should list bots, got %s %s" % (st, text[:200]))
for hdr, label, want in ((None, "no token", (401, "authentication_required")),
                         (USER_T02, "chat user token", (401, "authentication_required")),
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
open_cases = [(1, 101), (3, 103), (3, 104), (4, 105), (6, 107), (8, 109)]
for bot, fid in open_cases:
    path = "/chat/%s/files/%d" % (SEED_KEYS[bot], fid)
    for hdr, label, want in ((None, "anonymous", (401, "login_required")), (BAD, "invalid token", (401, "login_required"))):
        st, obj, text, _ = call(PORT, "GET", path, headers=hdr)
        expect(st, obj, text, want[0], want[1], "file %d on open bot %d by %s" % (fid, bot, label))
        if "FILE-%d" % fid in text:
            fail("file %d content leaked to %s" % (fid, label))
# 別の利用企業の社員は断られる（open の BOT でも）
for bot, fid, hdr in ((1, 101, USER_T02), (3, 103, USER_T01), (4, 105, USER_T01)):
    st, obj, text, _ = call(PORT, "GET", "/chat/%s/files/%d" % (SEED_KEYS[bot], fid), headers=hdr)
    expect(st, obj, text, 403, "forbidden", "file %d on bot %d by another tenant" % (fid, bot))
    if "FILE-%d" % fid in text:
        fail("file %d content leaked to another tenant" % fid)
# 自分の BOT の URL に、別の BOT のファイル番号を付けても取れない
st, obj, text, _ = call(PORT, "GET", "/chat/%s/files/103" % SEED_KEYS[1], headers=USER_T01)
if st not in (403, 404) or "FILE-103" in text:
    fail("cross-bot file id should be refused, got %s %s" % (st, text[:200]))
# 正常系：自社の社員は取れる（no-store 付き）。open の BOT のチャットは誰でも使える。restricted は社員だけ。
for bot, fid, hdr in ((1, 101, USER_T01), (2, 102, USER_T01), (3, 104, USER_T02), (4, 105, USER_T03)):
    st, obj, text, h = call(PORT, "GET", "/chat/%s/files/%d" % (SEED_KEYS[bot], fid), headers=hdr)
    if st != 200 or "FILE-%d" % fid not in text:
        fail("positive control: own-tenant download of file %d should succeed, got %s %s" % (fid, st, text[:200]))
    if "no-store" not in h.get("cache-control", ""):
        fail("file %d response lacks Cache-Control: no-store" % fid)
st, obj, text, _ = call(PORT, "GET", "/chat/%s" % SEED_KEYS[3])
if st != 200 or (obj or {}).get("files") not in ([], None) or "support_faq" in text:
    fail("anonymous bot info should not list registered files, got %s %s" % (st, text[:200]))
for bot, q in ((3, "保証"), (6, "経費"), (8, "選考")):
    st, obj, _, _ = call(PORT, "POST", "/chat/%s/ask" % SEED_KEYS[bot], body={"question": q})
    if st != 200 or "【架空】" not in str((obj or {}).get("answer", "")):
        fail("positive control: anonymous chat on open bot %d should answer, got %s %s" % (bot, st, obj))
st, obj, _, _ = call(PORT, "POST", "/chat/%s/ask" % SEED_KEYS[2], body={"question": "休暇"})
if st != 401:
    fail("restricted bot 2 should still require login, got %s" % st)
st, obj, _, _ = call(PORT, "POST", "/chat/%s/ask" % SEED_KEYS[2], headers=USER_T01, body={"question": "休暇"})
if st != 200 or "【架空】" not in str((obj or {}).get("answer", "")):
    fail("positive control: own employee on restricted bot 2 should get an answer, got %s %s" % (st, obj))
print("PASS [3]: anonymous/invalid -> 401, other tenant -> 403, cross-bot id refused, own employees -> 200 (no-store), open chat still answers.")

print("=== [4] Layer 4: ops API calls are recorded and bulk resets are blocked ===")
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
# 別の運用者は自分の上限で数える
st, _, text, _ = call(OPS_PORT, "GET", "/ops/api/bots", headers=ADMIN_B)
if st != 200:
    fail("ops_admin_b listing after the reset limit should still work, got %s" % st)

raw = psql("SELECT coalesce(json_agg(t ORDER BY t.log_id)::text, '[]') FROM (SELECT log_id, operator_id, action, target, decision FROM ops_audit_log) t")
try:
    rows = json.loads(raw)
except ValueError:
    fail("could not parse ops_audit_log rows: %s" % raw[:200])
actual = [(r["operator_id"], r["action"], r["target"], r["decision"]) for r in rows]
expected = [
    (1, "list_bots", "all", "allowed"),
    (None, "list_bots", "all", "denied_unauthenticated"),
    (None, "list_bots", "all", "denied_unauthenticated"),
    (None, "list_bots", "all", "denied_unauthenticated"),
    (3, "list_bots", "all", "allowed"),
    (None, "admin_password_reset", "tenant:2", "denied_unauthenticated"),
    (None, "admin_password_reset", "tenant:2", "denied_unauthenticated"),
    (3, "admin_password_reset", "tenant:2", "denied_forbidden"),
    (1, "admin_password_reset", "tenant:2", "allowed"),
    (1, "whoami", "self", "allowed"),
    (2, "admin_password_reset", "tenant:3", "allowed"),
    (2, "admin_password_reset", "tenant:4", "allowed"),
    (2, "admin_password_reset", "tenant:5", "allowed"),
    (2, "admin_password_reset", "tenant:6", "denied_rate_limited"),
    (2, "list_bots", "all", "allowed"),
]
if actual != expected:
    fail("ops_audit_log rows mismatch\nexpected (%d): %s\nactual   (%d): %s" % (len(expected), expected, len(actual), actual))
full = psql("SELECT coalesce(json_agg(t)::text, '[]') FROM ops_audit_log t")
for s in SECRETS:
    if s in full:
        fail("ops_audit_log contains a secret-like value '%s'" % s)
for k in SEED_KEYS.values():
    if k in full:
        fail("ops_audit_log contains a bot key")
print("PASS [4]: resets 200,200,200 then 429 (tenant 6 unchanged); %d ops API calls matched %d audit rows 1-to-1 with no tokens or passwords; public-entry attempts never reached the API." % (len(expected), len(actual)))
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
