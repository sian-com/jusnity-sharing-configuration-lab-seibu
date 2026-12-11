#!/usr/bin/env bash
# main ブランチ（脆弱性のある構成）で、4つの層の問題がそろって再現することを確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。127.0.0.1 の自分のラボだけを相手にする。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21440}"
ADMIN_PORT="${LAB_ADMIN_PORT:-21441}"
PROJECT="${COMPOSE_PROJECT_NAME:-jusnity-lab-d48-main}"
PUBLIC_URL="http://127.0.0.1:${PORT}"
ADMIN_URL="http://127.0.0.1:${ADMIN_PORT}"
SERVICE_ID="jusnity-share-config-lab"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

dc() { docker compose -p "$PROJECT" "$@"; }
psql_q() { dc exec -T db psql -U postgres -d lab_reserve -v ON_ERROR_STOP=1 -t -A -c "$1"; }

wait_ready() {
  local base="$1" label="$2" resp
  for _ in $(seq 1 30); do
    resp="$(curl -fsS -m 2 "${base}/ready" 2>/dev/null || true)"
    if printf '%s' "$resp" | python3 -c 'import sys,json
d=json.load(sys.stdin)
sys.exit(0 if d.get("service")==sys.argv[1] and d.get("status")=="ok" else 1)' "$SERVICE_ID" 2>/dev/null; then
      echo "ready: ${label} (${base}) variant=$(printf '%s' "$resp" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("variant"))')"
      return 0
    fi
    sleep 1
  done
  echo "ERROR: ${SERVICE_ID} did not become ready on ${base} (${label}). 別のサービスが同じポートにいないか確かめてください" >&2
  exit 1
}

echo "=== [0] Waiting for ${SERVICE_ID} on public ${PUBLIC_URL} and staff ${ADMIN_URL} ==="
wait_ready "$PUBLIC_URL" "public entrance"
wait_ready "$ADMIN_URL" "staff entrance"

pre_audit="$(psql_q "SELECT count(*) FROM lab_access_audit;")"
if ! [[ "$pre_audit" =~ ^[0-9]+$ ]]; then
  echo "FAIL: could not read lab_access_audit count (got '${pre_audit}')" >&2
  exit 1
fi

echo "=== [1] Route layer: the public entrance serves the staff share page, and its source reveals the API URL ==="
code="$(curl -sS -o "$TMP_DIR/admin_share.html" -w '%{http_code}' -m 5 "${PUBLIC_URL}/admin/share")"
if [[ "$code" != "200" ]]; then
  echo "FAIL: expected public entrance to serve /admin/share with 200, got ${code}" >&2
  exit 1
fi
api_path="$(python3 - "$TMP_DIR/admin_share.html" <<'PY'
import pathlib, re, sys
body = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r'SHARE_API\s*=\s*"(/[^"]+)"', body)
if not m:
    sys.exit("FAIL: share API URL not found in /admin/share source")
print(m.group(1))
PY
)"
if [[ "$api_path" != "/api/staff/share-notes" ]]; then
  echo "FAIL: unexpected share API path '${api_path}'" >&2
  exit 1
fi
echo "REPRODUCED [1]: public entrance (${PORT}) served the staff page; its source exposed ${api_path}"

echo "=== [2] Authorization layer: the share API answers without any login (old admin API is still protected) ==="
code_pub="$(curl -sS -o "$TMP_DIR/notes_public.json" -w '%{http_code}' -m 5 "${PUBLIC_URL}${api_path}")"
code_adm="$(curl -sS -o "$TMP_DIR/notes_admin.json" -w '%{http_code}' -m 5 "${ADMIN_URL}${api_path}")"
code_one="$(curl -sS -o "$TMP_DIR/note_one.json" -w '%{http_code}' -m 5 "${PUBLIC_URL}${api_path}/1")"
code_old="$(curl -sS -o "$TMP_DIR/old_admin.json" -w '%{http_code}' -m 5 "${PUBLIC_URL}/api/admin/reservations")"
code_old_staff="$(curl -sS -o "$TMP_DIR/old_admin_staff.json" -w '%{http_code}' -m 5 -H "Authorization: Bearer demo-staff-token-alpha" "${ADMIN_URL}/api/admin/reservations")"
for pair in "public-list:${code_pub}:200" "staff-entrance-list:${code_adm}:200" "public-detail:${code_one}:200" "old-admin-unauth:${code_old}:401" "old-admin-staff:${code_old_staff}:200"; do
  IFS=: read -r label got want <<<"$pair"
  if [[ "$got" != "$want" ]]; then
    echo "FAIL: ${label} expected HTTP ${want}, got ${got}" >&2
    exit 1
  fi
done
python3 - "$TMP_DIR/old_admin.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d != {"detail": "authentication_required"}:
    sys.exit(f"FAIL: unexpected 401 body for old admin API: {d}")
PY
echo "REPRODUCED [2]: ${api_path} returned 200 without login on both entrances, while /api/admin/reservations returned 401 (coverage gap)"

echo "=== [3] Response-data layer: the 'encoded' payload is plain Base64 and decodes to contact details ==="
python3 - "$TMP_DIR/notes_public.json" "$TMP_DIR/note_one.json" <<'PY'
import base64, json, pathlib, sys

listing = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
one = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
items = listing.get("items")
if not isinstance(items, list) or len(items) < 6:
    sys.exit(f"FAIL: expected at least 6 share notes, got {type(items).__name__} {len(items) if isinstance(items, list) else ''}")

raw_text = json.dumps(listing, ensure_ascii=False)
for plain in ("山田 太郎", "090-0000-0011", "taro.yamada@example.invalid"):
    if plain in raw_text:
        sys.exit(f"FAIL: expected contact details to be hidden by encoding in the raw body, but found '{plain}'")

decoded = []
for item in items:
    enc = item.get("encoded")
    if not isinstance(enc, str):
        sys.exit("FAIL: item without 'encoded' payload")
    decoded.append(json.loads(base64.b64decode(enc, validate=True).decode("utf-8")))

need = {"guest_name", "guest_address", "guest_phone", "guest_email", "member_no", "care_request", "message"}
missing = need - set(decoded[0].keys())
if missing:
    sys.exit(f"FAIL: decoded payload missing {sorted(missing)}")
names = {d["guest_name"] for d in decoded}
if "山田 太郎" not in names or "佐藤 花子" not in names:
    sys.exit(f"FAIL: decoded names unexpected: {sorted(names)}")
care = [d for d in decoded if d.get("care_request")]
if len(care) < 3:
    sys.exit(f"FAIL: expected care requests in decoded payloads, got {len(care)}")
one_dec = json.loads(base64.b64decode(one["item"]["encoded"], validate=True).decode("utf-8"))
if one_dec.get("guest_phone") != "090-0000-0011":
    sys.exit(f"FAIL: detail endpoint decoded phone unexpected: {one_dec.get('guest_phone')}")
print(f"REPRODUCED [3]: decoded {len(decoded)} notes with a single Base64 decode; "
      f"{len(names)} guests' name/address/phone/email/member number, {len(care)} care requests")
PY

echo "=== [4] Monitoring layer: none of the above access left a trace in lab_access_audit ==="
post_audit="$(psql_q "SELECT count(*) FROM lab_access_audit;")"
if [[ "$post_audit" != "$pre_audit" ]]; then
  echo "FAIL: expected no new audit rows on vulnerable main (pre=${pre_audit}, post=${post_audit})" >&2
  exit 1
fi
echo "REPRODUCED [4]: unauthenticated reads of the share API added 0 rows to lab_access_audit (pre=${pre_audit}, post=${post_audit})"

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
