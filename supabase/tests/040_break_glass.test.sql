-- 緊急時アクセス（ブレークグラス）: 理由必須・時間制限・読み取りのみ・事後レビュー
begin;
select plan(17);
select tests.setup_world();
select tests.create_staff('auditor_b', 'auditor');
select tests.grant_role('auditor_b', 'fac_b', 'auditor');

-- 事業所Bの患者に記録を用意
select tests.login_as('doc_b');
select api.create_record(tests.id('pat_b'), 'progress_note', '事業所Bの記録（架空）');
reset role;
insert into tests.world select 'rec_b', r.id from private.records r where r.patient_id = tests.id('pat_b');

select tests.login_as('doc_a');
select throws_ok(format('select api.list_records(%L)', tests.id('pat_b')), '42501', 'forbidden',
  '通常経路では他事業所の記録を読めない');
select throws_ok(format($$select api.start_break_glass(%L, '急変')$$, tests.id('pat_b')),
  '22023', 'reason_too_short', '理由が短すぎると開始できない');
select throws_ok(format($$select api.start_break_glass(%L, '救急搬送された患者の既往歴とアレルギーの確認のため')$$,
                        tests.id('pat_a')),
  '22023', 'not_needed', '通常経路で見られる患者には使えない');
select lives_ok(format($$select api.start_break_glass(%L, '救急搬送された患者の既往歴とアレルギーの確認のため')$$,
                       tests.id('pat_b')),
  '理由を入力すれば緊急時アクセスを開始できる');
select is(jsonb_array_length(api.list_records(tests.id('pat_b'))), 1, '緊急時アクセス中は記録を読める');
select is(api.get_patient(tests.id('pat_b')) ->> 'access_path', 'break_glass', '取得結果にも緊急時経路と表示される');
select throws_ok(format($$select api.create_record(%L, 'progress_note', '書き込み')$$, tests.id('pat_b')),
  '42501', 'forbidden', '緊急時アクセスでは書き込みできない（読み取りのみ）');
select tests.as_worker();
select throws_ok(format('select api.get_ai_context(%L)', tests.id('rec_b')),
  '42501', 'forbidden', '緊急時アクセスでは外部AIへの送信もできない');
reset role;

select is(
  (select count(*)::int from audit.events e
   where e.actor_id = tests.id('doc_a') and e.patient_id = tests.id('pat_b') and e.access_path = 'break_glass'),
  3, '緊急時アクセスの開始と閲覧（2件）が「break_glass」経路として記録される');

-- ---------- 事後レビュー ----------
select tests.login_as('auditor_a');
select throws_ok(format('select api.list_break_glass_reviews(%L)', tests.id('fac_b')), '42501', 'forbidden',
  '他事業所の監査担当はレビューできない');
reset role;

insert into tests.world select 'bg_session', b.id from private.break_glass_sessions b where b.staff_id = tests.id('doc_a');
select tests.login_as('auditor_b');
select is(jsonb_array_length(api.list_break_glass_reviews(tests.id('fac_b'))), 1,
  '患者の所属事業所の監査担当に未レビューとして表示される');
select is((api.list_break_glass_reviews(tests.id('fac_b')) -> 0 ->> 'events')::int, 3,
  'セッション中の閲覧件数が分かる');
select lives_ok(
  format($$select api.review_break_glass(%L, 'justified', '救急外来の記録と一致')$$,
         tests.id('bg_session')),
  '監査担当がレビュー結果を記録できる');
select is(jsonb_array_length(api.list_break_glass_reviews(tests.id('fac_b'))), 0, 'レビュー済みは未処理一覧から消える');
reset role;

-- 期限切れ
update private.break_glass_sessions set started_at = now() - interval '40 minutes', expires_at = now() - interval '10 minutes'
where staff_id = tests.id('doc_a');
select tests.login_as('doc_a');
select throws_ok(format('select api.list_records(%L)', tests.id('pat_b')), '42501', 'forbidden',
  '期限（30分）を過ぎると読めなくなる');
reset role;

-- 回数制限: 24時間に3回まで（期限切れの1回に加えて2回分を用意する）
insert into private.break_glass_sessions (staff_id, patient_id, facility_id, reason, started_at, expires_at)
select tests.id('doc_a'), tests.id('pat_b'), tests.id('fac_b'), '回数制限の確認のための十分に長い理由の文字列',
       now() - (n || ' hours')::interval, now() - (n || ' hours')::interval + interval '30 minutes'
from generate_series(2, 3) n;
select tests.login_as('doc_a');
select throws_ok(format($$select api.start_break_glass(%L, '救急搬送された患者の既往歴とアレルギーの確認のため')$$,
                        tests.id('pat_b')),
  '22023', 'limit_exceeded', '24時間に3回を超える緊急時アクセスは申請できない');
reset role;

-- 期限の上限は DB の制約でも 60 分
select throws_ok(
  format($$insert into private.break_glass_sessions (staff_id, patient_id, facility_id, reason, expires_at)
           values (%L, %L, %L, '制約確認のための十分に長い理由の文字列', now() + interval '2 hours')$$,
         tests.id('doc_a'), tests.id('pat_b'), tests.id('fac_b')),
  '23514', null, '有効期限は最大60分（DB制約）');

select * from finish();
rollback;
