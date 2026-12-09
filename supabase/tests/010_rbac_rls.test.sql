-- 役割 × 事業所によるアクセス制御（RBAC + RLS）
begin;
select plan(22);
select tests.setup_world();

-- 記録を1件用意（医師Aが作成）
select tests.login_as('doc_a');
select lives_ok(
  format($$select api.create_record(%L, 'progress_note', 'テスト用の経過記録（架空）')$$, tests.id('pat_a')),
  '医師は担当事業所の患者に経過記録を作成できる');
reset role;

-- ---------- 医師 ----------
select tests.login_as('doc_a');
select is(jsonb_array_length(api.list_patients(tests.id('fac_a'))), 1, '医師Aは事業所Aの患者一覧を取得できる');
select is(api.list_patients(tests.id('fac_a')) -> 0 ->> 'name', '架空 太郎', '氏名は復号されて返る');
select is(jsonb_array_length(api.list_records(tests.id('pat_a'))), 1, '医師Aは事業所Aの記録を読める');
select throws_ok(format('select api.list_patients(%L)', tests.id('fac_b')), '42501', 'forbidden',
  '医師Aは事業所Bの患者一覧を取得できない');
select throws_ok(format('select api.get_patient(%L)', tests.id('pat_b')), '42501', 'forbidden',
  '医師Aは事業所Bの患者を個別に取得できない');
select throws_ok(format('select api.list_records(%L)', tests.id('pat_b')), '42501', 'forbidden',
  '医師Aは事業所Bの記録を読めない');
reset role;

-- ---------- 二要素認証 ----------
select tests.login_as('doc_a', 'aal1');
select throws_ok(format('select api.list_patients(%L)', tests.id('fac_a')), '22023', 'mfa_required',
  '二要素認証前（aal1）は医療情報にアクセスできない');
select is(api.me() ->> 'mfa_required', 'true', 'aal1 でも自分の情報は取得でき、MFA が必要と返る');
reset role;

-- ---------- 看護師 ----------
select tests.login_as('nurse_a');
select is(jsonb_array_length(api.list_records(tests.id('pat_a'))), 1, '看護師は担当事業所の記録を読める');
select lives_ok(format($$select api.create_record(%L, 'nursing_note', '看護記録（架空）')$$, tests.id('pat_a')),
  '看護師は看護記録を作成できる');
select throws_ok(format($$select api.create_record(%L, 'progress_note', '経過記録', %L)$$,
                        tests.id('pat_a'), tests.id('doc_a')),
  '42501', 'forbidden', '看護師は医師の経過記録を作成できない');
reset role;

-- ---------- 事務 ----------
select tests.login_as('clerk_a');
select is(jsonb_array_length(api.list_patients(tests.id('fac_a'))), 1, '事務職は患者基本情報を参照できる');
select throws_ok(format('select api.list_records(%L)', tests.id('pat_a')), '42501', 'forbidden',
  '事務職は診療記録の本文を参照できない');
reset role;

-- ---------- 管理者（職務分掌） ----------
select tests.login_as('admin_a');
select throws_ok(format('select api.list_patients(%L)', tests.id('fac_a')), '42501', 'forbidden',
  '管理者は患者情報を参照できない');
select throws_ok(format('select api.list_records(%L)', tests.id('pat_a')), '42501', 'forbidden',
  '管理者は診療記録を参照できない');
select throws_ok(format('select api.list_audit_events(%L)', tests.id('fac_a')), '42501', 'forbidden',
  '管理者は監査ログを参照できない');
reset role;

-- ---------- 監査担当（閲覧のみ） ----------
select tests.login_as('auditor_a');
select ok(jsonb_array_length(api.list_audit_events(tests.id('fac_a'))) > 0, '監査担当は事業所Aの監査ログを読める');
select throws_ok(format('select api.list_records(%L)', tests.id('pat_a')), '42501', 'forbidden',
  '監査担当は診療記録を参照できない');
select throws_ok(format($$select api.create_record(%L, 'progress_note', 'x', %L)$$, tests.id('pat_a'), tests.id('doc_a')),
  '42501', 'forbidden', '監査担当は記録を作成できない');
reset role;

-- ---------- 期限切れ・取り消し済みの権限 ----------
update private.role_assignments set granted_at = now() - interval '2 days', valid_until = now() - interval '1 day'
where staff_id = tests.id('nurse_a');
select tests.login_as('nurse_a');
select throws_ok(format('select api.list_records(%L)', tests.id('pat_a')), '42501', 'forbidden',
  '期限切れの権限ではアクセスできない');
reset role;

update private.staff set active = false, deactivated_at = now() where id = tests.id('doc2_a');
select tests.login_as('doc2_a');
select throws_ok(format('select api.list_records(%L)', tests.id('pat_a')), '42501', 'forbidden',
  '無効化された職員はアクセスできない');
reset role;

select * from finish();
rollback;
