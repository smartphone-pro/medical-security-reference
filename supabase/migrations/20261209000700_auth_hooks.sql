-- 認証フック（Supabase Auth のパスワード検証・MFA 検証の直後に呼ばれる）
--
-- 設計上の対応方針
--   - 一定回数認証に失敗したら一定時間ログインできなくする（システム運用編 14章 遵守事項⑥(6)）
--       パスワード: 15分以内に5回失敗 → 15分ロック
--       MFA（TOTP）: 15分以内に5回失敗 → 15分ロック
--   - ログイン成功・失敗・ロックを監査ログに記録する（パスワード・コードそのものは受け取らない）
--   - ホスティング環境でこのフックを使えるプランかは要確認（docs/auth-policy.md の確認事項）

alter table private.auth_attempts add column outcome text not null default 'accepted'
  check (outcome in ('accepted', 'failed', 'locked'));

create function private.auth_attempt(p_user_id uuid, p_factor text, p_valid boolean) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  c_window constant interval := interval '15 minutes';
  c_max_failures constant int := 5;
  v_last_ok timestamptz;
  v_failures int;
  v_outcome text;
begin
  -- 同一利用者の同時試行を直列化
  perform pg_advisory_xact_lock(hashtext('auth_attempt:' || p_user_id::text || ':' || p_factor));

  select max(a.at) into v_last_ok from private.auth_attempts a
  where a.user_id = p_user_id and a.factor = p_factor and a.outcome = 'accepted' and a.valid;

  select count(*) into v_failures from private.auth_attempts a
  where a.user_id = p_user_id and a.factor = p_factor and a.outcome in ('failed', 'locked')
    and a.at > now() - c_window and a.at > coalesce(v_last_ok, '-infinity');

  v_outcome := case
    when v_failures >= c_max_failures then 'locked'
    when p_valid then 'accepted'
    else 'failed'
  end;

  insert into private.auth_attempts (user_id, factor, valid, outcome)
  values (p_user_id, p_factor, p_valid, v_outcome);

  perform private.log_event(
    p_action := 'auth.' || p_factor || '_' || case v_outcome when 'accepted' then 'success'
                                                             when 'failed' then 'failure' else 'locked' end,
    p_target_table := 'users',
    p_target_id := p_user_id::text,
    p_detail := jsonb_build_object('recent_failures', v_failures + case when v_outcome = 'accepted' then 0 else 1 end),
    p_access_path := 'auth',
    p_actor_id := p_user_id
  );

  if v_outcome = 'locked' then
    -- 利用者への文言は理由を特定させない
    return jsonb_build_object('decision', 'reject',
                              'message', 'ログインできません。しばらく時間をおいてから再度お試しください。');
  end if;
  return jsonb_build_object('decision', 'continue');
end;
$$;
revoke all on function private.auth_attempt from public;

create function private.hook_password_verification_attempt(event jsonb) returns jsonb
language sql security definer set search_path = ''
as $$
  select private.auth_attempt((event ->> 'user_id')::uuid, 'password', (event ->> 'valid')::boolean);
$$;

create function private.hook_mfa_verification_attempt(event jsonb) returns jsonb
language sql security definer set search_path = ''
as $$
  select private.auth_attempt((event ->> 'user_id')::uuid, 'mfa', (event ->> 'valid')::boolean);
$$;

grant usage on schema private to supabase_auth_admin;
revoke all on function private.hook_password_verification_attempt, private.hook_mfa_verification_attempt
  from public, anon, authenticated;
grant execute on function private.hook_password_verification_attempt, private.hook_mfa_verification_attempt
  to supabase_auth_admin;
