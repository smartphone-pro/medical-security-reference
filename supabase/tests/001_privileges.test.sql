-- 構造上の前提: API 以外の経路がないこと、関数がバイパス権限を持たないこと
begin;
select plan(13);

-- 1. private / audit のテーブルに利用者ロールの権限が一切ない
select is(
  (select count(*)::int from information_schema.role_table_grants
   where table_schema in ('private', 'audit') and grantee in ('anon', 'authenticated', 'public')),
  0, 'anon / authenticated / PUBLIC は private・audit のテーブルに権限を持たない');

select is(
  (select count(*)::int from pg_tables
   where schemaname in ('private', 'audit') and not rowsecurity),
  0, 'private・audit のすべてのテーブルで RLS が有効');

-- 2. api スキーマにはテーブル・ビューを置かない（関数のみ）
select is(
  (select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'api' and c.relkind in ('r', 'v', 'm', 'p', 'f')),
  0, 'api スキーマにテーブル・ビューが存在しない');

-- 3. api 関数はすべて app_api 所有の SECURITY DEFINER で、search_path が固定されている
select is(
  (select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'api'
     and (pg_get_userbyid(p.proowner) <> 'app_api' or not p.prosecdef
          or not coalesce('search_path=""' = any (p.proconfig), false))),
  0, 'api 関数は app_api 所有・SECURITY DEFINER・search_path 固定');

select ok(
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'api') >= 20,
  'api 関数が定義されている');

-- 4. app_api は RLS をバイパスしない・ログインできない
select ok(not (select rolbypassrls from pg_roles where rolname = 'app_api'), 'app_api は BYPASSRLS を持たない');
select ok(not (select rolcanlogin from pg_roles where rolname = 'app_api'), 'app_api はログインできない');
select ok(not (select rolsuper from pg_roles where rolname = 'app_api'), 'app_api はスーパーユーザーではない');

-- 5. app_api に DELETE 権限はない（記録・ログは削除しない設計）
select is(
  (select count(*)::int from information_schema.role_table_grants
   where grantee = 'app_api' and privilege_type in ('DELETE', 'TRUNCATE')),
  0, 'app_api はどのテーブルにも DELETE / TRUNCATE 権限を持たない');

-- 6. anon は API 関数を実行できない
select is(
  (select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'api' and has_function_privilege('anon', p.oid, 'execute')),
  0, '未ログイン（anon）は API 関数を一つも実行できない');

-- 7. 利用者ロールで直接テーブルを読もうとすると拒否される
set local role authenticated;
select throws_ok('select * from private.patients', '42501', null, 'authenticated は患者テーブルを直接読めない');
select throws_ok('select * from audit.events', '42501', null, 'authenticated は監査ログを直接読めない');
reset role;

-- 8. 鍵の値は API から取得できない
select ok(not has_function_privilege('authenticated', 'private.data_key(int)', 'execute'),
  'authenticated は暗号鍵取得関数を実行できない');

select * from finish();
rollback;
