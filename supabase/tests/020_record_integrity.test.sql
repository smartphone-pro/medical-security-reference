-- 記録の真正性: 版管理・確定・代行入力・確定後の修正履歴
begin;
select plan(18);
select tests.setup_world();

-- ---------- 代行入力 ----------
select tests.login_as('clerk_a');
select throws_ok(format($$select api.create_record(%L, 'progress_note', '代行入力の本文')$$, tests.id('pat_a')),
  '22023', 'on_behalf_of_required', '事務職の代行入力では依頼者（医師）の指定が必須');
select throws_ok(format($$select api.create_record(%L, 'progress_note', '代行入力の本文', %L)$$,
                        tests.id('pat_a'), tests.id('nurse_a')),
  '22023', 'on_behalf_of_required', '依頼者に医師以外は指定できない');
select lives_ok(format($$select api.create_record(%L, 'progress_note', '代行入力の本文（架空）', %L)$$,
                       tests.id('pat_a'), tests.id('doc_a')),
  '事務職は医師を依頼者として代行入力できる');
reset role;

insert into tests.world select 'rec_proxy', r.id from private.records r where r.created_by = tests.id('clerk_a');
select is((select on_behalf_of from private.record_versions where record_id = tests.id('rec_proxy')),
  tests.id('doc_a'), '代行入力の依頼者が版に記録される');

select tests.login_as('clerk_a');
select throws_ok(format('select api.finalize_record(%L, 1)', tests.id('rec_proxy')), '42501', 'forbidden',
  '事務職は記録を確定できない');
reset role;

-- ---------- 確定 ----------
select tests.login_as('doc2_a');
select throws_ok(format('select api.finalize_record(%L, 1)', tests.id('rec_proxy')), '22023', 'requester_only',
  '代行入力は依頼者以外の医師には確定できない');
reset role;

select tests.login_as('doc_a');
select throws_ok(format('select api.finalize_record(%L, 2)', tests.id('rec_proxy')), '22023', 'version_changed',
  '画面で確認した版と最新版が異なる場合は確定できない');
select lives_ok(format('select api.finalize_record(%L, 1)', tests.id('rec_proxy')),
  '医師は確認した版を指定して確定できる');
select throws_ok(format('select api.finalize_record(%L, 1)', tests.id('rec_proxy')), '22023', 'already_final',
  '確定済みの記録は再確定できない');
reset role;

select is((select finalized_by from private.records where id = tests.id('rec_proxy')), tests.id('doc_a'),
  '確定者が記録される');

-- ---------- 確定後の修正（更新履歴） ----------
select tests.login_as('doc_a');
select throws_ok(format($$select api.amend_record(%L, '修正後の本文', '')$$, tests.id('rec_proxy')),
  '22023', 'reason_required', '確定後の修正には理由が必要');
select is(api.amend_record(tests.id('rec_proxy'), '修正後の本文（架空）', '記載漏れの追記'), 2,
  '修正すると版番号が 2 になる');
select is(api.amend_record(tests.id('rec_proxy'), '再修正の本文（架空）', '用語の訂正'), 3,
  '再修正で版番号が 3 になる（更新の順序が識別できる）');
select is(jsonb_array_length(api.record_history(tests.id('rec_proxy'))), 3, '全ての版が履歴として参照できる');
select is(api.record_history(tests.id('rec_proxy')) -> 0 ->> 'body', '代行入力の本文（架空）',
  '最初の版の内容が保存されている');
reset role;

-- ---------- 版の不変性 ----------
select throws_ok(
  format($$update private.record_versions set change_reason = 'x' where record_id = %L and version = 1$$,
         tests.id('rec_proxy')),
  '42501', null, '保存済みの版は管理者権限でも更新できない');
select throws_ok(
  format($$delete from private.record_versions where record_id = %L$$, tests.id('rec_proxy')),
  '42501', null, '保存済みの版は削除できない');

-- 事務職は確定済みの記録に版を追加できない
select tests.login_as('clerk_a');
select throws_ok(format($$select api.amend_record(%L, '事務職による修正', '修正')$$, tests.id('rec_proxy')),
  '42501', 'forbidden', '事務職は確定済み記録を修正できない');
reset role;

select * from finish();
rollback;
