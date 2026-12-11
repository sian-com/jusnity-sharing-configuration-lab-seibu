"""教材用の予約サイト（架空の「デモ食堂列車」）。

solution ブランチ＝4層を直した構成。実在のサービス・システムの実装を写したものではありません。
"""
import html
import json
import logging
import os
from datetime import date, datetime

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field
from starlette.concurrency import run_in_threadpool

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-share-config-lab"
VARIANT = "hardened-solution"

logger = logging.getLogger("lab.audit")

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
# 層1（認可）：既定で拒否。公開してよいパスだけを明示し、それ以外はすべて認証の内側に入れる。
# あとから新しいパスを足しても、ここへ書き足さない限りスタッフ認証が必須になる。
PUBLIC_EXACT_PATHS = frozenset({"/", "/ready", "/admin/share"})  # /admin/share は画面の殻だけ（データなし）
PUBLIC_PREFIXES = ("/api/public/",)
CUSTOMER_PREFIXES = ("/api/customer/",)


def is_normalized(path: str) -> bool:
    # 二重スラッシュや「.」「..」の区切りを含むパスは、どの許可リストにも当てはめない（多層防御）。
    # 例：/api/public/../staff/... を「公開」と判定しない。%2e%2e はここへ来る前に「..」へ戻っている
    return "//" not in path and not any(seg in (".", "..") for seg in path.split("/"))


def required_role(path: str) -> str | None:
    if not is_normalized(path):
        return "staff"
    if path in PUBLIC_EXACT_PATHS or path.startswith(PUBLIC_PREFIXES):
        return None
    if path.startswith(CUSTOMER_PREFIXES):
        return "customer"
    return "staff"


# 層4（記録）：認証が必要なパスへのアクセスを、許可も拒否もすべて残す。
# トークン・個人情報・メモの本文・クエリ文字列は残さない（パスと判定だけ）。
def write_audit(actor_account_id, method: str, path: str, decision: str, status_code: int) -> None:
    with get_conn() as conn:
        conn.execute(
            "INSERT INTO lab_access_audit (actor_account_id, method, path, decision, status_code)"
            " VALUES (%s, %s, %s, %s, %s)",
            (actor_account_id, method[:10], path[:200], decision, status_code),
        )


async def record(actor_account_id, method: str, path: str, decision: str, status_code: int) -> None:
    # DB への同期処理はスレッドで実行し、イベントループを止めない。
    # 記録に失敗しても、すでに決まった応答（拒否・確定した登録）は変えずに返し、失敗したことだけを標準エラーへ残す
    # （例外の文面には値が入り得るので、型名だけを出す）。
    try:
        await run_in_threadpool(write_audit, actor_account_id, method, path, decision, status_code)
    except psycopg.Error as e:
        logger.error("audit write failed: %s %s %s (%s)", method[:10], path[:200], status_code, type(e).__name__)


@app.middleware("http")
async def access_guard(request: Request, call_next):
    path = request.url.path
    role = required_role(path)
    if role is None:
        return await call_next(request)
    acct = await run_in_threadpool(lookup_account, request)
    if acct is None:
        await record(None, request.method, path, "denied_unauthenticated", 401)
        return JSONResponse({"detail": "authentication_required"}, status_code=401)
    if acct["role"] != role:
        await record(acct["account_id"], request.method, path, "denied_forbidden", 403)
        return JSONResponse({"detail": "forbidden"}, status_code=403)
    request.state.account = acct
    try:
        response = await call_next(request)
    except Exception:
        # 処理中の例外（応答は 500 になる）も、許可した要求の結果として残してから投げ直す
        await record(acct["account_id"], request.method, path, "error", 500)
        raise
    decision = "allowed" if response.status_code < 400 else "failed"
    await record(acct["account_id"], request.method, path, decision, response.status_code)
    return response
# --- access guard (end) ---


@app.get("/ready")
def ready():
    # 未認証で見える入口なので、DB へつながることだけを確かめ、件数などの中身は返さない
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT 1")
        cur.fetchone()
    return {"status": "ok", "service": SERVICE_ID, "variant": VARIANT}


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
# API の URL は開発者ツールで誰でも分かる前提で、API 側で認証・認可を確かめる（URL を隠すことに頼らない）。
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
  for (const note of data.items || []) {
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
    # 許可リストに無いので、ここへ何も書き足さなくても既定で係員の認証が必須になる（層1）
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
# 層2（応答データ）：共有に要る項目だけを平文で返す。連絡先（氏名・住所・電話・メール・会員番号）は
# 結合しない。必要なときはスタッフ認証の内側の予約台帳 /api/admin/reservations を見る。
# 符号化（Base64 など）は守りにならないので使わない。
SHARE_NOTE_FIELDS = ("note_id", "reservation_code", "ride_date", "category", "message", "care_request")
SHARE_NOTE_SQL = """
    SELECT n.note_id, n.reservation_code, r.ride_date, n.category, n.message, n.care_request
    FROM lab_share_notes n JOIN lab_reservations r ON r.reservation_code = n.reservation_code
"""


def note_view(row) -> dict:
    return {k: to_jsonable(row[k]) for k in SHARE_NOTE_FIELDS}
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
