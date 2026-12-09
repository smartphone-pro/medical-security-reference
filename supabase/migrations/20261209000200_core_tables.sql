-- 中核テーブル（すべて private スキーマ。API からは直接参照できない）
--
-- 設計上の対応方針（docs/mapping.md 参照）
--   - 利用者は人事情報（職員番号）と突合できる形で登録する
--   - 権限は「事業所 × 役割」で付与し、申請者・承認者・期限を記録する
--   - 診療記録は版管理し、確定後の更新は履歴として残す（更新順序が識別できる）

-- API 関数の所有者ロール。RLS をバイパスしない（postgres ロールは BYPASSRLS のため使わない）
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'app_api') then
    create role app_api nologin nobypassrls noinherit;
  end if;
end $$;
grant app_api to postgres with set true;  -- 関数の所有者を app_api に変更するために必要
grant usage on schema private, audit, api to app_api;
grant usage on schema extensions to app_api;

create type private.app_role as enum ('doctor', 'nurse', 'clerk', 'admin', 'auditor');
create type private.consent_purpose as enum (
  'treatment',               -- 診療
  'external_ai_processing',  -- 外部の生成AIサービスでの処理
  'third_party_provision',   -- 第三者提供
  'research'                 -- 研究利用
);
create type private.record_kind as enum ('progress_note', 'nursing_note', 'ai_summary_draft');
create type private.record_status as enum ('draft', 'final');

create table private.facilities (
  id         uuid primary key default gen_random_uuid(),
  code       text not null unique check (code ~ '^[A-Z0-9-]{3,20}$'),
  name       text not null check (length(name) between 1 and 100),
  created_at timestamptz not null default now()
);

create table private.staff (
  id             uuid primary key references auth.users (id) on delete restrict,
  employee_no    text not null unique check (employee_no ~ '^[A-Z0-9-]{3,20}$'),  -- 人事名簿との突合キー
  display_name   text not null check (length(display_name) between 1 and 60),
  profession     text not null check (profession in ('physician', 'nurse', 'clerical', 'it', 'auditor')),
  active         boolean not null default true,
  deactivated_at timestamptz,
  created_at     timestamptz not null default now(),
  check (active or deactivated_at is not null)
);

create table private.role_assignments (
  id            uuid primary key default gen_random_uuid(),
  staff_id      uuid not null references private.staff (id),
  facility_id   uuid not null references private.facilities (id),
  role          private.app_role not null,
  requested_by  uuid not null references private.staff (id),  -- 所属部署からの申請者
  approved_by   uuid not null references private.staff (id),  -- 付与を承認した管理者
  granted_at    timestamptz not null default now(),
  valid_until   timestamptz,                                  -- 期限付き付与（委託先・臨時職員など）
  revoked_at    timestamptz,
  revoked_by    uuid references private.staff (id),
  revoke_reason text,
  check (approved_by <> staff_id),                            -- 自己承認の禁止
  check (valid_until is null or valid_until > granted_at),
  check ((revoked_at is null) = (revoked_by is null)),
  check (revoked_at is null or length(coalesce(revoke_reason, '')) >= 2)
);
create unique index role_assignments_active_uq
  on private.role_assignments (staff_id, facility_id, role) where revoked_at is null;

-- 暗号鍵の版管理（鍵そのものは Supabase Vault に保存。ここには参照のみ）
create table private.data_keys (
  version         int primary key,
  vault_secret_id uuid not null unique,
  status          text not null check (status in ('active', 'retired')),
  created_at      timestamptz not null default now(),
  retired_at      timestamptz
);
create unique index data_keys_one_active on private.data_keys ((true)) where status = 'active';

create table private.patients (
  id          uuid primary key default gen_random_uuid(),
  facility_id uuid not null references private.facilities (id),
  mrn         text not null check (mrn ~ '^[A-Z0-9-]{4,20}$'),  -- 院内患者ID（ダミー）
  -- 直接識別子は列レベルで暗号化する
  name_enc      bytea not null,
  name_kana_enc bytea,
  address_enc   bytea,
  phone_enc     bytea,
  key_version   int not null references private.data_keys (version),
  birth_date  date not null check (birth_date between date '1900-01-01' and current_date),
  sex         text not null check (sex in ('M', 'F', 'O', 'U')),
  created_by  uuid references private.staff (id),
  created_at  timestamptz not null default now(),
  unique (facility_id, mrn),
  unique (id, facility_id)
);

create table private.records (
  id              uuid primary key default gen_random_uuid(),
  patient_id      uuid not null,
  facility_id     uuid not null,
  kind            private.record_kind not null,
  status          private.record_status not null default 'draft',
  current_version int not null default 1 check (current_version >= 1),
  created_by      uuid not null references private.staff (id),
  created_at      timestamptz not null default now(),
  finalized_by    uuid references private.staff (id),
  finalized_at    timestamptz,
  -- 患者と事業所の組み合わせを複合外部キーで固定（他事業所の患者に記録を紐付けられない）
  foreign key (patient_id, facility_id) references private.patients (id, facility_id),
  check ((status = 'final') = (finalized_by is not null and finalized_at is not null))
);
create index records_patient_idx on private.records (patient_id);

create table private.record_versions (
  record_id      uuid not null references private.records (id),
  version        int not null check (version >= 1),
  body_enc       bytea not null,
  key_version    int not null references private.data_keys (version),
  source         text not null default 'human' check (source in ('human', 'ai')),
  entered_by     uuid not null references private.staff (id),
  on_behalf_of   uuid references private.staff (id),  -- 代行入力の依頼者
  entered_at     timestamptz not null default clock_timestamp(),
  change_reason  text,
  ai_request_id  uuid,
  primary key (record_id, version),
  check (on_behalf_of is null or on_behalf_of <> entered_by),
  check (version = 1 or length(coalesce(change_reason, '')) >= 2),
  check ((source = 'ai') = (ai_request_id is not null))
);

create table private.consents (
  id           uuid primary key default gen_random_uuid(),
  patient_id   uuid not null,
  facility_id  uuid not null,
  purpose      private.consent_purpose not null,
  granted      boolean not null,
  obtained_by  uuid not null references private.staff (id),
  obtained_at  timestamptz not null default now(),
  method       text not null check (method in ('written', 'electronic', 'verbal_recorded')),
  note         text check (length(note) <= 500),
  superseded_at timestamptz,
  foreign key (patient_id, facility_id) references private.patients (id, facility_id)
);
create unique index consents_current_uq
  on private.consents (patient_id, purpose) where superseded_at is null;

create table private.break_glass_sessions (
  id            uuid primary key default gen_random_uuid(),
  staff_id      uuid not null references private.staff (id),
  patient_id    uuid not null references private.patients (id),
  facility_id   uuid not null references private.facilities (id),  -- 患者の所属事業所
  reason        text not null check (length(reason) >= 20 and length(reason) <= 500),
  started_at    timestamptz not null default now(),
  expires_at    timestamptz not null,
  ended_at      timestamptz,
  reviewed_by   uuid references private.staff (id),
  reviewed_at   timestamptz,
  review_result text check (review_result in ('justified', 'unjustified')),
  review_comment text,
  check (expires_at > started_at and expires_at <= started_at + interval '60 minutes'),
  check (reviewed_by is null or reviewed_by <> staff_id),
  check ((reviewed_by is null) = (review_result is null))
);
create index break_glass_active_idx on private.break_glass_sessions (staff_id, patient_id, expires_at);

-- 外部AI送信の記録。本文・プロンプト・出力は保存できない（列が存在しない）
create table private.ai_requests (
  id              uuid primary key default gen_random_uuid(),
  requested_by    uuid not null references private.staff (id),
  facility_id     uuid not null references private.facilities (id),
  patient_id      uuid not null references private.patients (id),
  record_id       uuid references private.records (id),
  purpose         text not null check (purpose in ('summarize_note')),
  provider        text not null check (provider ~ '^[a-z0-9_-]{2,40}$'),
  model           text not null check (model ~ '^[A-Za-z0-9._-]{2,80}$'),
  region          text not null check (region ~ '^[a-z0-9-]{2,40}$'),
  input_sha256    text not null check (input_sha256 ~ '^[0-9a-f]{64}$'),
  input_chars     int not null check (input_chars >= 0),
  output_chars    int check (output_chars >= 0),
  masked_counts   jsonb not null default '{}'::jsonb,
  status          text not null check (status in ('sent', 'succeeded', 'blocked', 'failed', 'rejected_output')),
  block_reason    text check (block_reason ~ '^[a-z_]{2,60}$'),
  latency_ms      int check (latency_ms >= 0),
  created_at      timestamptz not null default now()
);

-- masked_counts には「種別: 件数」だけを許す（内容が紛れ込まないよう型で縛る）
create function private.is_valid_masked_counts(p jsonb) returns boolean
language sql immutable set search_path = ''
as $$
  select jsonb_typeof(p) = 'object'
     and not exists (
       select 1 from jsonb_each(p) e
       where e.key !~ '^[a-z_]{2,30}$'
          or jsonb_typeof(e.value) <> 'number'
          or (e.value)::text !~ '^[0-9]{1,6}$'
     );
$$;
revoke all on function private.is_valid_masked_counts(jsonb) from public;
grant execute on function private.is_valid_masked_counts(jsonb) to app_api;
alter table private.ai_requests
  add constraint ai_requests_masked_counts_shape check (private.is_valid_masked_counts(masked_counts));

-- ログイン試行（ロックアウト判定用）。パスワードそのものは扱わない
create table private.auth_attempts (
  id         bigint generated always as identity primary key,
  user_id    uuid not null,
  factor     text not null check (factor in ('password', 'mfa')),
  valid      boolean not null,
  at         timestamptz not null default clock_timestamp()
);
create index auth_attempts_user_idx on private.auth_attempts (user_id, factor, at desc);

-- API サーバー（Worker）の鍵の照合用。鍵そのものは保存せず SHA-256 だけを持つ（1行のみ）
create table private.worker_credentials (
  id          smallint primary key default 1 check (id = 1),
  key_sha256  text not null check (key_sha256 ~ '^[0-9a-f]{64}$'),
  rotated_at  timestamptz not null default now()
);

-- すべての private テーブルで RLS を有効化（ポリシーは app_api 向けのみ定義する）
do $$
declare t record;
begin
  for t in select tablename from pg_tables where schemaname = 'private' loop
    execute format('alter table private.%I enable row level security', t.tablename);
    execute format('revoke all on private.%I from public, anon, authenticated', t.tablename);
  end loop;
end $$;
