-- 監査ログ: 閲覧・更新の記録、追記のみ、ハッシュチェーンによる改ざん検知
begin;
select plan(16);
select tests.setup_world();

create temp table t_mark as select coalesce(max(seq), 0) as seq from audit.events;
grant select on t_mark to authenticated;

-- ---------- 閲覧の記録 ----------
select tests.login_as('doc_a');
select api.get_patient(tests.id('pat_a'));
select api.list_records(tests.id('pat_a'));
reset role;

select is(
  (select count(*)::int from audit.events e
   where e.seq > (select seq from t_mark) and e.action = 'patient.read'
     and e.actor_id = tests.id('doc_a') and e.patient_id = tests.id('pat_a') and e.access_path = 'normal'),
  1, '患者情報の閲覧が、誰が・どの患者を・通常経路で、として記録される');
select is(
  (select count(*)::int from audit.events e
   where e.seq > (select seq from t_mark) and e.action = 'record.list' and e.actor_id = tests.id('doc_a')),
  1, '記録一覧の閲覧が記録される');
select is(
  (select actor_aal from audit.events e where e.seq > (select seq from t_mark) and e.action = 'patient.read'),
  'aal2', '閲覧時の認証レベル（二要素認証済み）が記録される');

-- 監査ログに氏名などの診療情報が含まれない
select is(
  (select count(*)::int from audit.events e where e.canonical like '%架空 太郎%' or e.detail::text like '%架空%'),
  0, '監査ログに患者氏名などの内容が含まれない');

-- ---------- 書き込みの記録 ----------
select tests.login_as('doc_a');
select api.create_record(tests.id('pat_a'), 'progress_note', '監査テスト用の記録（架空）');
reset role;
select ok(exists (select 1 from audit.events e
                  where e.seq > (select seq from t_mark) and e.action = 'records.insert'
                    and e.actor_id = tests.id('doc_a') and e.patient_id = tests.id('pat_a')),
  '記録の作成が自動で記録される');
select ok(exists (select 1 from audit.events e
                  where e.seq > (select seq from t_mark) and e.action = 'record_versions.insert'
                    and e.patient_id = tests.id('pat_a')),
  '版の追加も患者ID付きで記録される');

-- ---------- 権限変更の記録 ----------
select ok(exists (select 1 from audit.events e
                  where e.action = 'role_assignments.insert' and e.facility_id = tests.id('fac_a')),
  '権限の付与が記録される');

-- ---------- 追記のみ ----------
select throws_ok('update audit.events set action = ''patient.list'' where seq = 1', '42501', null,
  '監査ログは更新できない（管理者権限でも）');
select throws_ok('delete from audit.events where seq = 1', '42501', null, '監査ログは削除できない');
select throws_ok('truncate audit.events cascade', '42501', null, '監査ログは TRUNCATE できない');

set local role authenticated;
select throws_ok($$select private.log_event('patient.read')$$, '42501', null,
  '利用者は監査ログの書き込み関数を直接呼べない');
reset role;

-- ---------- ハッシュチェーン ----------
select is((select ok from audit.verify_chain()), true, '改ざんがなければチェーン検証は成功する');

-- 監査担当は API から検証できる
select tests.login_as('auditor_a');
select is((api.verify_audit_chain() ->> 'ok')::boolean, true, '監査担当は API からチェーンを検証できる');
reset role;

-- 改ざんの再現: テーブル所有者がトリガーを外して1行を書き換える（DB 管理者による不正を想定）
alter table audit.events disable trigger events_no_update;
update audit.events set detail = '{"count": 999}'::jsonb
where seq = (select min(seq) from audit.events where action = 'patient.read' and seq > (select seq from t_mark));
alter table audit.events enable trigger events_no_update;

select is((select ok from audit.verify_chain()), false, '1行でも書き換えると検証に失敗する');
select is((select problem from audit.verify_chain()), 'content_mismatch', '失敗の種別が分かる');
select is((select first_bad_seq from audit.verify_chain()),
  (select min(seq) from audit.events where action = 'patient.read' and seq > (select seq from t_mark)),
  '書き換えられた行の位置が特定できる');

select * from finish();
rollback;
