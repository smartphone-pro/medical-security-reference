-- 監査ログ（追記のみ・ハッシュチェーンによる改ざん検知）
--
-- 設計上の対応方針
--   - 証跡の改ざん等を防止する措置（企画管理編 5章 遵守事項②、システム運用編 17章 遵守事項②）
--   - 誰が・いつ・どの患者の情報に・どの経路で（通常／緊急時）アクセスしたかを特定できる記録
--     （システム運用編 17章 遵守事項①）
--   - 記録内容に診療情報そのもの（本文・氏名など）は含めない。ID と操作種別のみ
--
-- 仕組み
--   1. 書き込みは private.log_event() からのみ（SECURITY DEFINER。直接 INSERT 権限は誰にも与えない）
--   2. UPDATE / DELETE / TRUNCATE はトリガーで拒否
--   3. 各行は「直前行のハッシュ + 自分の正規化内容」の SHA-256 を持つ。1行でも書き換えると以降が不一致になる
--   4. 定期的にチェックポイント（最新 seq とハッシュ）を外部の追記不能ストレージへ書き出す（docs/audit-log.md）

create table audit.events (
  seq          bigint primary key,                   -- チェーン上の順序（トリガー内で採番）
  occurred_at  timestamptz not null default clock_timestamp(),
  actor_id     uuid,
  actor_aal    text check (actor_aal in ('aal1', 'aal2')),
  action       text not null check (action ~ '^[a-z_]+\.[a-z_]+$'),
  access_path  text not null default 'normal' check (access_path in ('normal', 'break_glass', 'system', 'auth')),
  facility_id  uuid,
  patient_id   uuid,
  target_table text check (target_table ~ '^[a-z_]+$'),
  target_id    text check (length(target_id) <= 80),
  detail       jsonb not null default '{}'::jsonb
                 check (jsonb_typeof(detail) = 'object' and length(detail::text) <= 2000),
  canonical    text not null,
  prev_hash    bytea not null check (length(prev_hash) = 32),
  row_hash     bytea not null unique check (length(row_hash) = 32)
);
create index events_facility_time_idx on audit.events (facility_id, occurred_at desc);
create index events_patient_idx on audit.events (patient_id, occurred_at desc);
create index events_actor_idx on audit.events (actor_id, occurred_at desc);

create table audit.checkpoints (
  id          bigint generated always as identity primary key,
  seq         bigint not null references audit.events (seq),
  row_hash    bytea not null,
  created_at  timestamptz not null default clock_timestamp(),
  exported_to text  -- 例: r2://audit-anchors/2026/12/09/<seq>.json（追記不能バケット）
);

alter table audit.events enable row level security;
alter table audit.checkpoints enable row level security;
revoke all on audit.events, audit.checkpoints from public, anon, authenticated, service_role;

-- 正規化表現（ハッシュ入力）。jsonb の文字列表現はキー順が決定的なのでこれを使う
create function audit.canonicalize(
  p_seq bigint, p_occurred_at timestamptz, p_actor_id uuid, p_actor_aal text, p_action text,
  p_access_path text, p_facility_id uuid, p_patient_id uuid, p_target_table text,
  p_target_id text, p_detail jsonb
) returns text
language sql immutable set search_path = ''
as $$
  select jsonb_build_object(
    'seq', p_seq,
    'occurred_at', to_char(p_occurred_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'actor_id', p_actor_id,
    'actor_aal', p_actor_aal,
    'action', p_action,
    'access_path', p_access_path,
    'facility_id', p_facility_id,
    'patient_id', p_patient_id,
    'target_table', p_target_table,
    'target_id', p_target_id,
    'detail', p_detail
  )::text;
$$;

create function audit.chain_hash(p_prev bytea, p_canonical text) returns bytea
language sql immutable set search_path = ''
as $$ select extensions.digest(p_prev || convert_to(p_canonical, 'UTF8'), 'sha256'); $$;

create function audit.events_before_insert() returns trigger
language plpgsql set search_path = ''
as $$
declare
  v_last record;
begin
  -- 同時書き込みを直列化して、チェーンの分岐を防ぐ（トランザクション終了まで保持）
  perform pg_advisory_xact_lock(hashtext('audit.events.chain'));
  select e.seq, e.row_hash into v_last from audit.events e order by e.seq desc limit 1;

  new.seq := coalesce(v_last.seq, 0) + 1;
  new.occurred_at := clock_timestamp();
  new.prev_hash := coalesce(v_last.row_hash, decode(repeat('00', 32), 'hex'));
  new.canonical := audit.canonicalize(new.seq, new.occurred_at, new.actor_id, new.actor_aal, new.action,
                                      new.access_path, new.facility_id, new.patient_id, new.target_table,
                                      new.target_id, new.detail);
  new.row_hash := audit.chain_hash(new.prev_hash, new.canonical);
  return new;
end;
$$;

create function audit.reject_modification() returns trigger
language plpgsql set search_path = ''
as $$
begin
  raise exception 'audit log is append-only (% on %)', tg_op, tg_table_name
    using errcode = 'insufficient_privilege';
end;
$$;

create trigger events_before_insert before insert on audit.events
  for each row execute function audit.events_before_insert();
create trigger events_no_update before update or delete on audit.events
  for each row execute function audit.reject_modification();
create trigger events_no_truncate before truncate on audit.events
  for each statement execute function audit.reject_modification();
create trigger checkpoints_no_update before update or delete on audit.checkpoints
  for each row execute function audit.reject_modification();
create trigger checkpoints_no_truncate before truncate on audit.checkpoints
  for each statement execute function audit.reject_modification();

-- 現在の利用者 ID（auth.uid() と同じく JWT の sub クレーム）。
-- app_api には auth スキーマの権限を与えないため、クレームを直接読む
create function private.uid() returns uuid
language sql stable set search_path = ''
as $$
  select nullif(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub', '')::uuid;
$$;
revoke all on function private.uid() from public;
grant execute on function private.uid() to app_api, supabase_auth_admin;

-- 現在の利用者の認証レベル（JWT の aal クレーム）
create function private.current_aal() returns text
language sql stable set search_path = ''
as $$
  select case (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'aal')
           when 'aal2' then 'aal2' when 'aal1' then 'aal1' else null end;
$$;

revoke all on function private.current_aal() from public;
grant execute on function private.current_aal() to app_api;

-- 唯一の書き込み口
create function private.log_event(
  p_action text,
  p_facility_id uuid default null,
  p_patient_id uuid default null,
  p_target_table text default null,
  p_target_id text default null,
  p_detail jsonb default '{}'::jsonb,
  p_access_path text default 'normal',
  p_actor_id uuid default null
) returns bigint
language plpgsql security definer set search_path = ''
as $$
declare
  v_seq bigint;
begin
  insert into audit.events (actor_id, actor_aal, action, access_path, facility_id, patient_id,
                            target_table, target_id, detail, canonical, prev_hash, row_hash, seq)
  values (coalesce(p_actor_id, private.uid()), private.current_aal(), p_action, p_access_path,
          p_facility_id, p_patient_id, p_target_table, p_target_id, coalesce(p_detail, '{}'::jsonb),
          '', decode(repeat('00', 32), 'hex'), decode(repeat('00', 32), 'hex'), 0)
  returning seq into v_seq;
  return v_seq;
end;
$$;
revoke all on function private.log_event from public;
grant execute on function private.log_event to app_api;

-- チェーン検証: 列の値から正規化表現とハッシュを再計算し、保存値と突き合わせる
create function audit.verify_chain(p_from_seq bigint default 1, p_to_seq bigint default null)
returns table (ok boolean, checked bigint, first_bad_seq bigint, problem text)
language plpgsql stable security definer set search_path = ''
as $$
declare
  r record;
  v_prev bytea;
  v_expected_seq bigint := p_from_seq;
  v_canonical text;
  v_count bigint := 0;
begin
  if p_from_seq = 1 then
    v_prev := decode(repeat('00', 32), 'hex');
  else
    select e.row_hash into v_prev from audit.events e where e.seq = p_from_seq - 1;
    if v_prev is null then
      return query select false, 0::bigint, p_from_seq - 1, 'missing_anchor_row'::text; return;
    end if;
  end if;

  for r in
    select * from audit.events e
    where e.seq >= p_from_seq and (p_to_seq is null or e.seq <= p_to_seq)
    order by e.seq
  loop
    if r.seq <> v_expected_seq then
      return query select false, v_count, v_expected_seq, 'missing_row'::text; return;
    end if;
    if r.prev_hash <> v_prev then
      return query select false, v_count, r.seq, 'prev_hash_mismatch'::text; return;
    end if;
    v_canonical := audit.canonicalize(r.seq, r.occurred_at, r.actor_id, r.actor_aal, r.action,
                                      r.access_path, r.facility_id, r.patient_id, r.target_table,
                                      r.target_id, r.detail);
    if v_canonical <> r.canonical then
      return query select false, v_count, r.seq, 'content_mismatch'::text; return;
    end if;
    if audit.chain_hash(r.prev_hash, r.canonical) <> r.row_hash then
      return query select false, v_count, r.seq, 'hash_mismatch'::text; return;
    end if;
    v_prev := r.row_hash;
    v_expected_seq := v_expected_seq + 1;
    v_count := v_count + 1;
  end loop;

  return query select true, v_count, null::bigint, null::text;
end;
$$;
revoke all on function audit.verify_chain from public;

-- チェックポイント作成（定期ジョブから呼ぶ。外部への書き出しは scripts/audit/ 参照）
create function audit.create_checkpoint(p_exported_to text default null) returns audit.checkpoints
language plpgsql security definer set search_path = ''
as $$
declare
  v_cp audit.checkpoints;
begin
  insert into audit.checkpoints (seq, row_hash, exported_to)
  select e.seq, e.row_hash, p_exported_to from audit.events e order by e.seq desc limit 1
  returning * into v_cp;
  return v_cp;
end;
$$;
revoke all on function audit.create_checkpoint from public;

-- 書き込み系の自動記録（値は記録せず、変更された列名だけを残す）
-- SECURITY INVOKER: 実行ロール（app_api / postgres）を current_user で判別するため
create function private.audit_row_change() returns trigger
language plpgsql set search_path = ''
as $$
declare
  v_row jsonb;
  v_old jsonb;
  v_changed text[];
  v_patient uuid;
  v_facility uuid;
  v_id text;
begin
  -- 鍵ローテーションによる再暗号化（内容は不変）は1行ずつ記録せず、要約イベントを別途残す
  if tg_op = 'UPDATE' and tg_table_name in ('patients', 'record_versions')
     and coalesce(current_setting('app.key_rotation', true), '') = 'on'
     and current_user = 'postgres' then
    return null;
  end if;

  v_row := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
  if tg_op = 'UPDATE' then
    v_old := to_jsonb(old);
    select array_agg(k order by k) into v_changed
    from jsonb_object_keys(v_row) k
    where v_row -> k is distinct from v_old -> k;
  end if;

  v_id := coalesce(v_row ->> 'id', v_row ->> 'record_id');
  v_facility := nullif(v_row ->> 'facility_id', '')::uuid;
  v_patient := case
    when tg_table_name = 'patients' then (v_row ->> 'id')::uuid
    else nullif(v_row ->> 'patient_id', '')::uuid
  end;
  if tg_table_name = 'record_versions' then
    select r.patient_id, r.facility_id into v_patient, v_facility
    from private.records r where r.id = (v_row ->> 'record_id')::uuid;
  end if;

  perform private.log_event(
    p_action := tg_table_name || '.' || lower(tg_op),
    p_facility_id := v_facility,
    p_patient_id := v_patient,
    p_target_table := tg_table_name,
    p_target_id := v_id,
    p_detail := case when v_changed is null then '{}'::jsonb
                     else jsonb_build_object('changed_columns', to_jsonb(v_changed)) end
                || case when tg_table_name = 'record_versions'
                        then jsonb_build_object('version', v_row -> 'version') else '{}'::jsonb end,
    p_access_path := case when private.uid() is null then 'system' else 'normal' end
  );
  return null;
end;
$$;

do $$
declare t text;
begin
  foreach t in array array['staff', 'role_assignments', 'patients', 'records', 'record_versions',
                           'consents', 'break_glass_sessions', 'data_keys']
  loop
    execute format(
      'create trigger %I after insert or update or delete on private.%I
         for each row execute function private.audit_row_change()', t || '_audit', t);
  end loop;
end $$;
