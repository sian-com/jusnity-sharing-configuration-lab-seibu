"""教材用の予約サイト（架空の「デモ食堂列車」）。

main ブランチ＝脆弱性のある構成。実在のサービス・システムの実装を写したものではありません。
"""
import base64
import html
import json
import os
from datetime import date, datetime

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-share-config-lab"
VARIANT = "vulnerable-main"

app = FastAPI(title="Demo Dining Train Reservation (lab)", docs_url=None, redoc_url=None, openapi_url=None)


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def to_jsonable(value):
    if isinstance(value, (date, datetime)):
        return value.isoformat()
    return value


def bearer_token(request: Request) -> str | None:
    auth = request.headers.get("authorization", "")
    if not auth.startswith("Bearer "):
        return None
    token = auth[len("Bearer "):].strip()
    return token or None


def lookup_account(request: Request):
    """有効なアカウントだけを返す（トークンなし・不明・無効化済みは None）。"""
    token = bearer_token(request)
    if token is None:
        return None
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT account_id, role, reservation_code, is_active FROM lab_accounts WHERE api_token = %s",
            (token,),
        )
        acct = cur.fetchone()
    if acct is None or not acct["is_active"]:
        return None
    return acct


# --- access guard (begin) ---
# スタッフ認証をかける範囲（前方一致）。
# 誤設定：あとから追加した「スタッフ間の情報共有」機能（/api/staff/）を、この一覧へ足し忘れている。
# 一覧に無いパスは、何も確かめずにそのまま応答する（既定で許可）。
STAFF_ONLY_PREFIXES = ("/api/admin/",)


@app.middleware("http")
async def access_guard(request: Request, call_next):
    if request.url.path.startswith(STAFF_ONLY_PREFIXES):
        acct = lookup_account(request)
        if acct is None:
            return JSONResponse({"detail": "authentication_required"}, status_code=401)
        if acct["role"] != "staff":
            return JSONResponse({"detail": "forbidden"}, status_code=403)
        request.state.account = acct
    return await call_next(request)
# --- access guard (end) ---


@app.get("/ready")
def ready():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT count(*) AS n FROM lab_share_notes")
        n = cur.fetchone()["n"]
    return {"status": "ok", "service": SERVICE_ID, "variant": VARIANT, "share_notes": n}


def load_availability():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            """
            SELECT r.ride_date, r.seats_total - coalesce(sum(v.seats), 0) AS seats_left
            FROM lab_rides r LEFT JOIN lab_reservations v ON v.ride_date = r.ride_date
            GROUP BY r.ride_date, r.seats_total
            ORDER BY r.ride_date
            """
        )
        return [{"ride_date": to_jsonable(r["ride_date"]), "seats_left": r["seats_left"]} for r in cur.fetchall()]


@app.get("/", response_class=HTMLResponse)
def top_page():
    rows = "".join(
        f"<li>{html.escape(r['ride_date'])}：残り {int(r['seats_left'])} 席</li>" for r in load_availability()
    )
    return (
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'>"
        "<title>デモ食堂列車 予約サイト（教材）</title></head><body>"
        "<h1>デモ食堂列車 予約サイト（教材用の架空サイト）</h1>"
        f"<h2>運行日と空席</h2><ul>{rows}</ul>"
        "<p>ご予約後のご連絡は係員が承ります（教材のため受付画面は省略）。</p>"
        "</body></html>"
    )


@app.get("/api/public/availability")
def public_availability():
    return {"rides": load_availability()}


@app.get("/api/customer/reservation")
def customer_reservation(request: Request):
    acct = lookup_account(request)
    if acct is None:
        return JSONResponse({"detail": "authentication_required"}, status_code=401)
    if acct["role"] != "customer":
        return JSONResponse({"detail": "forbidden"}, status_code=403)
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT reservation_code, ride_date, seats FROM lab_reservations WHERE reservation_code = %s",
            (acct["reservation_code"],),
        )
        row = cur.fetchone()
    if row is None:
        return JSONResponse({"detail": "not_found"}, status_code=404)
    return {"reservation": {k: to_jsonable(v) for k, v in row.items()}}


# 管理画面の「情報共有」ページ（画面の殻だけ。データは下の API から取る）。
# ブラウザの開発者ツールの通信一覧やページのソースを見れば、API の URL は誰でも分かる。
ADMIN_SHARE_PAGE = """<!doctype html><html lang='ja'><head><meta charset='utf-8'>
<title>管理画面：スタッフ間の情報共有（教材）</title></head><body>
<h1>スタッフ間の情報共有（教材用の架空の管理画面）</h1>
<p>ログイン処理は教材では省略しています（sessionStorage の lab_staff_token を使います）。</p>
<ul id='notes'></ul>
<script>
const SHARE_API = "/api/staff/share-notes";
async function loadNotes() {
  const token = sessionStorage.getItem("lab_staff_token") || "";
  const res = await fetch(SHARE_API, { headers: token ? { Authorization: "Bearer " + token } : {} });
  if (!res.ok) { document.getElementById("notes").textContent = "読み込めませんでした（" + res.status + "）"; return; }
  const data = await res.json();
  for (const item of data.items || []) {
    let note = item;
    if (item.encoded) {
      const bytes = Uint8Array.from(atob(item.encoded), (c) => c.charCodeAt(0));
      note = JSON.parse(new TextDecoder().decode(bytes));
    }
    const li = document.createElement("li");
    li.textContent = `${note.reservation_code} [${note.category}] ${note.message}`;
    document.getElementById("notes").appendChild(li);
  }
}
loadNotes();
</script></body></html>"""


@app.get("/admin/share", response_class=HTMLResponse)
def admin_share_page():
    return ADMIN_SHARE_PAGE


@app.get("/api/admin/reservations")
def admin_reservations():
    # 予約台帳（連絡先を含む）。スタッフ認証の内側にある既存の API。
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT * FROM lab_reservations ORDER BY reservation_code")
        rows = cur.fetchall()
    return {"items": [{k: to_jsonable(v) for k, v in r.items()} for r in rows]}


@app.get("/api/reports/daily")
def daily_report():
    # 係員向けの運行日ごとの集計（予約数・座席数・共有メモ数）。連絡先は含まない。
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            """
            SELECT r.ride_date,
                   (SELECT count(*) FROM lab_reservations v WHERE v.ride_date = r.ride_date) AS reservations,
                   (SELECT coalesce(sum(v.seats), 0) FROM lab_reservations v WHERE v.ride_date = r.ride_date) AS seats_booked,
                   (SELECT count(*) FROM lab_share_notes n JOIN lab_reservations v ON v.reservation_code = n.reservation_code
                     WHERE v.ride_date = r.ride_date) AS share_notes
            FROM lab_rides r ORDER BY r.ride_date
            """
        )
        rows = cur.fetchall()
    return {"rides": [{k: to_jsonable(v) for k, v in r.items()} for r in rows]}


# --- share-note view (begin) ---
# 共有メモに予約台帳の連絡先をまるごと結合し、JSON を Base64 で符号化して返す。
# 「そのままでは読めない」が、Base64 は鍵なしで誰でも元に戻せる（暗号化ではない）。
SHARE_NOTE_SQL = """
    SELECT n.note_id, n.reservation_code, r.ride_date, r.guest_name, r.guest_address,
           r.guest_phone, r.guest_email, r.member_no, n.category, n.message, n.care_request
    FROM lab_share_notes n JOIN lab_reservations r ON r.reservation_code = n.reservation_code
"""


def note_view(row) -> dict:
    raw = json.dumps({k: to_jsonable(v) for k, v in row.items()}, ensure_ascii=False)
    return {"note_id": row["note_id"], "encoded": base64.b64encode(raw.encode("utf-8")).decode("ascii")}
# --- share-note view (end) ---


@app.get("/api/staff/share-notes")
def list_share_notes():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(SHARE_NOTE_SQL + " ORDER BY n.note_id")
        rows = cur.fetchall()
    return {"count": len(rows), "items": [note_view(r) for r in rows]}


@app.get("/api/staff/share-notes/{note_id}")
def get_share_note(note_id: int):
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(SHARE_NOTE_SQL + " WHERE n.note_id = %s", (note_id,))
        row = cur.fetchone()
    if row is None:
        return JSONResponse({"detail": "not_found"}, status_code=404)
    return {"item": note_view(row)}


class ShareNoteIn(BaseModel):
    reservation_code: str = Field(min_length=1, max_length=32)
    category: str = Field(pattern="^(contact|care|other)$")
    message: str = Field(min_length=1, max_length=500)
    care_request: str | None = Field(default=None, max_length=200)


@app.post("/api/staff/share-notes", status_code=201)
def create_share_note(note: ShareNoteIn, request: Request):
    acct = getattr(request.state, "account", None)
    created_by = acct["account_id"] if acct else None
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            """
            INSERT INTO lab_share_notes (reservation_code, category, message, care_request, created_by)
            SELECT reservation_code, %s, %s, %s, %s FROM lab_reservations WHERE reservation_code = %s
            RETURNING note_id
            """,
            (note.category, note.message, note.care_request, created_by, note.reservation_code),
        )
        row = cur.fetchone()
    if row is None:
        return JSONResponse({"detail": "not_found"}, status_code=404)
    return {"note_id": row["note_id"]}
