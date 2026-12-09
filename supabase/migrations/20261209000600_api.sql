-- 公開 API（PostgREST から RPC として呼ばれる唯一の入口）
--
-- 共通ルール
--   - すべて SECURITY DEFINER だが、所有者は RLS をバイパスしない app_api。関数内でも RLS が効く
--   - search_path は空に固定し、名前はすべてスキーマ修飾する（関数の乗っ取り対策）
--   - 医療情報を返す関数は、返す前に必ず監査ログを1件書く（閲覧ログの取りこぼしを構造的に防ぐ）
--   - エラーは理由を最小限のコードで返す（内部情報を出さない）

-- 例外を投げるだけで DB を変更しないため STABLE（STABLE な判定関数から呼べるようにする）
create function private.deny(p_code text default 'forbidden') returns void
language plpgsql stable set search_path = ''
as $$
begin
  raise exception '%', p_code using errcode = case when p_code = 'forbidden' then '42501' else '22023' end;
end;
$$;
grant execute on function private.deny to app_api;

create function private.require_staff_mfa() returns uuid
language plpgsql stable set search_path = ''
as $$
begin
  if private.uid() is null or not private.is_active_staff() then perform private.deny(); end if;
  if not private.is_mfa() then perform private.deny('mfa_required'); end if;
  return private.uid();
end;
$$;
grant execute on function private.require_staff_mfa to app_api;

create function private.staff_name(p_staff_id uuid) returns text
language sql stable security definer set search_path = ''
as $$ select s.display_name from private.staff s where s.id = p_staff_id; $$;
grant execute on function private.staff_name to app_api;

-- ===================== 自分の情報 =====================
create function api.me() returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_staff private.staff;
begin
  select * into v_staff from private.staff s where s.id = private.uid() and s.active;
  if v_staff.id is null then perform private.deny(); end if;
  return jsonb_build_object(
    'staff_id', v_staff.id,
    'display_name', v_staff.display_name,
    'profession', v_staff.profession,
    'aal', private.current_aal(),
    'mfa_required', not private.is_mfa(),
    'roles', coalesce((
      select jsonb_agg(jsonb_build_object(
               'facility_id', ra.facility_id, 'facility_name', f.name, 'role', ra.role,
               'valid_until', ra.valid_until) order by f.code, ra.role)
      from private.role_assignments ra join private.facilities f on f.id = ra.facility_id
      where ra.staff_id = v_staff.id and ra.revoked_at is null
        and (ra.valid_until is null or ra.valid_until > now())), '[]'::jsonb)
  );
end;
$$;

-- ===================== 患者 =====================
create function api.list_patients(p_facility_id uuid) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_result jsonb;
begin
  perform private.require_staff_mfa();
  if not private.has_role(p_facility_id, '{doctor,nurse,clerk}') then perform private.deny(); end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', p.id, 'mrn', p.mrn,
           'name', private.decrypt_text(p.name_enc, p.key_version),
           'name_kana', private.decrypt_text(p.name_kana_enc, p.key_version),
           'birth_date', p.birth_date, 'sex', p.sex) order by p.mrn), '[]'::jsonb)
    into v_result
  from private.patients p
  where p.facility_id = p_facility_id;

  perform private.log_event('patient.list', p_facility_id, null, 'patients', null,
                            jsonb_build_object('count', jsonb_array_length(v_result)));
  return v_result;
end;
$$;

create function api.get_patient(p_patient_id uuid) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  p private.patients;
  v_path text;
begin
  perform private.require_staff_mfa();
  select * into p from private.patients x where x.id = p_patient_id;  -- RLS で見えなければ null
  if p.id is null then perform private.deny(); end if;
  v_path := private.access_path(p.id, p.facility_id, '{doctor,nurse,clerk}');

  perform private.log_event('patient.read', p.facility_id, p.id, 'patients', p.id::text, '{}'::jsonb, v_path);
  return jsonb_build_object(
    'id', p.id, 'facility_id', p.facility_id, 'mrn', p.mrn,
    'name', private.decrypt_text(p.name_enc, p.key_version),
    'name_kana', private.decrypt_text(p.name_kana_enc, p.key_version),
    'address', private.decrypt_text(p.address_enc, p.key_version),
    'phone', private.decrypt_text(p.phone_enc, p.key_version),
    'birth_date', p.birth_date, 'sex', p.sex, 'access_path', v_path);
end;
$$;

create function api.register_patient(
  p_facility_id uuid, p_mrn text, p_name text, p_name_kana text, p_birth_date date, p_sex text,
  p_address text default null, p_phone text default null
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_id uuid := gen_random_uuid();
  v_key int := private.active_key_version();
begin
  perform private.require_staff_mfa();
  if not private.has_role(p_facility_id, '{clerk,doctor}') then perform private.deny(); end if;
  if length(coalesce(p_name, '')) not between 1 and 60
     or length(coalesce(p_name_kana, '')) > 60
     or length(coalesce(p_address, '')) > 200
     or coalesce(p_phone, '') !~ '^[0-9+\-]{0,20}$' then
    perform private.deny('invalid_input');
  end if;

  insert into private.patients (id, facility_id, mrn, name_enc, name_kana_enc, address_enc, phone_enc,
                                key_version, birth_date, sex, created_by)
  values (v_id, p_facility_id, p_mrn,
          private.encrypt_text(p_name, v_key), private.encrypt_text(p_name_kana, v_key),
          private.encrypt_text(p_address, v_key), private.encrypt_text(p_phone, v_key),
          v_key, p_birth_date, p_sex, private.uid());
  return v_id;
end;
$$;

-- ===================== 診療記録 =====================
create function api.list_records(p_patient_id uuid) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_patient private.patients;
  v_path text;
  v_result jsonb;
begin
  perform private.require_staff_mfa();
  select * into v_patient from private.patients p where p.id = p_patient_id;
  if v_patient.id is null or not private.can_read_clinical(v_patient.id, v_patient.facility_id) then
    perform private.deny();
  end if;
  v_path := private.access_path(v_patient.id, v_patient.facility_id, '{doctor,nurse}');

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', r.id, 'kind', r.kind, 'status', r.status, 'version', r.current_version,
           'created_by', private.staff_name(r.created_by), 'created_at', r.created_at,
           'finalized_by', private.staff_name(r.finalized_by), 'finalized_at', r.finalized_at,
           'body', private.decrypt_text(v.body_enc, v.key_version),
           'source', v.source,
           'entered_by', private.staff_name(v.entered_by),
           'on_behalf_of', private.staff_name(v.on_behalf_of),
           'entered_at', v.entered_at) order by r.created_at desc), '[]'::jsonb)
    into v_result
  from private.records r
  join private.record_versions v on v.record_id = r.id and v.version = r.current_version
  where r.patient_id = v_patient.id;

  perform private.log_event('record.list', v_patient.facility_id, v_patient.id, 'records', null,
                            jsonb_build_object('count', jsonb_array_length(v_result)), v_path);
  return v_result;
end;
$$;

create function api.record_history(p_record_id uuid) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  r private.records;
  v_path text;
  v_result jsonb;
begin
  perform private.require_staff_mfa();
  select * into r from private.records x where x.id = p_record_id;
  if r.id is null then perform private.deny(); end if;
  v_path := private.access_path(r.patient_id, r.facility_id, '{doctor,nurse}');

  select jsonb_agg(jsonb_build_object(
           'version', v.version, 'body', private.decrypt_text(v.body_enc, v.key_version),
           'source', v.source, 'entered_by', private.staff_name(v.entered_by),
           'on_behalf_of', private.staff_name(v.on_behalf_of), 'entered_at', v.entered_at,
           'change_reason', v.change_reason) order by v.version)
    into v_result
  from private.record_versions v where v.record_id = r.id;

  perform private.log_event('record.history_read', r.facility_id, r.patient_id, 'records', r.id::text,
                            '{}'::jsonb, v_path);
  return v_result;
end;
$$;

create function api.create_record(
  p_patient_id uuid, p_kind text, p_body text, p_on_behalf_of uuid default null
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_patient_facility uuid;
  v_id uuid := gen_random_uuid();
  v_kind private.record_kind;
begin
  perform private.require_staff_mfa();
  if p_kind not in ('progress_note', 'nursing_note') then perform private.deny('invalid_kind'); end if;
  v_kind := p_kind::private.record_kind;
  if length(coalesce(p_body, '')) not between 1 and 20000 then perform private.deny('invalid_input'); end if;

  -- 患者の所属事業所（RLS で見えない患者は null になり、権限なしとして扱う）
  select p.facility_id into v_patient_facility from private.patients p where p.id = p_patient_id;
  if v_patient_facility is null then perform private.deny(); end if;

  if v_kind = 'nursing_note' then
    if not private.has_role(v_patient_facility, '{nurse}') or p_on_behalf_of is not null then
      perform private.deny();
    end if;
  elsif private.has_role(v_patient_facility, '{doctor}') then
    if p_on_behalf_of is not null then perform private.deny('invalid_input'); end if;
  elsif private.has_role(v_patient_facility, '{clerk}') then
    -- 代行入力: 事務職は依頼者（同じ事業所の医師）を必ず指定する。確定は医師のみ
    if p_on_behalf_of is null or not private.holds_role(p_on_behalf_of, v_patient_facility, 'doctor') then
      perform private.deny('on_behalf_of_required');
    end if;
  else
    perform private.deny();
  end if;

  insert into private.records (id, patient_id, facility_id, kind, created_by)
  values (v_id, p_patient_id, v_patient_facility, v_kind, private.uid());
  insert into private.record_versions (record_id, version, body_enc, key_version, entered_by, on_behalf_of)
  values (v_id, 1, private.encrypt_text(p_body), private.active_key_version(), private.uid(), p_on_behalf_of);
  return v_id;
end;
$$;

create function private.holds_role(p_staff_id uuid, p_facility_id uuid, p_role private.app_role) returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from private.role_assignments ra join private.staff s on s.id = ra.staff_id
    where ra.staff_id = p_staff_id and s.active and ra.facility_id = p_facility_id and ra.role = p_role
      and ra.revoked_at is null and (ra.valid_until is null or ra.valid_until > now()));
$$;
grant execute on function private.holds_role to app_api;

create function api.amend_record(p_record_id uuid, p_body text, p_reason text) returns int
language plpgsql security definer set search_path = ''
as $$
declare
  r record;
  v_next int;
begin
  perform private.require_staff_mfa();
  if not private.can_write_record(p_record_id) then perform private.deny(); end if;
  if length(coalesce(p_body, '')) not between 1 and 20000 then perform private.deny('invalid_input'); end if;
  if length(coalesce(p_reason, '')) < 2 then perform private.deny('reason_required'); end if;

  -- 同じ記録への同時更新を直列化（更新の順序性を保証）
  select x.id, x.status, x.kind, x.current_version, x.facility_id into r
  from private.records x where x.id = p_record_id for update;

  v_next := r.current_version + 1;
  insert into private.record_versions (record_id, version, body_enc, key_version, entered_by, change_reason)
  values (r.id, v_next, private.encrypt_text(p_body), private.active_key_version(), private.uid(), p_reason);

  if r.status = 'final' then
    -- 確定済み記録の修正は、確定権限を持つ者が行い、その者が改めて確定者となる
    update private.records set current_version = v_next, finalized_by = private.uid(), finalized_at = now()
    where id = r.id;
  else
    update private.records set current_version = v_next where id = r.id;
  end if;
  return v_next;
end;
$$;

-- 確定: 画面に表示していた版番号を受け取り、最新版と一致する場合のみ確定する
--       （内容を確認しないまま、他人が更新した版を確定してしまうことを防ぐ）
create function api.finalize_record(p_record_id uuid, p_confirmed_version int) returns void
language plpgsql security definer set search_path = ''
as $$
declare
  r private.records;
begin
  perform private.require_staff_mfa();
  select * into r from private.records x where x.id = p_record_id for update;
  if r.id is null then perform private.deny(); end if;
  if not ((r.kind in ('progress_note', 'ai_summary_draft') and private.has_role(r.facility_id, '{doctor}'))
          or (r.kind = 'nursing_note' and private.has_role(r.facility_id, '{nurse}'))) then
    perform private.deny();
  end if;
  -- 代行入力を含む記録は、依頼者本人の医師だけが確定できる（他の医師による確定を認めない）
  if exists (select 1 from private.record_versions v
             where v.record_id = r.id and v.on_behalf_of is not null and v.on_behalf_of <> private.uid()) then
    perform private.deny('requester_only');
  end if;
  if r.status <> 'draft' then perform private.deny('already_final'); end if;
  if r.current_version <> p_confirmed_version then perform private.deny('version_changed'); end if;

  update private.records set status = 'final', finalized_by = private.uid(), finalized_at = now()
  where id = r.id;
end;
$$;

-- ===================== 同意 =====================
create function api.record_consent(
  p_patient_id uuid, p_purpose text, p_granted boolean, p_method text, p_note text default null
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_facility uuid;
  v_id uuid := gen_random_uuid();
begin
  perform private.require_staff_mfa();
  select p.facility_id into v_facility from private.patients p where p.id = p_patient_id;
  if v_facility is null or not private.has_role(v_facility, '{clerk,doctor}') then perform private.deny(); end if;
  if p_purpose not in ('treatment', 'external_ai_processing', 'third_party_provision', 'research') then
    perform private.deny('invalid_purpose');
  end if;

  update private.consents set superseded_at = now()
  where patient_id = p_patient_id and purpose = p_purpose::private.consent_purpose and superseded_at is null;
  insert into private.consents (id, patient_id, facility_id, purpose, granted, obtained_by, method, note)
  values (v_id, p_patient_id, v_facility, p_purpose::private.consent_purpose, p_granted, private.uid(), p_method, p_note);
  return v_id;
end;
$$;

create function api.list_consents(p_patient_id uuid) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_facility uuid;
  v_result jsonb;
begin
  perform private.require_staff_mfa();
  select p.facility_id into v_facility from private.patients p where p.id = p_patient_id;
  if v_facility is null then perform private.deny(); end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'purpose', c.purpose, 'granted', c.granted, 'method', c.method,
           'obtained_by', private.staff_name(c.obtained_by), 'obtained_at', c.obtained_at)
           order by c.purpose), '[]'::jsonb)
    into v_result
  from private.consents c where c.patient_id = p_patient_id and c.superseded_at is null;

  perform private.log_event('consent.read', v_facility, p_patient_id, 'consents', null, '{}'::jsonb,
                            private.access_path(p_patient_id, v_facility, '{doctor,nurse,clerk}'));
  return v_result;
end;
$$;

create function private.has_consent(p_patient_id uuid, p_purpose private.consent_purpose) returns boolean
language sql stable security definer set search_path = ''
as $$
  select coalesce((select c.granted from private.consents c
                   where c.patient_id = p_patient_id and c.purpose = p_purpose and c.superseded_at is null), false);
$$;
grant execute on function private.has_consent to app_api;

-- ===================== 緊急時アクセス（ブレークグラス） =====================
create function api.start_break_glass(p_patient_id uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_facility uuid;
  v_id uuid := gen_random_uuid();
  v_expires timestamptz := now() + interval '30 minutes';
begin
  perform private.require_staff_mfa();
  if not private.has_role_anywhere('{doctor,nurse}') then perform private.deny(); end if;
  if length(coalesce(btrim(p_reason), '')) < 20 then perform private.deny('reason_too_short'); end if;

  -- 患者の存在確認は definer 権限で行う（通常経路では見えない患者が対象のため）
  select private.patient_facility(p_patient_id) into v_facility;
  if v_facility is null then perform private.deny(); end if;
  if private.has_role(v_facility, '{doctor,nurse}') then perform private.deny('not_needed'); end if;
  -- 同じ職員の同時申請を直列化し、回数制限をすり抜けさせない
  perform pg_advisory_xact_lock(hashtext('break_glass:' || private.uid()::text));
  if (select count(*) from private.break_glass_sessions b
      where b.staff_id = private.uid() and b.started_at > now() - interval '24 hours') >= 3 then
    perform private.deny('limit_exceeded');
  end if;

  insert into private.break_glass_sessions (id, staff_id, patient_id, facility_id, reason, expires_at)
  values (v_id, private.uid(), p_patient_id, v_facility, btrim(p_reason), v_expires);
  perform private.log_event('break_glass.start', v_facility, p_patient_id, 'break_glass_sessions', v_id::text,
                            jsonb_build_object('expires_at', v_expires), 'break_glass');
  return jsonb_build_object('session_id', v_id, 'expires_at', v_expires);
end;
$$;

create function private.patient_facility(p_patient_id uuid) returns uuid
language sql stable security definer set search_path = ''
as $$ select p.facility_id from private.patients p where p.id = p_patient_id; $$;
grant execute on function private.patient_facility to app_api;

create function api.end_break_glass(p_session_id uuid) returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.require_staff_mfa();
  update private.break_glass_sessions set ended_at = now()
  where id = p_session_id and staff_id = private.uid() and ended_at is null;
  if not found then perform private.deny(); end if;
end;
$$;

create function api.list_break_glass_reviews(p_facility_id uuid, p_only_pending boolean default true)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_result jsonb;
begin
  perform private.require_staff_mfa();
  if not private.has_role(p_facility_id, '{auditor}') then perform private.deny(); end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', b.id, 'staff', private.staff_name(b.staff_id), 'patient_id', b.patient_id,
           'reason', b.reason, 'started_at', b.started_at, 'expires_at', b.expires_at, 'ended_at', b.ended_at,
           'reviewed_by', private.staff_name(b.reviewed_by), 'review_result', b.review_result,
           'events', (select count(*) from audit.events e
                      where e.patient_id = b.patient_id and e.actor_id = b.staff_id
                        and e.access_path = 'break_glass'
                        and e.occurred_at between b.started_at and coalesce(b.ended_at, b.expires_at)))
           order by b.started_at desc), '[]'::jsonb)
    into v_result
  from private.break_glass_sessions b
  where b.facility_id = p_facility_id and (not p_only_pending or b.reviewed_by is null);

  perform private.log_event('break_glass.review_list', p_facility_id, null, 'break_glass_sessions', null,
                            jsonb_build_object('count', jsonb_array_length(v_result)));
  return v_result;
end;
$$;

create function api.review_break_glass(p_session_id uuid, p_result text, p_comment text) returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.require_staff_mfa();
  if p_result not in ('justified', 'unjustified') then perform private.deny('invalid_result'); end if;
  if length(coalesce(p_comment, '')) < 2 then perform private.deny('comment_required'); end if;
  update private.break_glass_sessions b
     set reviewed_by = private.uid(), reviewed_at = now(), review_result = p_result, review_comment = p_comment
   where b.id = p_session_id and b.reviewed_by is null and b.staff_id <> private.uid()
     and private.has_role(b.facility_id, '{auditor}');
  if not found then perform private.deny(); end if;
end;
$$;

-- ===================== 監査 =====================
create function api.list_audit_events(
  p_facility_id uuid, p_patient_id uuid default null, p_limit int default 100, p_before_seq bigint default null
) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_result jsonb;
begin
  perform private.require_staff_mfa();
  if not private.has_role(p_facility_id, '{auditor}') then perform private.deny(); end if;
  if p_limit not between 1 and 500 then perform private.deny('invalid_limit'); end if;

  select coalesce(jsonb_agg(x order by (x ->> 'seq')::bigint desc), '[]'::jsonb) into v_result
  from (
    select jsonb_build_object(
             'seq', e.seq, 'occurred_at', e.occurred_at, 'actor', private.staff_name(e.actor_id),
             'actor_aal', e.actor_aal, 'action', e.action, 'access_path', e.access_path,
             'patient_id', e.patient_id, 'target_table', e.target_table, 'target_id', e.target_id,
             'detail', e.detail) as x
    from audit.events e
    where (e.facility_id = p_facility_id or e.facility_id is null)
      and (p_patient_id is null or e.patient_id = p_patient_id)
      and (p_before_seq is null or e.seq < p_before_seq)
    order by e.seq desc
    limit p_limit
  ) t;

  perform private.log_event('audit.read', p_facility_id, p_patient_id, 'events', null,
                            jsonb_build_object('count', jsonb_array_length(v_result)));
  return v_result;
end;
$$;

create function private.verify_chain_summary() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select to_jsonb(v) from audit.verify_chain() v;
$$;
grant execute on function private.verify_chain_summary to app_api;

create function api.verify_audit_chain() returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_result jsonb;
begin
  perform private.require_staff_mfa();
  if not private.has_role_anywhere('{auditor}') then perform private.deny(); end if;
  v_result := private.verify_chain_summary();
  perform private.log_event('audit.verify', null, null, 'events', null, v_result);
  return v_result;
end;
$$;

-- ===================== 職員・権限管理 =====================
create function api.grant_role(
  p_staff_id uuid, p_facility_id uuid, p_role text, p_requested_by uuid, p_valid_until timestamptz default null
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_id uuid := gen_random_uuid();
  v_role private.app_role;
begin
  perform private.require_staff_mfa();
  if not private.has_role(p_facility_id, '{admin}') then perform private.deny(); end if;
  if p_staff_id = private.uid() then perform private.deny('self_grant_forbidden'); end if;
  -- 申請と承認を別の人に分ける（管理者が自分で申請して自分で承認することを認めない）
  if p_requested_by = private.uid() then perform private.deny('requester_must_differ'); end if;
  if p_role not in ('doctor', 'nurse', 'clerk', 'admin', 'auditor') then perform private.deny('invalid_role'); end if;
  v_role := p_role::private.app_role;

  if not exists (select 1 from private.staff s where s.id = p_staff_id and s.active)
     or not exists (select 1 from private.staff s where s.id = p_requested_by and s.active) then
    perform private.deny('invalid_staff');
  end if;
  -- 職務分掌: 同じ事業所で「権限管理」と「監査」を同じ人に持たせない
  if v_role in ('admin', 'auditor') and exists (
       select 1 from private.role_assignments ra
       where ra.staff_id = p_staff_id and ra.facility_id = p_facility_id and ra.revoked_at is null
         and ra.role = case v_role when 'admin' then 'auditor'::private.app_role else 'admin'::private.app_role end) then
    perform private.deny('segregation_of_duties');
  end if;
  -- 資格と役割の整合（医師の役割は医師のみ等）
  if (v_role = 'doctor' and private.staff_profession(p_staff_id) <> 'physician')
     or (v_role = 'nurse' and private.staff_profession(p_staff_id) <> 'nurse') then
    perform private.deny('qualification_mismatch');
  end if;

  insert into private.role_assignments (id, staff_id, facility_id, role, requested_by, approved_by, valid_until)
  values (v_id, p_staff_id, p_facility_id, v_role, p_requested_by, private.uid(), p_valid_until);
  return v_id;
end;
$$;

create function private.staff_profession(p_staff_id uuid) returns text
language sql stable security definer set search_path = ''
as $$ select s.profession from private.staff s where s.id = p_staff_id; $$;
grant execute on function private.staff_profession to app_api;

create function api.revoke_role(p_assignment_id uuid, p_reason text) returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.require_staff_mfa();
  if length(coalesce(p_reason, '')) < 2 then perform private.deny('reason_required'); end if;
  update private.role_assignments
     set revoked_at = now(), revoked_by = private.uid(), revoke_reason = p_reason
   where id = p_assignment_id and revoked_at is null;
  if not found then perform private.deny(); end if;
end;
$$;

create function private.last_sign_in(p_staff_id uuid) returns timestamptz
language sql stable security definer set search_path = ''
as $$ select u.last_sign_in_at from auth.users u where u.id = p_staff_id; $$;
grant execute on function private.last_sign_in to app_api;

-- アクセス権の棚卸し用レポート（期限切れ・長期未使用・退職者の残存権限を検出）
create function api.access_review(p_facility_id uuid) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_result jsonb;
begin
  perform private.require_staff_mfa();
  if not private.has_role(p_facility_id, '{admin,auditor}') then perform private.deny(); end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'assignment_id', ra.id, 'staff_id', s.id, 'employee_no', s.employee_no, 'staff', s.display_name,
           'role', ra.role, 'granted_at', ra.granted_at, 'valid_until', ra.valid_until,
           'approved_by', private.staff_name(ra.approved_by),
           'last_sign_in_at', private.last_sign_in(s.id),
           'flags', to_jsonb(array_remove(array[
              case when not s.active then 'staff_deactivated' end,
              case when ra.valid_until is not null and ra.valid_until <= now() then 'expired' end,
              case when coalesce(private.last_sign_in(s.id), ra.granted_at) < now() - interval '90 days'
                   then 'unused_90_days' end], null)))
           order by s.employee_no, ra.role), '[]'::jsonb)
    into v_result
  from private.role_assignments ra
  join private.staff s on s.id = ra.staff_id
  where ra.facility_id = p_facility_id and ra.revoked_at is null;

  perform private.log_event('access_review.read', p_facility_id, null, 'role_assignments', null,
                            jsonb_build_object('count', jsonb_array_length(v_result)));
  return v_result;
end;
$$;

-- 退職・異動: 職員を無効化し、すべての権限を取り消し、ログインを停止する
create function private.ban_auth_user(p_staff_id uuid) returns void
language sql security definer set search_path = ''
as $$ update auth.users set banned_until = 'infinity' where id = p_staff_id; $$;
grant execute on function private.ban_auth_user to app_api;

create function api.deactivate_staff(p_staff_id uuid, p_reason text) returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.require_staff_mfa();
  if length(coalesce(p_reason, '')) < 2 then perform private.deny('reason_required'); end if;
  if p_staff_id = private.uid() then perform private.deny('self_deactivation_forbidden'); end if;

  -- 他の事業所で有効な権限を持つ職員は、その事業所の管理者と調整してから無効化する（一方的に止めない）
  if private.has_roles_outside_admin(p_staff_id) then perform private.deny('other_facility_roles'); end if;
  update private.staff set active = false, deactivated_at = now() where id = p_staff_id and active;
  if not found then perform private.deny(); end if;
  -- 期限切れ・取消済みを含め、残っている割当をすべて取り消し、ログインも止める（definer で実行）
  perform private.revoke_all_roles(p_staff_id, p_reason);
  perform private.ban_auth_user(p_staff_id);
end;
$$;

-- 呼び出した管理者が管理していない事業所で、有効な権限を持っているか（他事業所の割当は RLS で見えないため definer で判定）
create function private.has_roles_outside_admin(p_staff_id uuid) returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from private.role_assignments ra
    where ra.staff_id = p_staff_id and ra.revoked_at is null
      and (ra.valid_until is null or ra.valid_until > now())
      and not private.has_role(ra.facility_id, '{admin}'));
$$;
grant execute on function private.has_roles_outside_admin to app_api;

create function private.revoke_all_roles(p_staff_id uuid, p_reason text) returns void
language sql security definer set search_path = ''
as $$
  update private.role_assignments
     set revoked_at = now(), revoked_by = private.uid(), revoke_reason = 'deactivated: ' || p_reason
   where staff_id = p_staff_id and revoked_at is null;
$$;
grant execute on function private.revoke_all_roles to app_api;

-- ===================== 外部AI連携 =====================
-- AI 連携の関数は API サーバー（Worker）経由でだけ呼べる。
-- 利用者のトークンはブラウザにもあるため、PostgREST を直接呼ばれても AI ガード（マスキング・出力検証）を
-- 迂回できないよう、Worker だけが持つ鍵をヘッダで受け取り、SHA-256 を照合する（DB には鍵そのものを置かない）
create function private.require_worker() returns void
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_key text := nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-msr-worker-key';
begin
  if v_key is null or length(v_key) < 32 or not exists (
       select 1 from private.worker_credentials c
       where c.key_sha256 = encode(pg_catalog.sha256(pg_catalog.convert_to(v_key, 'UTF8')), 'hex')) then
    perform private.deny('worker_only');
  end if;
end;
$$;
grant execute on function private.require_worker to app_api;

-- AI 送信用の材料を返す。本文に加え、マスキング用に既知の識別子も返す（API サーバー内でのみ使用）
create function api.get_ai_context(p_record_id uuid) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  r private.records;
  p private.patients;
  v_body text;
begin
  perform private.require_worker();
  perform private.require_staff_mfa();
  select * into r from private.records x where x.id = p_record_id;
  -- 緊急時アクセスでは外部送信を認めない（通常経路の医師のみ）
  if r.id is null or not private.has_role(r.facility_id, '{doctor}') then perform private.deny(); end if;
  if not private.has_consent(r.patient_id, 'external_ai_processing') then perform private.deny('consent_required'); end if;

  select * into p from private.patients x where x.id = r.patient_id;
  select private.decrypt_text(v.body_enc, v.key_version) into v_body
  from private.record_versions v where v.record_id = r.id and v.version = r.current_version;

  perform private.log_event('ai.context_read', r.facility_id, r.patient_id, 'records', r.id::text);
  return jsonb_build_object(
    'record_id', r.id, 'patient_id', r.patient_id, 'facility_id', r.facility_id, 'body', v_body,
    'identifiers', jsonb_build_object(
      'name', private.decrypt_text(p.name_enc, p.key_version),
      'name_kana', private.decrypt_text(p.name_kana_enc, p.key_version),
      'address', private.decrypt_text(p.address_enc, p.key_version),
      'phone', private.decrypt_text(p.phone_enc, p.key_version),
      'mrn', p.mrn, 'birth_date', p.birth_date));
end;
$$;

-- 送信記録（内容は保存しない。ハッシュ・文字数・マスキング件数などのメタデータのみ）
create function api.log_ai_request(
  p_record_id uuid, p_provider text, p_model text, p_region text, p_input_sha256 text,
  p_input_chars int, p_masked_counts jsonb, p_status text, p_block_reason text default null
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  r private.records;
  v_id uuid := gen_random_uuid();
begin
  perform private.require_worker();
  perform private.require_staff_mfa();
  select * into r from private.records x where x.id = p_record_id;
  if r.id is null or not private.has_role(r.facility_id, '{doctor}') then perform private.deny(); end if;
  if p_status not in ('sent', 'blocked') then perform private.deny('invalid_status'); end if;

  insert into private.ai_requests (id, requested_by, facility_id, patient_id, record_id, purpose, provider,
                                   model, region, input_sha256, input_chars, masked_counts, status, block_reason)
  values (v_id, private.uid(), r.facility_id, r.patient_id, r.id, 'summarize_note', p_provider, p_model, p_region,
          p_input_sha256, p_input_chars, p_masked_counts, p_status, p_block_reason);
  perform private.log_event('ai.request', r.facility_id, r.patient_id, 'ai_requests', v_id::text,
                            jsonb_build_object('status', p_status, 'provider', p_provider, 'region', p_region,
                                               'block_reason', p_block_reason));
  return v_id;
end;
$$;

create function api.complete_ai_request(
  p_ai_request_id uuid, p_status text, p_output_chars int default null, p_latency_ms int default null,
  p_block_reason text default null
) returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.require_worker();
  perform private.require_staff_mfa();
  if p_status not in ('succeeded', 'failed', 'rejected_output') then perform private.deny('invalid_status'); end if;
  update private.ai_requests
     set status = p_status, output_chars = p_output_chars, latency_ms = p_latency_ms,
         block_reason = coalesce(p_block_reason, block_reason)
   where id = p_ai_request_id and requested_by = private.uid() and status = 'sent';
  if not found then perform private.deny(); end if;
end;
$$;

-- AI の出力は「下書き」としてのみ保存できる。確定は医師が内容を確認して finalize_record で行う
create function api.save_ai_draft(p_ai_request_id uuid, p_body text) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  a private.ai_requests;
  v_id uuid := gen_random_uuid();
begin
  perform private.require_worker();
  perform private.require_staff_mfa();
  select * into a from private.ai_requests x where x.id = p_ai_request_id and x.requested_by = private.uid();
  if a.id is null or a.status <> 'succeeded' then perform private.deny(); end if;
  if exists (select 1 from private.record_versions v where v.ai_request_id = a.id) then
    perform private.deny('already_saved');
  end if;
  if length(coalesce(p_body, '')) not between 1 and 5000 then perform private.deny('invalid_input'); end if;

  insert into private.records (id, patient_id, facility_id, kind, created_by)
  values (v_id, a.patient_id, a.facility_id, 'ai_summary_draft', private.uid());
  insert into private.record_versions (record_id, version, body_enc, key_version, source, entered_by, ai_request_id)
  values (v_id, 1, private.encrypt_text(p_body), private.active_key_version(), 'ai', private.uid(), a.id);
  return v_id;
end;
$$;

-- ===================== 所有者と実行権限 =====================
-- 所有者変更には新所有者のスキーマ CREATE 権限が必要。変更後すぐに取り消す
grant create on schema api to app_api;
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'api'
  loop
    execute format('alter function %s owner to app_api', f.sig);
    execute format('revoke all on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
end $$;
revoke create on schema api from app_api;
