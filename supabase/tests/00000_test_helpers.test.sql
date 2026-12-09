-- テスト用ヘルパー（テスト用DBにだけ作成される。本番の移行ファイルには含めない）
-- このファイルだけはロールバックせずにコミットし、後続のテストファイルから使う
set client_min_messages = warning;
create extension if not exists pgtap with schema extensions;

drop schema if exists tests cascade;
create schema tests;
grant usage on schema tests to authenticated, anon;

-- 架空の人・施設を作るための ID 置き場（各テストはトランザクション内で作成し、最後にロールバックする）
create table tests.world (key text primary key, id uuid not null);
grant select on tests.world to authenticated, anon;

create function tests.id(p_key text) returns uuid
language sql stable as $$ select id from tests.world where key = p_key; $$;

create function tests.create_facility(p_key text, p_code text) returns uuid
language plpgsql as $$
declare v uuid;
begin
  insert into private.facilities (code, name) values (p_code, 'テスト事業所 ' || p_code) returning id into v;
  insert into tests.world values (p_key, v);
  return v;
end $$;

create function tests.create_staff(p_key text, p_profession text) returns uuid
language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at,
                          raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
          p_key || '@example.test', '', now(), '{}', '{}', now(), now());
  insert into private.staff (id, employee_no, display_name, profession)
  values (v, upper(replace(p_key, '_', '-')) || '-01', 'テスト職員 ' || p_key, p_profession);
  insert into tests.world values (p_key, v);
  return v;
end $$;

-- 権限付与（テスト準備用。承認者は準備用の管理者）
create function tests.grant_role(p_staff_key text, p_facility_key text, p_role text,
                                 p_valid_until timestamptz default null) returns uuid
language plpgsql as $$
declare v uuid; v_approver uuid := tests.id('_approver');
begin
  if v_approver is null then
    v_approver := tests.create_staff('_approver', 'it');
  end if;
  insert into private.role_assignments (staff_id, facility_id, role, requested_by, approved_by, valid_until)
  values (tests.id(p_staff_key), tests.id(p_facility_key), p_role::private.app_role, v_approver, v_approver,
          p_valid_until)
  returning id into v;
  return v;
end $$;

create function tests.create_patient(p_key text, p_facility_key text, p_mrn text, p_name text) returns uuid
language plpgsql as $$
declare v uuid := gen_random_uuid(); k int := private.active_key_version();
begin
  insert into private.patients (id, facility_id, mrn, name_enc, name_kana_enc, address_enc, phone_enc,
                                key_version, birth_date, sex)
  values (v, tests.id(p_facility_key), p_mrn, private.encrypt_text(p_name, k),
          private.encrypt_text('テスト カナ', k), private.encrypt_text('架空県架空市1-2-3', k),
          private.encrypt_text('000-0000-0000', k), k, date '1950-04-01', 'U');
  insert into tests.world values (p_key, v);
  return v;
end $$;

-- 利用者として振る舞う（JWT のクレームとロールを設定）。aal は二要素認証の状態
create function tests.login_as(p_key text, p_aal text default 'aal2') returns void
language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    jsonb_build_object('sub', tests.id(p_key), 'role', 'authenticated', 'aal', p_aal)::text, true);
  perform set_config('role', 'authenticated', true);
end $$;

-- API サーバー（Worker）からの呼び出しとして振る舞う（テスト用の鍵をヘッダに載せる）
create function tests.as_worker(p_key text default 'test-worker-key-0000000000000000000000') returns void
language plpgsql as $$
begin
  perform set_config('request.headers', jsonb_build_object('x-msr-worker-key', p_key)::text, true);
end $$;

-- 標準の世界: 事業所A・B、各役割の職員、患者
create function tests.setup_world() returns void
language plpgsql as $$
begin
  perform tests.create_facility('fac_a', 'TEST-A');
  perform tests.create_facility('fac_b', 'TEST-B');
  perform tests.create_staff('doc_a', 'physician');
  perform tests.create_staff('doc2_a', 'physician');
  perform tests.create_staff('nurse_a', 'nurse');
  perform tests.create_staff('clerk_a', 'clerical');
  perform tests.create_staff('admin_a', 'it');
  perform tests.create_staff('auditor_a', 'auditor');
  perform tests.create_staff('doc_b', 'physician');
  perform tests.grant_role('doc_a', 'fac_a', 'doctor');
  perform tests.grant_role('doc2_a', 'fac_a', 'doctor');
  perform tests.grant_role('nurse_a', 'fac_a', 'nurse');
  perform tests.grant_role('clerk_a', 'fac_a', 'clerk');
  perform tests.grant_role('admin_a', 'fac_a', 'admin');
  perform tests.grant_role('auditor_a', 'fac_a', 'auditor');
  perform tests.grant_role('doc_b', 'fac_b', 'doctor');
  perform tests.create_patient('pat_a', 'fac_a', 'A-0001', '架空 太郎');
  perform tests.create_patient('pat_b', 'fac_b', 'B-0001', '架空 花子');
  insert into private.worker_credentials (key_sha256)
  values (encode(sha256(convert_to('test-worker-key-0000000000000000000000', 'UTF8')), 'hex'))
  on conflict (id) do update set key_sha256 = excluded.key_sha256;
end $$;

grant execute on all functions in schema tests to authenticated, anon;

select plan(1);
select has_function('tests', 'setup_world', 'テスト用ヘルパーが作成されている');
select * from finish();
