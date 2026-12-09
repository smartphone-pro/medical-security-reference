-- 権限判定と RLS（行レベルセキュリティ）
--
-- 設計上の対応方針
--   - 権限は「事業所 × 役割」で判定する。他事業所の患者情報は通常経路では見えない
--   - 役割ごとの最小権限（docs/rbac-matrix.md）
--       doctor : 担当事業所の患者・記録の参照、記録の作成・確定
--       nurse  : 担当事業所の患者・記録の参照、看護記録の作成・確定
--       clerk  : 患者基本情報の登録・参照、医師の代行入力（確定は不可）。記録本文は参照不可
--       admin  : 職員・権限の管理のみ。患者情報・記録は参照不可（職務分掌）
--       auditor: 監査ログ・緊急時アクセスの事後レビューのみ。患者情報・記録は参照不可、変更不可
--   - 医療情報へのアクセスには二要素認証済み（JWT の aal = aal2）を必須とする
--   - ポリシーは API 関数の所有者 app_api に対してのみ定義する。利用者ロール（authenticated）には
--     private スキーマのテーブル権限を一切与えないため、API 関数を通らない経路は存在しない

create function private.is_active_staff() returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (select 1 from private.staff s where s.id = private.uid() and s.active);
$$;

create function private.is_mfa() returns boolean
language sql stable set search_path = ''
as $$ select private.current_aal() = 'aal2'; $$;

create function private.has_role(p_facility_id uuid, p_roles private.app_role[]) returns boolean
language sql stable security definer set search_path = ''
as $$
  select private.is_mfa() and exists (
    select 1
    from private.role_assignments ra
    join private.staff s on s.id = ra.staff_id
    where ra.staff_id = private.uid()
      and s.active
      and ra.facility_id = p_facility_id
      and ra.role = any (p_roles)
      and ra.revoked_at is null
      and (ra.valid_until is null or ra.valid_until > now())
  );
$$;

create function private.has_role_anywhere(p_roles private.app_role[]) returns boolean
language sql stable security definer set search_path = ''
as $$
  select private.is_mfa() and exists (
    select 1
    from private.role_assignments ra
    join private.staff s on s.id = ra.staff_id
    where ra.staff_id = private.uid()
      and s.active
      and ra.role = any (p_roles)
      and ra.revoked_at is null
      and (ra.valid_until is null or ra.valid_until > now())
  );
$$;

-- 緊急時アクセス（ブレークグラス）が有効か
create function private.break_glass_active(p_patient_id uuid) returns boolean
language sql stable security definer set search_path = ''
as $$
  select private.is_mfa() and private.is_active_staff() and exists (
    select 1 from private.break_glass_sessions b
    where b.staff_id = private.uid()
      and b.patient_id = p_patient_id
      and b.ended_at is null
      and now() < b.expires_at
  );
$$;

create function private.can_read_patient(p_patient_id uuid, p_facility_id uuid) returns boolean
language sql stable set search_path = ''
as $$
  select private.has_role(p_facility_id, '{doctor,nurse,clerk}')
      or private.break_glass_active(p_patient_id);
$$;

create function private.can_read_clinical(p_patient_id uuid, p_facility_id uuid) returns boolean
language sql stable set search_path = ''
as $$
  select private.has_role(p_facility_id, '{doctor,nurse}')
      or private.break_glass_active(p_patient_id);
$$;

-- 通常経路か緊急時経路か（監査ログの access_path に記録する）
create function private.access_path(p_patient_id uuid, p_facility_id uuid, p_roles private.app_role[])
returns text
language sql stable set search_path = ''
as $$
  select case
    when private.has_role(p_facility_id, p_roles) then 'normal'
    when private.break_glass_active(p_patient_id) then 'break_glass'
    else null
  end;
$$;

-- 記録への書き込み可否（記録の種類ごとに役割を限定。緊急時アクセスでは書き込み不可）
create function private.can_write_record(p_record_id uuid) returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from private.records r
    where r.id = p_record_id
      and (
        (r.kind in ('progress_note', 'ai_summary_draft') and private.has_role(r.facility_id, '{doctor}'))
        or (r.kind = 'nursing_note' and private.has_role(r.facility_id, '{nurse}'))
        -- 代行入力: 事務職は自分が起票した未確定の経過記録にだけ版を追加できる
        or (r.kind = 'progress_note' and r.status = 'draft' and r.created_by = private.uid()
            and private.has_role(r.facility_id, '{clerk}'))
      )
  );
$$;

do $$
declare f text;
begin
  foreach f in array array[
    'private.is_active_staff()', 'private.is_mfa()', 'private.current_aal()',
    'private.has_role(uuid, private.app_role[])', 'private.has_role_anywhere(private.app_role[])',
    'private.break_glass_active(uuid)', 'private.can_read_patient(uuid, uuid)',
    'private.can_read_clinical(uuid, uuid)', 'private.access_path(uuid, uuid, private.app_role[])',
    'private.can_write_record(uuid)'
  ] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to app_api', f);
  end loop;
end $$;

-- app_api へのテーブル権限（必要な操作だけ。DELETE はどのテーブルにも与えない）
grant select on private.facilities to app_api;
grant select, update (active, deactivated_at) on private.staff to app_api;
grant select, insert, update (revoked_at, revoked_by, revoke_reason) on private.role_assignments to app_api;
grant select, insert, update (name_enc, name_kana_enc, address_enc, phone_enc, key_version)
  on private.patients to app_api;
grant select, insert, update (status, current_version, finalized_by, finalized_at) on private.records to app_api;
grant select, insert on private.record_versions to app_api;
grant select, insert, update (superseded_at) on private.consents to app_api;
grant select, insert, update (ended_at, reviewed_by, reviewed_at, review_result, review_comment)
  on private.break_glass_sessions to app_api;
grant select, insert, update (status, output_chars, latency_ms, block_reason) on private.ai_requests to app_api;
grant select on audit.events to app_api;

-- ---------- ポリシー ----------
create policy facilities_read on private.facilities for select to app_api using (true);

create policy staff_read on private.staff for select to app_api
  using (private.is_active_staff());
create policy staff_deactivate on private.staff for update to app_api
  using (exists (
    select 1 from private.role_assignments ra
    where ra.staff_id = staff.id and ra.revoked_at is null
      and (ra.valid_until is null or ra.valid_until > now())
      and private.has_role(ra.facility_id, '{admin}')))
  with check (id <> private.uid());

create policy role_assignments_read on private.role_assignments for select to app_api
  using (staff_id = private.uid() or private.has_role(facility_id, '{admin,auditor}'));
create policy role_assignments_grant on private.role_assignments for insert to app_api
  with check (private.has_role(facility_id, '{admin}') and approved_by = private.uid() and staff_id <> private.uid());
create policy role_assignments_revoke on private.role_assignments for update to app_api
  using (private.has_role(facility_id, '{admin}'))
  with check (private.has_role(facility_id, '{admin}') and staff_id <> private.uid());

create policy patients_read on private.patients for select to app_api
  using (private.can_read_patient(id, facility_id));
create policy patients_register on private.patients for insert to app_api
  with check (private.has_role(facility_id, '{clerk,doctor}'));
create policy patients_update on private.patients for update to app_api
  using (private.has_role(facility_id, '{clerk}'))
  with check (private.has_role(facility_id, '{clerk}'));

create policy records_read on private.records for select to app_api
  using (private.can_read_clinical(patient_id, facility_id));
create policy records_create on private.records for insert to app_api
  with check (
    created_by = private.uid() and status = 'draft' and (
      (kind in ('progress_note', 'ai_summary_draft') and private.has_role(facility_id, '{doctor}'))
      or (kind = 'progress_note' and private.has_role(facility_id, '{clerk}'))
      or (kind = 'nursing_note' and private.has_role(facility_id, '{nurse}'))
    ));
create policy records_update on private.records for update to app_api
  using (private.can_write_record(id))
  with check (
    (kind in ('progress_note', 'ai_summary_draft') and private.has_role(facility_id, '{doctor}'))
    or (kind = 'nursing_note' and private.has_role(facility_id, '{nurse}'))
    or (kind = 'progress_note' and status = 'draft' and private.has_role(facility_id, '{clerk}')));

create policy record_versions_read on private.record_versions for select to app_api
  using (exists (select 1 from private.records r where r.id = record_versions.record_id));
create policy record_versions_add on private.record_versions for insert to app_api
  with check (entered_by = private.uid() and private.can_write_record(record_id));

create policy consents_read on private.consents for select to app_api
  using (private.can_read_patient(patient_id, facility_id));
create policy consents_write on private.consents for insert to app_api
  with check (obtained_by = private.uid() and private.has_role(facility_id, '{clerk,doctor}'));
create policy consents_supersede on private.consents for update to app_api
  using (private.has_role(facility_id, '{clerk,doctor}'))
  with check (private.has_role(facility_id, '{clerk,doctor}'));

create policy break_glass_read on private.break_glass_sessions for select to app_api
  using (staff_id = private.uid() or private.has_role(facility_id, '{auditor}'));
create policy break_glass_start on private.break_glass_sessions for insert to app_api
  with check (staff_id = private.uid() and private.has_role_anywhere('{doctor,nurse}')
              and not private.has_role(facility_id, '{doctor,nurse}'));
create policy break_glass_update on private.break_glass_sessions for update to app_api
  using (staff_id = private.uid() or private.has_role(facility_id, '{auditor}'))
  with check (staff_id = private.uid() or (private.has_role(facility_id, '{auditor}') and staff_id <> private.uid()));

create policy ai_requests_read on private.ai_requests for select to app_api
  using (requested_by = private.uid() or private.has_role(facility_id, '{auditor}'));
create policy ai_requests_insert on private.ai_requests for insert to app_api
  with check (requested_by = private.uid() and private.has_role(facility_id, '{doctor}'));
create policy ai_requests_update on private.ai_requests for update to app_api
  using (requested_by = private.uid()) with check (requested_by = private.uid());

-- 監査ログは監査担当だけが閲覧できる（事業所に紐付かないログインイベント等は、その事業所の職員分のみ）
create policy events_auditor_read on audit.events for select to app_api
  using (
    private.has_role(facility_id, '{auditor}')
    or (facility_id is null and exists (
      select 1 from private.role_assignments ra
      where ra.staff_id = events.actor_id and private.has_role(ra.facility_id, '{auditor}')))
  );

-- 外部AIの送信先リージョンは国内リージョン（とローカルの模擬）だけを DB でも許可する
alter table private.ai_requests add constraint ai_requests_region_domestic
  check (region in ('asia-northeast1', 'asia-northeast2', 'local-mock'));  -- API の許可リスト（region-policy.ts）と同じ
