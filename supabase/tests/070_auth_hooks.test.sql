-- ログイン試行の回数制限と記録（Supabase Auth のフック関数を直接呼んで検証）
begin;
select plan(8);
select tests.setup_world();

create function pg_temp.attempt(p_key text, p_valid boolean) returns text language sql as $$
  select private.hook_password_verification_attempt(
    jsonb_build_object('user_id', tests.id(p_key), 'valid', p_valid)) ->> 'decision';
$$;

select is(pg_temp.attempt('doc_a', true), 'continue', '正しいパスワードはそのまま通す');
select is(pg_temp.attempt('doc_a', false), 'continue', '失敗1回目は通常のエラー（Auth 側で拒否）');
select pg_temp.attempt('doc_a', false);
select pg_temp.attempt('doc_a', false);
select pg_temp.attempt('doc_a', false);
select pg_temp.attempt('doc_a', false);
select is(pg_temp.attempt('doc_a', true), 'reject', '15分以内に5回失敗すると、正しいパスワードでも拒否する');
select is(pg_temp.attempt('nurse_a', true), 'continue', 'ロックは利用者ごと');

-- 15分経過後は解除
update private.auth_attempts set at = at - interval '16 minutes' where user_id = tests.id('doc_a');
select is(pg_temp.attempt('doc_a', true), 'continue', '15分経過するとロックが解除される');

select is(
  (select count(*)::int from audit.events where action = 'auth.password_failure' and actor_id = tests.id('doc_a')),
  5, 'ログイン失敗が監査ログに記録される');
select ok(exists (select 1 from audit.events where action = 'auth.password_locked' and actor_id = tests.id('doc_a')),
  'ロックの発生が記録される');

-- MFA も同様
select is(private.hook_mfa_verification_attempt(jsonb_build_object('user_id', tests.id('doc_a'), 'valid', true)) ->> 'decision',
  'continue', 'MFA 検証フックも動作する');

select * from finish();
rollback;
