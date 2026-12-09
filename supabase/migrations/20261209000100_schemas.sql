-- スキーマ分離
--   api     : PostgREST に公開する唯一のスキーマ。RPC 関数のみを置き、テーブルは置かない
--   private : テーブルと内部関数。API からは見えない
--   audit   : 監査ログ。追記のみ
create schema if not exists api;
create schema if not exists private;
create schema if not exists audit;

revoke all on schema private from public, anon, authenticated;
revoke all on schema audit from public, anon, authenticated;
revoke all on schema api from public, anon;
grant usage on schema api to authenticated;

-- 既定権限: 新しい関数を誰でも実行できる PostgreSQL の既定を止める
alter default privileges revoke execute on functions from public;
alter default privileges in schema api revoke execute on functions from public, anon;
alter default privileges in schema private revoke all on tables from public, anon, authenticated;
alter default privileges in schema audit revoke all on tables from public, anon, authenticated;

create extension if not exists pgcrypto with schema extensions;
