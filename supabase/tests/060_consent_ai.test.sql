-- 同意管理と外部AI連携の記録（内容を残さない）
begin;
select plan(17);
select tests.setup_world();

select tests.login_as('doc_a');
select api.create_record(tests.id('pat_a'), 'progress_note', 'AI要約対象の記録（架空）');
reset role;
insert into tests.world select 'rec_a', r.id from private.records r where r.patient_id = tests.id('pat_a');

-- ---------- AI 連携の関数は API サーバー経由でのみ（PostgREST の直接呼び出しで AI ガードを迂回させない） ----------
select tests.login_as('doc_a');
select throws_ok(format('select api.get_ai_context(%L)', tests.id('rec_a')), '22023', 'worker_only',
  '利用者のトークンだけでは AI 送信用の材料を取り出せない（ブラウザからの直接呼び出しを拒否）');
select tests.as_worker('wrong-key-wrong-key-wrong-key-wrong-key');
select throws_ok(format('select api.get_ai_context(%L)', tests.id('rec_a')), '22023', 'worker_only',
  'API サーバーの鍵が一致しなければ拒否される');
reset role;
select tests.as_worker();

-- ---------- 同意がなければ外部AIに送れない ----------
select tests.login_as('doc_a');
select throws_ok(format('select api.get_ai_context(%L)', tests.id('rec_a')), '22023', 'consent_required',
  '外部AI処理の同意がない患者の情報は送信用に取り出せない');
reset role;

select tests.login_as('clerk_a');
select lives_ok(format($$select api.record_consent(%L, 'external_ai_processing', true, 'written', '説明文書で同意取得')$$,
                       tests.id('pat_a')), '事務職が同意を記録できる');
select is(api.list_consents(tests.id('pat_a')) -> 0 ->> 'granted', 'true', '現在の同意状態を参照できる');
reset role;

select tests.login_as('nurse_a');
select throws_ok(format('select api.get_ai_context(%L)', tests.id('rec_a')), '42501', 'forbidden',
  '外部AIへの送信は医師のみ');
reset role;

select tests.login_as('doc_a');
select is(api.get_ai_context(tests.id('rec_a')) -> 'identifiers' ->> 'name', '架空 太郎',
  'マスキング用に既知の識別子が API サーバーへ渡される');

-- ---------- 送信記録 ----------
select throws_ok(format($$select api.log_ai_request(%L, 'vertex', 'gemini-x', 'us-central1', repeat('a', 64), 100, '{}', 'sent')$$,
                        tests.id('rec_a')),
  '23514', null, '国外リージョンへの送信は記録段階でも拒否される（DB制約）');
select throws_ok(format($$select api.log_ai_request(%L, 'vertex', 'gemini-x', 'asia-northeast1', repeat('a', 64), 100,
                                                    '{"note": "架空 太郎"}', 'sent')$$, tests.id('rec_a')),
  '23514', null, 'マスキング件数の欄に文字列（内容）は保存できない');
select lives_ok(format($$select api.log_ai_request(%L, 'vertex', 'gemini-x', 'asia-northeast1', repeat('a', 64), 100,
                                                   '{"person_name": 2, "phone": 1}', 'sent')$$, tests.id('rec_a')),
  '国内リージョン・件数のみのメタデータは記録できる');
reset role;
insert into tests.world select 'ai_req', a.id from private.ai_requests a where a.record_id = tests.id('rec_a');

select is(
  (select count(*)::int from information_schema.columns
   where table_schema = 'private' and table_name = 'ai_requests'
     and column_name ~ '(prompt|body|content|output_text|response)'),
  0, '送信記録テーブルに本文・プロンプト・出力を保存する列が存在しない');

-- ---------- AI 出力は下書きとしてのみ保存、確定は医師の確認後 ----------
select tests.login_as('doc_a');
select throws_ok(format($$select api.save_ai_draft(%L, '要約（架空）')$$, tests.id('ai_req')), '42501', 'forbidden',
  '完了していない要求の出力は保存できない');
select lives_ok(format($$select api.complete_ai_request(%L, 'succeeded', 50, 1200)$$, tests.id('ai_req')),
  '完了を記録できる');
select lives_ok(format($$select api.save_ai_draft(%L, 'AIによる要約の下書き（架空）')$$, tests.id('ai_req')),
  'AI の出力は下書きとして保存される');
reset role;

select is((select r.status::text from private.records r join private.record_versions v on v.record_id = r.id
           where v.ai_request_id = tests.id('ai_req')), 'draft', 'AI の出力は未確定（要確認）の状態で保存される');
select is((select v.source from private.record_versions v where v.ai_request_id = tests.id('ai_req')), 'ai',
  '版に AI 由来であることが記録される');

-- 鍵がなければ完了の記録（偽装）もできない
select set_config('request.headers', '', true);
select tests.login_as('doc_a');
select throws_ok(format($$select api.complete_ai_request(%L, 'failed')$$, tests.id('ai_req')), '22023', 'worker_only',
  'API サーバーを経由しない送信記録の書き換えは拒否される');
reset role;

select * from finish();
rollback;
