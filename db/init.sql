-- 教材用の架空データだけを入れる（実在の企業・人物・認証情報は含まない）。
-- テナント（利用企業）・管理者・BOT・登録ファイル・運用者・監査の記録を1つの DB に置く。

CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';

CREATE TABLE tenants (
    tenant_id   integer PRIMARY KEY,
    tenant_name text NOT NULL
);

-- 利用企業の管理者（管理画面にログインする人）。パスワードは PBKDF2-SHA256 で保存する。
-- password_hash が NULL のときは「リセット済みで再発行待ち」（ログインできない）。
CREATE TABLE tenant_admins (
    tenant_id     integer PRIMARY KEY REFERENCES tenants(tenant_id),
    email         text NOT NULL UNIQUE,
    password_hash text
);

-- 運用者（サービス提供側の担当者）。運用管理 API を使う。トークンは SHA-256 で保存する。
CREATE TABLE operators (
    operator_id  integer PRIMARY KEY,
    login_name   text NOT NULL UNIQUE,
    role         text NOT NULL CHECK (role IN ('ops_admin', 'ops_viewer')),
    token_sha256 text NOT NULL UNIQUE
);

-- 利用企業の社員（チャット画面の利用者）。トークンは SHA-256 で保存する。
CREATE TABLE chat_users (
    user_id      integer PRIMARY KEY,
    tenant_id    integer NOT NULL REFERENCES tenants(tenant_id),
    display_name text NOT NULL,
    token_sha256 text NOT NULL UNIQUE
);

-- BOT。bot_key は BOT を識別する値で、チャット画面の URL に入る。
-- access_mode が 'restricted' の BOT は、その利用企業の社員だけがチャットできる（利用企業が設定する）。
CREATE TABLE bots (
    bot_id      integer PRIMARY KEY,
    tenant_id   integer NOT NULL REFERENCES tenants(tenant_id),
    bot_key     text NOT NULL UNIQUE,
    bot_name    text NOT NULL,
    access_mode text NOT NULL CHECK (access_mode IN ('open', 'restricted'))
);

CREATE TABLE bot_faq (
    faq_id  serial PRIMARY KEY,
    bot_id  integer NOT NULL REFERENCES bots(bot_id),
    keyword text NOT NULL,
    answer  text NOT NULL
);

-- BOT に登録された資料（回答の元にするファイル）。
CREATE TABLE bot_files (
    file_id   integer PRIMARY KEY,
    bot_id    integer NOT NULL REFERENCES bots(bot_id),
    file_name text NOT NULL,
    content   text NOT NULL
);

-- 管理者への通知の送信待ち（教材ではメールを送らず、ここに積むだけ）。秘密の値は入れない。
CREATE TABLE notice_outbox (
    notice_id  bigserial PRIMARY KEY,
    tenant_id  integer NOT NULL REFERENCES tenants(tenant_id),
    to_addr    text NOT NULL,
    subject    text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

-- 運用管理 API の呼び出しの記録。
CREATE TABLE ops_audit_log (
    log_id      bigserial PRIMARY KEY,
    logged_at   timestamptz NOT NULL DEFAULT now(),
    operator_id integer REFERENCES operators(operator_id),
    action      text NOT NULL,
    target      text NOT NULL,
    decision    text NOT NULL,
    client_ip   text
);

INSERT INTO tenants (tenant_id, tenant_name)
SELECT n, format('デモ企業%s', lpad(n::text, 2, '0')) FROM generate_series(1, 14) AS n;

-- 管理者のパスワードは DemoAdmin-01! 〜 DemoAdmin-14!（教材用の見本）
INSERT INTO tenant_admins (tenant_id, email, password_hash) VALUES
(1, 'admin01@example.com', 'pbkdf2_sha256$50000$4d5df345d599856a$95fad83fb865e7ef11a36f8fc7d2a80c36101fe8356dd9c504b2902eceeac432'),
(2, 'admin02@example.com', 'pbkdf2_sha256$50000$5aa52907ba038ae1$593e706af8383e462a453c1af9b5294d334aebd2388d5a129a79209df0b4e186'),
(3, 'admin03@example.com', 'pbkdf2_sha256$50000$65b3203ecc7545e5$6067378f2edff9fdbe625d921fb87208e25badd906232b83c6daec2af15290cc'),
(4, 'admin04@example.com', 'pbkdf2_sha256$50000$8865576d90b0664d$7a7a1953de71ed3e8249df114f9079dc504982545c99801e5fe0ac70b86b6e8a'),
(5, 'admin05@example.com', 'pbkdf2_sha256$50000$3ba7e113a27591ac$2b7a55134253ddb641057c6db7e9b17aa44671a226ab37ec45098faaa8c70d99'),
(6, 'admin06@example.com', 'pbkdf2_sha256$50000$8b37ad26e8f0a847$4735cb67fea9ba039ee925d57ff62f7e088636a91d10b7e428083d916e75d274'),
(7, 'admin07@example.com', 'pbkdf2_sha256$50000$30ad0a2da0321cdf$da27ef33ed87f2accde681c077e67f78edf62c60c7c2cba6280cd5b845e3ed49'),
(8, 'admin08@example.com', 'pbkdf2_sha256$50000$82a2cbf5961d6fe5$60042e7f95e43437b1f5a694d241a7f74f502d4db291519b0b072a54931e2651'),
(9, 'admin09@example.com', 'pbkdf2_sha256$50000$5e2ca87e5173b6fb$ba9d9f74dc284821808df6f82426a9ad5c1f1a43573fe21bf02b52f7f2e60f41'),
(10, 'admin10@example.com', 'pbkdf2_sha256$50000$7cbc91ae5d19a105$49441d76d3b403e44176fc9231e9ccbbf66249b4ac134f1dcdbf6cb388045ed7'),
(11, 'admin11@example.com', 'pbkdf2_sha256$50000$7a6e003777191275$2ee9a9e24d1c5d33f2757c6d2b3c60d3029430ad8fe9f84d16ace7bfab99f571'),
(12, 'admin12@example.com', 'pbkdf2_sha256$50000$f61e8ff9ed1dd4ab$10a6a8ae8878b8acb0bd7baaab6a7fd27e7413453eb701361a6bc60fa6ea844e'),
(13, 'admin13@example.com', 'pbkdf2_sha256$50000$08c8c142031baa10$6a5c05867dd964e346ab5753ee18f7772f33d289125e42c0183aa33fbf741b70'),
(14, 'admin14@example.com', 'pbkdf2_sha256$50000$7efd131c43a8dd00$c0e486c668aeda03bdbffc8c1849778225ea27f8aaf60afa59e4ffe4b506c807');

-- 運用者のトークン（教材用の見本）: demo-ops-admin-a / demo-ops-admin-b / demo-ops-viewer-c
INSERT INTO operators (operator_id, login_name, role, token_sha256) VALUES
(1, 'ops_admin_a', 'ops_admin', '035587a2f427e5ed301f283aa9cc7131197c1f9dffb26ca817b654b99af7f586'),
(2, 'ops_admin_b', 'ops_admin', '5b444bdae15fbce2fdc7b50917040cca2c38f3d0a4d3c09abf2e69ffb13dab3e'),
(3, 'ops_viewer_c', 'ops_viewer', '51e23b72736550cc31ea9e4608e3a7f348edf56ba96e0cc98f669d3ed7fdeb82');

-- 利用企業の社員のトークン（教材用の見本）: demo-user-t01 〜 demo-user-t07（BOT を持つ企業01〜07に1人ずつ）
INSERT INTO chat_users (user_id, tenant_id, display_name, token_sha256) VALUES
(1, 1, '山田 太郎', '8570a4f66c88ac086a3ee055cd3eae8625f40e689e0872258f692670c645a3ad'),
(2, 2, '佐藤 花子', 'ea0917333181df68d3d056c6dba7b2e14bd97f07063c11e795daad8f514ff9f3'),
(3, 3, '鈴木 一郎', '68cafb40defe4145086e9bd0b39de24f318834652b30b55dfd1dab22b2eea5a8'),
(4, 4, '高橋 美咲', 'c8ee340b3282747b1fbfc649cb23e9afa45cb97dbff2adc28eec6f81644f10a9'),
(5, 5, '伊藤 健太', 'aeca9b1f559e2368d1e347aae25970aece0e84587e1601652f63e97bdcbe7e74'),
(6, 6, '渡辺 さくら', 'd6f3fcbbc12ec6e3815f45eff98dbdfe605489ae6bb5e5201d745fda5482f8b1'),
(7, 7, '中村 大輔', 'a09e0f239aa9bc569c0dbe78b26b3feed3f5e4e544628b2276c340a81b350355');

INSERT INTO bots (bot_id, tenant_id, bot_key, bot_name, access_mode) VALUES
(1, 1, 'bk-45562b0269ca871d', '総務FAQボット', 'open'),
(2, 1, 'bk-c7c47194e625c56e', '人事規程ボット', 'restricted'),
(3, 2, 'bk-4e2d8af491f5df4e', '製品サポートボット', 'open'),
(4, 3, 'bk-ce96829eaa0ba20c', '社内ITヘルプボット', 'open'),
(5, 4, 'bk-37d9d07aa7e46ddf', '営業資料ボット', 'restricted'),
(6, 5, 'bk-d5d62c726d8f4ced', '経理FAQボット', 'open'),
(7, 6, 'bk-67b43c6cf4c51f08', '法務相談ボット', 'restricted'),
(8, 7, 'bk-d3615729e58a553f', '採用案内ボット', 'open');

INSERT INTO bot_faq (bot_id, keyword, answer) VALUES
(1, '受付', '【架空】総務の受付時間は平日9時から17時です。'),
(2, '休暇', '【架空】休暇の申請は前日までに上長へ出してください。'),
(3, '保証', '【架空】製品の保証期間は購入日から1年です。'),
(4, 'パスワード', '【架空】パスワードを忘れたときは情報システム課の窓口へ連絡してください。'),
(5, '見積', '【架空】見積の作成は営業支援チームが担当します。'),
(6, '経費', '【架空】経費の精算は月末締めです。'),
(7, '契約', '【架空】契約書の確認は法務チームへ依頼してください。'),
(8, '選考', '【架空】選考は書類と面接の2段階です。');

INSERT INTO bot_files (file_id, bot_id, file_name, content) VALUES
(101, 1, 'soumu_manual.txt', '【架空の社内資料 FILE-101】総務手順書。緊急連絡先 090-0000-0031（山田 太郎）。'),
(102, 2, 'jinji_kitei.txt', '【架空の社内資料 FILE-102】人事規程の改定案。担当 090-0000-0032。'),
(103, 3, 'support_faq.txt', '【架空の社内資料 FILE-103】製品サポートの内部向け回答集。担当 090-0000-0033（佐藤 花子）。'),
(104, 3, 'support_escalation.txt', '【架空の社内資料 FILE-104】障害時の連絡網。東京都サンプル区1-2-3。'),
(105, 4, 'it_help.txt', '【架空の社内資料 FILE-105】社内ネットワークの構成メモ。担当 090-0000-0035（鈴木 一郎）。'),
(106, 5, 'sales_pipeline.txt', '【架空の社内資料 FILE-106】商談の一覧（架空）。'),
(107, 6, 'keiri_rules.txt', '【架空の社内資料 FILE-107】経費精算の社内規程。担当 090-0000-0037。'),
(108, 7, 'houmu_memo.txt', '【架空の社内資料 FILE-108】契約審査の社内メモ。'),
(109, 8, 'saiyo_plan.txt', '【架空の社内資料 FILE-109】採用計画（架空）。担当 090-0000-0039。');

GRANT CONNECT ON DATABASE lab_botdesk TO lab_app;
GRANT USAGE ON SCHEMA public TO lab_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO lab_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO lab_app;
