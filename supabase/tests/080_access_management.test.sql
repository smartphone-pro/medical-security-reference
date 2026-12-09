-- 権限の付与・取消・棚卸し、退職時の無効化
begin;
select plan(15);
select tests.setup_world();
select tests.create_staff('new_nurse', 'nurse');
select tests.create_staff('it_staff', 'it');

select tests.login_as('admin_a');
select throws_ok(format($$select api.grant_role(%L, %L, 'auditor', %L)$$, tests.id('admin_a'), tests.id('fac_a'), tests.id('doc_a')),
  '22023', 'self_grant_forbidden', '自分自身には権限を付与できない');
select throws_ok(format($$select api.grant_role(%L, %L, 'nurse', %L)$$, tests.id('new_nurse'), tests.id('fac_a'), tests.id('admin_a')),
  '22023', 'requester_must_differ', '申請者と承認者は別の人でなければならない');
select throws_ok(format($$select api.grant_role(%L, %L, 'doctor', %L)$$, tests.id('new_nurse'), tests.id('fac_a'), tests.id('nurse_a')),
  '22023', 'qualification_mismatch', '資格と合わない役割は付与できない（看護師に医師の役割）');
select lives_ok(format($$select api.grant_role(%L, %L, 'nurse', %L, now() + interval '90 days')$$,
                       tests.id('new_nurse'), tests.id('fac_a'), tests.id('nurse_a')),
  '申請者を指定して期限付きで付与できる');
select throws_ok(format($$select api.grant_role(%L, %L, 'nurse', %L)$$, tests.id('new_nurse'), tests.id('fac_b'), tests.id('nurse_a')),
  '42501', 'forbidden', '他事業所の権限は付与できない');
reset role;

select is((select approved_by from private.role_assignments where staff_id = tests.id('new_nurse')), tests.id('admin_a'),
  '承認者が記録される');
select is((select requested_by from private.role_assignments where staff_id = tests.id('new_nurse')), tests.id('nurse_a'),
  '申請者が記録される');

-- 職務分掌: 監査担当に管理者権限を重ねられない
select tests.grant_role('it_staff', 'fac_a', 'auditor');
select tests.login_as('admin_a');
select throws_ok(format($$select api.grant_role(%L, %L, 'admin', %L)$$, tests.id('it_staff'), tests.id('fac_a'), tests.id('doc_a')),
  '22023', 'segregation_of_duties', '同じ事業所で監査担当と管理者を兼務させられない');

-- 棚卸し
select ok(jsonb_array_length(api.access_review(tests.id('fac_a'))) >= 7, '棚卸しレポートで有効な権限が一覧できる');
select ok(exists (select 1 from jsonb_array_elements(api.access_review(tests.id('fac_a'))) x
                  where x ->> 'staff_id' = tests.id('doc_a')::text and x -> 'flags' ? 'unused_90_days') is false,
  '付与直後の権限は長期未使用として検出されない');
reset role;

-- 退職
select tests.grant_role('nurse_a', 'fac_b', 'nurse');
select tests.login_as('admin_a');
select throws_ok(format($$select api.deactivate_staff(%L, '退職')$$, tests.id('nurse_a')), '22023', 'other_facility_roles',
  '他の事業所で有効な権限を持つ職員は、自事業所の管理者だけでは無効化できない');
select lives_ok(format($$select api.deactivate_staff(%L, '退職')$$, tests.id('doc2_a')), '職員を無効化できる');
reset role;
select is((select count(*)::int from private.role_assignments where staff_id = tests.id('doc2_a') and revoked_at is null), 0,
  '無効化すると全事業所の権限が取り消される');
select is((select banned_until from auth.users where id = tests.id('doc2_a')), 'infinity'::timestamptz,
  '無効化するとログインも停止される');

-- 取消は記録される
select ok(exists (select 1 from audit.events where action = 'role_assignments.update' and target_table = 'role_assignments'
                  and detail -> 'changed_columns' ? 'revoked_at'), '権限の取消が監査ログに記録される');

select * from finish();
rollback;
