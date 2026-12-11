#!/usr/bin/env bash
# solution ブランチ（4層を直した構成）を、層ごとに別々に確かめる。
# どの層の修正を1つ戻しても、その層の検査で終了コード 1 になる。正常系（係員・お客さまの利用）が壊れていても 1。
# 注意：solution の実装そのもの（応答の本文・判定の文字列・variant）と完全に一致するかを見るので、
# 自分で直した main の判定には使えない（自分の修正は reproduce.sh が失敗に変わるか、記事の採点の観点で確かめる）。
# 127.0.0.1 の自分のラボだけを相手にする。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21440}"
ADMIN_PORT="${LAB_ADMIN_PORT:-21441}"
PROJECT="${COMPOSE_PROJECT_NAME:-jusnity-lab-d48-solution}"
PUBLIC_URL="http://127.0.0.1:${PORT}"
ADMIN_URL="http://127.0.0.1:${ADMIN_PORT}"
SERVICE_ID="jusnity-share-config-lab"

STAFF_A="demo-staff-token-alpha"     # account_id 1（係員）
STAFF_B="demo-staff-token-bravo"     # account_id 2（係員）
GUEST="demo-guest-token-r0001"       # account_id 3（お客さま、予約 R-0001）
RETIRED="demo-staff-token-retired"   # account_id 4（無効化済みの係員）

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

MARKER="LABMARK-$(python3 -c 'import secrets; print(secrets.token_hex(6))')"
export MARKER

dc() { docker compose -p "$PROJECT" "$@"; }
psql_q() { dc exec -T db psql -U postgres -d lab_reserve -v ON_ERROR_STOP=1 -t -A -c "$1"; }

# 判定に使う Python（assert は使わず、違えば理由を出して終了コード 1）
cat > "$TMP_DIR/lab_check.py" <<'PY'
import base64, binascii, json, os, pathlib, sys

PII = [
    "山田 太郎", "佐藤 花子", "鈴木 一郎", "高橋 美咲", "田中 健太",
    "東京都サンプル区", "090-0000-0011", "090-0000-0012", "090-0000-0013", "090-0000-0014", "090-0000-0015",
    "@example.invalid", "DM-7000-",
]
NOTE_TEXT = ["教材用の架空メモ", "そばアレルギー", "車いすを利用"]
SHARE_FIELDS = {"note_id", "reservation_code", "ride_date", "category", "message", "care_request"}


def read(p):
    return pathlib.Path(p).read_text(encoding="utf-8", errors="replace")


def decoded_variants(text):
    """本文そのものに加え、JSON の文字列値を Base64（標準・URL 安全）として戻した結果も返す。"""
    out = [text]
    try:
        obj = json.loads(text)
    except ValueError:
        return out
    stack = [obj]
    while stack:
        cur = stack.pop()
        if isinstance(cur, dict):
            stack.extend(cur.values())
        elif isinstance(cur, list):
            stack.extend(cur)
        elif isinstance(cur, str) and len(cur) >= 8:
            for fn in (base64.b64decode, base64.urlsafe_b64decode):
                try:
                    raw = fn(cur + "=" * (-len(cur) % 4))
                    out.append(raw.decode("utf-8"))
                except (binascii.Error, ValueError, UnicodeDecodeError):
                    pass
    return out


def find(text, words):
    hay = "\n".join(decoded_variants(text))
    return [w for w in words if w in hay]


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


cmd = sys.argv[1]
if cmd == "ready":
    try:
        d = json.loads(sys.stdin.read())
    except ValueError:
        sys.exit(1)
    # 未認証で見える /ready は、識別子と状態だけを返す（件数などの中身を出さない）
    sys.exit(0 if d == {"status": "ok", "service": sys.argv[2], "variant": "hardened-solution"} else 1)

elif cmd == "nocontent":
    # 拒否された応答に、個人情報・メモの本文・今回の目印が（符号化した形でも）入っていない
    words = PII + NOTE_TEXT + [os.environ["MARKER"]]
    for p in sys.argv[2:]:
        hit = find(read(p), words)
        if hit:
            fail(f"denied response {pathlib.Path(p).name} leaked {hit[:3]}")

elif cmd == "body":
    want = json.loads(sys.argv[3])
    try:
        got = json.loads(read(sys.argv[2]))
    except ValueError:
        fail(f"{pathlib.Path(sys.argv[2]).name} is not JSON: {read(sys.argv[2])[:120]!r}")
    if got != want:
        fail(f"{pathlib.Path(sys.argv[2]).name} body {got} != {want}")

elif cmd == "note_id":
    d = json.loads(read(sys.argv[2]))
    if not isinstance(d.get("note_id"), int):
        fail(f"POST did not return an integer note_id: {d}")
    print(d["note_id"])

elif cmd == "share":
    # 層2：係員への応答でも、共有に要る項目だけを平文で返し、連絡先を（符号化した形も含め）返さない
    list_p, detail_p, note_id = sys.argv[2], sys.argv[3], int(sys.argv[4])
    marker = os.environ["MARKER"]
    for p in (list_p, detail_p):
        hit = find(read(p), PII)
        if hit:
            fail(f"staff share response {pathlib.Path(p).name} contains contact details {hit[:3]} (raw or decoded)")
    listing = json.loads(read(list_p))
    if set(listing) != {"count", "items"} or not isinstance(listing["items"], list):
        fail(f"list top-level keys {sorted(listing)}")
    items = listing["items"]
    if listing["count"] != len(items) or len(items) < 7:
        fail(f"list count={listing['count']} items={len(items)} (expected >= 7 incl. seeded 6 + new)")
    for it in items:
        if set(it) != SHARE_FIELDS:
            fail(f"list item keys {sorted(it)} != {sorted(SHARE_FIELDS)}")
    mine = [it for it in items if it["note_id"] == note_id]
    if len(mine) != 1 or marker not in mine[0]["message"] or mine[0]["reservation_code"] != "R-0003":
        fail(f"new note {note_id} not returned in plain text: {mine}")
    if not any(it.get("care_request") == "そばアレルギーあり（架空）" for it in items):
        fail("seeded care_request missing from the staff list (share feature broken)")
    detail = json.loads(read(detail_p))
    if set(detail) != {"item"} or set(detail["item"]) != SHARE_FIELDS or detail["item"]["note_id"] != note_id \
            or marker not in detail["item"]["message"]:
        fail(f"detail response unexpected: {detail}")

elif cmd == "ledger":
    # 予約台帳（スタッフ認証の内側）は連絡先を返し続ける＝正常系
    d = json.loads(read(sys.argv[2]))
    names = [x.get("guest_name") for x in d.get("items", [])]
    if "山田 太郎" not in names or len(names) != 5:
        fail(f"staff ledger unexpected: {names}")

elif cmd == "reports":
    # 係員向けの集計は、係員には返る（連絡先を含まない）
    d = json.loads(read(sys.argv[2]))
    rides = d.get("rides")
    if not isinstance(rides, list) or len(rides) != 3 or set(rides[0]) != {"ride_date", "reservations", "seats_booked", "share_notes"}:
        fail(f"staff daily report unexpected: {d}")
    hit = find(read(sys.argv[2]), PII)
    if hit:
        fail(f"daily report contains contact details {hit[:3]}")

elif cmd == "customer":
    d = json.loads(read(sys.argv[2]))
    if d != {"reservation": {"reservation_code": "R-0001", "ride_date": "2026-04-04", "seats": 2}}:
        fail(f"customer reservation unexpected: {d}")

elif cmd == "ports":
    import subprocess
    port, admin_port = sys.argv[2], sys.argv[3]
    ids = {}
    for svc in ("app", "db", "gateway"):
        ids[svc] = subprocess.run(["docker", "compose", "-p", os.environ["PROJECT"], "ps", "-q", svc],
                                  capture_output=True, text=True, check=True).stdout.strip()
        if not ids[svc]:
            fail(f"service {svc} is not running")
    def ports(cid):
        out = subprocess.run(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid],
                             capture_output=True, text=True, check=True).stdout
        return json.loads(out) or {}
    for svc in ("app", "db"):
        if any(v for v in ports(ids[svc]).values()):
            fail(f"{svc} publishes host ports: {ports(ids[svc])}")
    gw = {k: v for k, v in ports(ids["gateway"]).items() if v}
    want = {"8080/tcp": port, "8081/tcp": admin_port}
    if set(gw) != set(want):
        fail(f"gateway published {sorted(gw)} != {sorted(want)}")
    for k, hp in want.items():
        if len(gw[k]) != 1 or gw[k][0].get("HostIp") != "127.0.0.1" or gw[k][0].get("HostPort") != hp:
            fail(f"gateway {k} is not bound to 127.0.0.1:{hp}: {gw[k]}")

elif cmd == "audit":
    expect_p, actual_p = sys.argv[2], sys.argv[3]
    raw = read(actual_p)
    rows = json.loads(raw)
    actual = [(r["actor_account_id"], r["method"], r["path"], r["decision"], r["status_code"]) for r in rows]
    expected = []
    for line in read(expect_p).splitlines():
        a, m, p, d, s = line.split("\t")
        expected.append((None if a == "null" else int(a), m, p, d, int(s)))
    if actual != expected:
        fail("audit rows mismatch\n  expected (%d): %s\n  actual   (%d): %s" % (len(expected), expected, len(actual), actual))
    leaked = [w for w in PII + NOTE_TEXT + [os.environ["MARKER"], "demo-staff-token", "demo-guest-token", "Bearer"] if w in raw]
    if leaked:
        fail(f"audit rows contain secrets or personal data: {leaked}")
    print(len(actual))
else:
    fail(f"unknown check {cmd}")
PY
export PROJECT
check() { python3 "$TMP_DIR/lab_check.py" "$@"; }

AUDIT_EXPECT="$TMP_DIR/audit_expect.tsv"
: > "$AUDIT_EXPECT"

# req 名前 入口URL メソッド パス トークン 期待HTTP 監査の主体(null/番号/-) 監査の判定(-は記録しない) [JSON本文]
req() {
  local name="$1" base="$2" method="$3" path="$4" token="$5" want="$6" actor="$7" decision="$8" data="${9:-}"
  local args=(-sS --path-as-is -o "$TMP_DIR/${name}.body" -w '%{http_code}' -m 5 -X "$method")
  if [[ -n "$token" ]]; then args+=(-H "Authorization: Bearer ${token}"); fi
  if [[ -n "$data" ]]; then args+=(-H "Content-Type: application/json" --data "$data"); fi
  local code
  if ! code="$(curl "${args[@]}" "${base}${path}")"; then
    echo "FAIL: ${name}: curl could not reach ${base}${path}" >&2
    exit 1
  fi
  if [[ "$code" != "$want" ]]; then
    echo "FAIL: ${name}: expected HTTP ${want}, got ${code} (${method} ${base}${path})" >&2
    exit 1
  fi
  if [[ "$decision" != "-" ]]; then
    printf '%s\t%s\t%s\t%s\t%s\n' "$actor" "$method" "${path%%\?*}" "$decision" "$want" >> "$AUDIT_EXPECT"
  fi
}

wait_ready() {
  local base="$1" label="$2"
  for _ in $(seq 1 30); do
    if curl -fsS -m 2 "${base}/ready" 2>/dev/null | check ready "$SERVICE_ID" 2>/dev/null; then
      echo "ready: ${label} (${base})"
      return 0
    fi
    sleep 1
  done
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${base} (${label}). 別のサービスが同じポートにいないか確かめてください" >&2
  exit 1
}

echo "=== [0] Waiting for ${SERVICE_ID} (hardened-solution) on public ${PUBLIC_URL} and staff ${ADMIN_URL} ==="
wait_ready "$PUBLIC_URL" "public entrance"
wait_ready "$ADMIN_URL" "staff entrance"
start_audit_id="$(psql_q "SELECT coalesce(max(audit_id), 0) FROM lab_access_audit;")"
notes_before="$(psql_q "SELECT count(*) FROM lab_share_notes;")"
if ! [[ "$start_audit_id" =~ ^[0-9]+$ && "$notes_before" =~ ^[0-9]+$ ]]; then
  echo "FAIL: could not read audit/notes baseline (audit='${start_audit_id}', notes='${notes_before}')" >&2
  exit 1
fi

echo "=== [1] Layer 1 (authorization, deny by default) on the staff entrance ==="
# 拒否されるべき要求（形を変えて複数）。どれも書き込みを起こさず、本文を返さない
req l1_unauth_list    "$ADMIN_URL" GET  "/api/staff/share-notes"            ""         401 null denied_unauthenticated
req l1_unauth_detail  "$ADMIN_URL" GET  "/api/staff/share-notes/1"          ""         401 null denied_unauthenticated
req l1_unauth_query   "$ADMIN_URL" GET  "/api/staff/share-notes?limit=100"  ""         401 null denied_unauthenticated
req l1_unauth_slash   "$ADMIN_URL" GET  "/api/staff/share-notes/"           ""         401 null denied_unauthenticated
req l1_unauth_post    "$ADMIN_URL" POST "/api/staff/share-notes"            ""         401 null denied_unauthenticated \
  "{\"reservation_code\":\"R-0003\",\"category\":\"contact\",\"message\":\"unauth ${MARKER}\"}"
req l1_unauth_newpath "$ADMIN_URL" GET  "/api/staff/share-notes-export"     ""         401 null denied_unauthenticated
req l1_unauth_ledger  "$ADMIN_URL" GET  "/api/admin/reservations"           ""         401 null denied_unauthenticated
# 既定で拒否：どの許可リスト（公開・お客さま・/api/staff/・/api/admin/）にも無いパスも、未認証なら 401（ルートが無くても 404 より先に拒否）
req l1_unauth_internal "$ADMIN_URL" GET "/api/internal/x"                   ""         401 null denied_unauthenticated
req l1_unauth_notes   "$ADMIN_URL" GET  "/api/notes"                        ""         401 null denied_unauthenticated
# 既定で拒否：最初からある係員向けの集計 /api/reports/daily は、どこにも名前を書き足していないが係員の認証が必須
req l1_unauth_reports "$ADMIN_URL" GET  "/api/reports/daily"                ""         401 null denied_unauthenticated
# 正規化していないパス（「..」入り）は、公開の許可リストに当てはめない（スタッフ用の入口はパスをそのまま転送する）
req l1_unauth_dotdot  "$ADMIN_URL" GET  "/api/public/../staff/share-notes"  ""         401 null denied_unauthenticated
req l1_bad_token      "$ADMIN_URL" GET  "/api/staff/share-notes"            "not-a-real-token" 401 null denied_unauthenticated
req l1_retired        "$ADMIN_URL" GET  "/api/staff/share-notes"            "$RETIRED" 401 null denied_unauthenticated
req l1_guest_list     "$ADMIN_URL" GET  "/api/staff/share-notes"            "$GUEST"   403 3 denied_forbidden
req l1_guest_post     "$ADMIN_URL" POST "/api/staff/share-notes"            "$GUEST"   403 3 denied_forbidden \
  "{\"reservation_code\":\"R-0001\",\"category\":\"contact\",\"message\":\"guest ${MARKER}\"}"
req l1_staff_on_cust  "$ADMIN_URL" GET  "/api/customer/reservation"         "$STAFF_A" 403 1 denied_forbidden
req l1_guest_reports  "$ADMIN_URL" GET  "/api/reports/daily"                "$GUEST"   403 3 denied_forbidden
for n in l1_unauth_list l1_unauth_detail l1_unauth_query l1_unauth_slash l1_unauth_post l1_unauth_newpath l1_unauth_ledger \
         l1_unauth_internal l1_unauth_notes l1_unauth_reports l1_unauth_dotdot l1_bad_token l1_retired; do
  check body "$TMP_DIR/${n}.body" '{"detail": "authentication_required"}'
done
for n in l1_guest_list l1_guest_post l1_staff_on_cust l1_guest_reports; do
  check body "$TMP_DIR/${n}.body" '{"detail": "forbidden"}'
done
check nocontent "$TMP_DIR"/l1_*.body
notes_after_denied="$(psql_q "SELECT count(*) FROM lab_share_notes;")"
if [[ "$notes_after_denied" != "$notes_before" ]]; then
  echo "FAIL: denied POSTs changed lab_share_notes (before=${notes_before}, after=${notes_after_denied})" >&2
  exit 1
fi
# 正常系：係員は登録・一覧・詳細・予約台帳を使える
req s_post   "$ADMIN_URL" POST "/api/staff/share-notes" "$STAFF_A" 201 1 allowed \
  "{\"reservation_code\":\"R-0003\",\"category\":\"contact\",\"message\":\"verify ${MARKER}\"}"
new_id="$(check note_id "$TMP_DIR/s_post.body")"
req s_list   "$ADMIN_URL" GET "/api/staff/share-notes"           "$STAFF_A" 200 1 allowed
req s_detail "$ADMIN_URL" GET "/api/staff/share-notes/${new_id}" "$STAFF_B" 200 2 allowed
req s_absent "$ADMIN_URL" GET "/api/staff/share-notes/999999"    "$STAFF_B" 404 2 failed
req s_ledger "$ADMIN_URL" GET "/api/admin/reservations"          "$STAFF_A" 200 1 allowed
check ledger "$TMP_DIR/s_ledger.body"
req s_reports "$ADMIN_URL" GET "/api/reports/daily"              "$STAFF_B" 200 2 allowed
check reports "$TMP_DIR/s_reports.body"
notes_after="$(psql_q "SELECT count(*) FROM lab_share_notes;")"
if [[ "$notes_after" != "$((notes_before + 1))" ]]; then
  echo "FAIL: staff POST should add exactly 1 note (before=${notes_before}, after=${notes_after})" >&2
  exit 1
fi
echo "PASS [1]: 13 unauthenticated/invalid/disabled requests (incl. paths outside every allow list, the unlisted daily report and a '..' path) -> 401, 4 role mismatches -> 403, no write by denied POSTs; staff can post/list/read notes (note ${new_id}) and read the ledger and daily report."

echo "=== [2] Layer 2 (response data: plain, minimal fields, no encoded contact details) ==="
check share "$TMP_DIR/s_list.body" "$TMP_DIR/s_detail.body" "$new_id"
# 画面の殻（スタッフ用の入口）も、符号化を戻す処理（atob など）を持たない
req s_shell "$ADMIN_URL" GET "/admin/share" "" 200 - -
if grep -Eq "atob|encoded" "$TMP_DIR/s_shell.body"; then
  echo "FAIL: /admin/share still decodes an encoded payload" >&2
  exit 1
fi
echo "PASS [2]: staff list/detail return only note_id, reservation_code, ride_date, category, message, care_request in plain JSON; no name/address/phone/email/member number even after Base64 decoding."

echo "=== [3] Layer 3 (route separation: public entrance forwards customer routes only) ==="
req p_top      "$PUBLIC_URL" GET "/"                         ""         200 - -
req p_avail    "$PUBLIC_URL" GET "/api/public/availability"  ""         200 - -
req p_customer "$PUBLIC_URL" GET "/api/customer/reservation" "$GUEST"   200 3 allowed
req p_cust_un  "$PUBLIC_URL" GET "/api/customer/reservation" ""         401 null denied_unauthenticated
check customer "$TMP_DIR/p_customer.body"
if ! grep -q "デモ食堂列車" "$TMP_DIR/p_top.body"; then
  echo "FAIL: public top page did not render" >&2
  exit 1
fi
python3 - "$TMP_DIR/p_avail.body" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
rides = d.get("rides")
if not isinstance(rides, list) or len(rides) != 3 or set(rides[0]) != {"ride_date", "seats_left"}:
    print(f"FAIL: public availability unexpected: {d}", file=sys.stderr)
    sys.exit(1)
PY
# 係員のトークンを付けても、公開用の入口からは管理画面・スタッフ用 API に届かない（ゲートウェイで 404、アプリに届かないので監査にも残らない）
req p_staff_list   "$PUBLIC_URL" GET "/api/staff/share-notes"              "$STAFF_A" 404 - -
req p_staff_detail "$PUBLIC_URL" GET "/api/staff/share-notes/${new_id}"    "$STAFF_A" 404 - -
req p_ledger       "$PUBLIC_URL" GET "/api/admin/reservations"             "$STAFF_A" 404 - -
req p_shell        "$PUBLIC_URL" GET "/admin/share"                        "$STAFF_A" 404 - -
req p_dslash       "$PUBLIC_URL" GET "//api/staff/share-notes"             "$STAFF_A" 404 - -
req p_case         "$PUBLIC_URL" GET "/API/staff/share-notes"              "$STAFF_A" 404 - -
req p_dotdot       "$PUBLIC_URL" GET "/api/public/../staff/share-notes"    "$STAFF_A" 404 - -
req p_encdot       "$PUBLIC_URL" GET "/api/public/%2e%2e/staff/share-notes" "$STAFF_A" 404 - -
req p_unauth       "$PUBLIC_URL" GET "/api/staff/share-notes"              ""         404 - -
req p_reports      "$PUBLIC_URL" GET "/api/reports/daily"                  "$STAFF_A" 404 - -
for n in p_staff_list p_staff_detail p_ledger p_shell p_dslash p_case p_dotdot p_encdot p_unauth p_reports; do
  check body "$TMP_DIR/${n}.body" '{"detail": "not_found"}'
done
check nocontent "$TMP_DIR"/p_staff_*.body "$TMP_DIR"/p_ledger.body "$TMP_DIR"/p_shell.body "$TMP_DIR"/p_dslash.body \
  "$TMP_DIR"/p_case.body "$TMP_DIR"/p_dotdot.body "$TMP_DIR"/p_encdot.body "$TMP_DIR"/p_unauth.body "$TMP_DIR"/p_reports.body
if grep -q "/api/staff/" "$TMP_DIR/p_shell.body"; then
  echo "FAIL: public entrance still reveals the staff API URL" >&2
  exit 1
fi
check ports "$PORT" "$ADMIN_PORT"
echo "PASS [3]: public entrance serves /, /api/public/, /api/customer/ only; 10 staff/admin/report path variants -> 404 even with a staff token; only gateway publishes 127.0.0.1:${PORT} and 127.0.0.1:${ADMIN_PORT}."

echo "=== [4] Layer 4 (audit trail: every protected request recorded 1-to-1, no secrets) ==="
psql_q "SELECT coalesce(json_agg(t ORDER BY t.audit_id)::text, '[]') FROM (SELECT audit_id, actor_account_id, method, path, decision, status_code FROM lab_access_audit WHERE audit_id > ${start_audit_id}) t;" \
  > "$TMP_DIR/audit_actual.json"
n_audit="$(check audit "$AUDIT_EXPECT" "$TMP_DIR/audit_actual.json")"
# アプリの DB ロールは監査の行を読めず・書き換えられず・消せず、書けるのは決めた5列だけ（日付や番号を偽れない）
privs="$(psql_q "SELECT string_agg(c || '=' || has_column_privilege('lab_app', 'lab_access_audit', c, 'INSERT')::text, ',' ORDER BY c)
  || ';' || has_table_privilege('lab_app', 'lab_access_audit', 'SELECT')::text
  || ',' || has_table_privilege('lab_app', 'lab_access_audit', 'UPDATE')::text
  || ',' || has_table_privilege('lab_app', 'lab_access_audit', 'DELETE')::text
  || ',' || has_table_privilege('lab_app', 'lab_access_audit', 'TRUNCATE')::text
  FROM unnest(ARRAY['actor_account_id','audit_id','decision','method','occurred_at','path','status_code']) AS c;")"
want_privs="actor_account_id=true,audit_id=false,decision=true,method=true,occurred_at=false,path=true,status_code=true;false,false,false,false"
if [[ "$privs" != "$want_privs" ]]; then
  echo "FAIL: lab_app privileges on lab_access_audit are not insert-only on the 5 app columns (got '${privs}')" >&2
  exit 1
fi
echo "PASS [4]: ${n_audit} protected requests (allowed, denied_unauthenticated, denied_forbidden, failed) matched lab_access_audit 1-to-1 without tokens or personal data; lab_app may only INSERT the 5 app columns."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
