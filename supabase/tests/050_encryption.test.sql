-- 列レベル暗号化と鍵ローテーション
begin;
select plan(10);
select tests.setup_world();

select ok((select name_enc from private.patients where id = tests.id('pat_a')) is not null, '氏名は暗号文として保存される');
select ok(position(convert_to('架空 太郎', 'UTF8') in (select name_enc from private.patients where id = tests.id('pat_a'))) = 0,
  '暗号文に平文の氏名が含まれない');
select isnt(
  (select name_enc from private.patients where id = tests.id('pat_a')),
  private.encrypt_text('架空 太郎'), '同じ平文でも毎回異なる暗号文になる（推測の手がかりを与えない）');

select tests.login_as('doc_a');
select api.create_record(tests.id('pat_a'), 'progress_note', '暗号化確認用の本文（架空）');
reset role;
select ok(position(convert_to('暗号化確認用', 'UTF8') in
  (select v.body_enc from private.record_versions v join private.records r on r.id = v.record_id
   where r.patient_id = tests.id('pat_a') limit 1)) = 0, '記録本文も暗号文で保存される');

-- ---------- 鍵ローテーション ----------
create temp table t_before as select private.active_key_version() as v;
select is((private.rotate_data_key() ->> 'new_version')::int, (select v from t_before) + 1, '新しい鍵の版が有効になる');
select is((select count(*)::int from private.patients where key_version <> private.active_key_version()), 0,
  '全患者データが新しい鍵で再暗号化される');
select is((select count(*)::int from private.record_versions where key_version <> private.active_key_version()), 0,
  '全記録の版が新しい鍵で再暗号化される');
select is((select status from private.data_keys where version = (select v from t_before)), 'retired', '旧鍵は retired になる');

select tests.login_as('doc_a');
select is(api.get_patient(tests.id('pat_a')) ->> 'name', '架空 太郎', 'ローテーション後も正しく復号できる');
reset role;

select ok(exists (select 1 from audit.events where action = 'data_keys.rotated'), 'ローテーションが監査ログに記録される');

select * from finish();
rollback;
