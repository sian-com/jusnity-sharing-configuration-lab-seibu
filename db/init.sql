-- 教材用の架空データです。実在の人物・団体・サービスとは関係ありません。
-- 氏名・住所・電話番号・メールアドレス・会員番号・配慮の内容はすべて創作です。

CREATE TABLE lab_rides (
    ride_date   date PRIMARY KEY,
    seats_total integer NOT NULL CHECK (seats_total > 0)
);

CREATE TABLE lab_reservations (
    reservation_code text PRIMARY KEY,
    ride_date        date NOT NULL REFERENCES lab_rides (ride_date),
    seats            integer NOT NULL CHECK (seats > 0),
    guest_name       text NOT NULL,
    guest_address    text NOT NULL,
    guest_phone      text NOT NULL,
    guest_email      text NOT NULL,
    member_no        text
);

CREATE TABLE lab_accounts (
    account_id       integer PRIMARY KEY,
    display_name     text NOT NULL,
    role             text NOT NULL CHECK (role IN ('staff', 'customer')),
    reservation_code text REFERENCES lab_reservations (reservation_code),
    api_token        text NOT NULL UNIQUE,
    is_active        boolean NOT NULL DEFAULT TRUE
);

-- スタッフ間の情報共有機能（予約完了後のお客さまからの連絡内容などを共有するメモ）
CREATE TABLE lab_share_notes (
    note_id          serial PRIMARY KEY,
    reservation_code text NOT NULL REFERENCES lab_reservations (reservation_code),
    category         text NOT NULL CHECK (category IN ('contact', 'care', 'other')),
    message          text NOT NULL,
    care_request     text,
    created_by       integer REFERENCES lab_accounts (account_id),
    created_at       timestamptz NOT NULL DEFAULT now()
);

-- 認証が必要なパスへのアクセス記録（main ではアプリが書き込んでいない）
CREATE TABLE lab_access_audit (
    audit_id         bigserial PRIMARY KEY,
    occurred_at      timestamptz NOT NULL DEFAULT now(),
    actor_account_id integer,
    method           text NOT NULL,
    path             text NOT NULL,
    decision         text NOT NULL,
    status_code      integer NOT NULL
);

INSERT INTO lab_rides (ride_date, seats_total) VALUES
    ('2026-04-04', 40),
    ('2026-04-11', 40),
    ('2026-04-18', 40);

INSERT INTO lab_reservations (reservation_code, ride_date, seats, guest_name, guest_address, guest_phone, guest_email, member_no) VALUES
    ('R-0001', '2026-04-04', 2, '山田 太郎', '東京都サンプル区サンプル町1-1-1', '090-0000-0011', 'taro.yamada@example.invalid', 'DM-7000-0011'),
    ('R-0002', '2026-04-04', 2, '佐藤 花子', '東京都サンプル区みほん町2-2-2', '090-0000-0012', 'hanako.sato@example.invalid', 'DM-7000-0012'),
    ('R-0003', '2026-04-11', 4, '鈴木 一郎', '東京都サンプル区ためし町3-3-3', '090-0000-0013', 'ichiro.suzuki@example.invalid', NULL),
    ('R-0004', '2026-04-11', 1, '高橋 美咲', '東京都サンプル区れんしゅう町4-4-4', '090-0000-0014', 'misaki.takahashi@example.invalid', 'DM-7000-0014'),
    ('R-0005', '2026-04-18', 3, '田中 健太', '東京都サンプル区きょうざい町5-5-5', '090-0000-0015', 'kenta.tanaka@example.invalid', 'DM-7000-0015');

INSERT INTO lab_accounts (account_id, display_name, role, reservation_code, api_token, is_active) VALUES
    (1, 'デモ係員A', 'staff', NULL, 'demo-staff-token-alpha', TRUE),
    (2, 'デモ係員B', 'staff', NULL, 'demo-staff-token-bravo', TRUE),
    (3, 'デモ利用者（R-0001）', 'customer', 'R-0001', 'demo-guest-token-r0001', TRUE),
    (4, '異動済みのデモ係員', 'staff', NULL, 'demo-staff-token-retired', FALSE);

INSERT INTO lab_share_notes (reservation_code, category, message, care_request, created_by) VALUES
    ('R-0001', 'care', '電話で連絡あり。同行者の食事について相談したいとのこと（教材用の架空メモ）', 'そばアレルギーあり（架空）', 1),
    ('R-0002', 'care', 'メールで連絡あり。乗車口での案内を希望（教材用の架空メモ）', '車いすを利用（架空）', 1),
    ('R-0003', 'contact', '人数の変更について問い合わせあり。折り返し済み（教材用の架空メモ）', NULL, 2),
    ('R-0004', 'care', '記念日の利用。デザートの文字入れを希望（教材用の架空メモ）', '甲殻類を避けたい（架空）', 2),
    ('R-0005', 'contact', '到着が遅れる可能性ありとの連絡（教材用の架空メモ）', NULL, 1),
    ('R-0001', 'other', '当日の座席の位置について要望あり（教材用の架空メモ）', NULL, 2);

-- アプリの接続ロール（スーパーユーザーではない）
CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass' NOSUPERUSER NOCREATEDB NOCREATEROLE;
GRANT CONNECT ON DATABASE lab_reserve TO lab_app;
GRANT USAGE ON SCHEMA public TO lab_app;
GRANT SELECT ON lab_rides, lab_reservations, lab_accounts, lab_share_notes TO lab_app;
GRANT INSERT ON lab_share_notes TO lab_app;
-- 監査の行は、アプリが決めてよい5列だけを書ける（audit_id・occurred_at は DB が付ける。日付の遡りや番号の偽造をさせない）。
-- SELECT・UPDATE・DELETE は与えない
GRANT INSERT (actor_account_id, method, path, decision, status_code) ON lab_access_audit TO lab_app;
GRANT USAGE ON SEQUENCE lab_share_notes_note_id_seq, lab_access_audit_audit_id_seq TO lab_app;
