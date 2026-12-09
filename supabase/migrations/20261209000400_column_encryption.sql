-- 列レベル暗号化と鍵ローテーション
--
-- 設計上の対応方針
--   - 患者の直接識別子（氏名・カナ・住所・電話）と記録本文は、DB 内でも暗号文で保持する
--   - 鍵はリポジトリにも移行ファイルにも置かない。初回適用時に乱数で生成し Supabase Vault に保存する
--   - 鍵は版番号で管理し、ローテーション時は全行を新しい鍵で再暗号化する（docs/key-management.md）
--
-- 守れる範囲 / 守れない範囲（docs/key-management.md に詳述）
--   - 守れる: DB ダンプ・バックアップ・ログ・管理画面での平文露出、テーブルの誤公開
--   - 守れない: postgres 権限そのものの奪取（Vault の復号ビューを読めるため）。これは権限管理と監査で抑止する

create function private.data_key(p_version int) returns text
language sql stable security definer set search_path = ''
as $$
  select ds.decrypted_secret
  from private.data_keys k
  join vault.decrypted_secrets ds on ds.id = k.vault_secret_id
  where k.version = p_version;
$$;
revoke all on function private.data_key from public;

create function private.active_key_version() returns int
language sql stable security definer set search_path = ''
as $$ select k.version from private.data_keys k where k.status = 'active'; $$;
revoke all on function private.active_key_version from public;
grant execute on function private.active_key_version to app_api;

create function private.encrypt_text(p_plain text, p_version int default null) returns bytea
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_key text;
begin
  if p_plain is null then return null; end if;
  v_key := private.data_key(coalesce(p_version, private.active_key_version()));
  if v_key is null then raise exception 'data key not available'; end if;
  -- OpenPGP 対称暗号（AES-256、改ざん検知用 MDC 付き）。圧縮は長さからの推測を避けるため無効
  return extensions.pgp_sym_encrypt(p_plain, v_key, 'cipher-algo=aes256, compress-algo=0, s2k-mode=3');
end;
$$;
revoke all on function private.encrypt_text from public;
grant execute on function private.encrypt_text to app_api;

create function private.decrypt_text(p_cipher bytea, p_version int) returns text
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_key text;
begin
  if p_cipher is null then return null; end if;
  v_key := private.data_key(p_version);
  if v_key is null then raise exception 'data key version % not available', p_version; end if;
  return extensions.pgp_sym_decrypt(p_cipher, v_key);
end;
$$;
revoke all on function private.decrypt_text from public;
grant execute on function private.decrypt_text to app_api;

-- 新しい鍵を生成して有効化する（初回もこの関数で作る）
create function private.create_data_key() returns int
language plpgsql security definer set search_path = ''
as $$
declare
  v_version int;
  v_secret_id uuid;
begin
  select coalesce(max(version), 0) + 1 into v_version from private.data_keys;
  v_secret_id := vault.create_secret(
    encode(extensions.gen_random_bytes(32), 'hex'),
    'medical_data_key_v' || v_version,
    'column encryption key (see docs/key-management.md)'
  );
  update private.data_keys set status = 'retired', retired_at = now() where status = 'active';
  insert into private.data_keys (version, vault_secret_id, status) values (v_version, v_secret_id, 'active');
  return v_version;
end;
$$;
revoke all on function private.create_data_key from public;

-- 記録の版は不変。鍵ローテーションによる再暗号化だけを例外として許す
create function private.record_versions_guard() returns trigger
language plpgsql set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'record versions cannot be deleted' using errcode = 'insufficient_privilege';
  end if;
  -- 例外は鍵ローテーション関数（所有者 postgres として実行）の中だけ
  if coalesce(current_setting('app.key_rotation', true), '') = 'on'
     and current_user = 'postgres'
     and (to_jsonb(new) - 'body_enc' - 'key_version') = (to_jsonb(old) - 'body_enc' - 'key_version') then
    return new;
  end if;
  raise exception 'record versions are immutable; add a new version instead'
    using errcode = 'insufficient_privilege';
end;
$$;
create trigger record_versions_guard before update or delete on private.record_versions
  for each row execute function private.record_versions_guard();

-- 鍵ローテーション: 新しい鍵を作り、全データを再暗号化し、旧鍵を retired にする
create function private.rotate_data_key() returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_new int;
  v_patients int;
  v_versions int;
begin
  perform pg_advisory_xact_lock(hashtext('private.rotate_data_key'));
  v_new := private.create_data_key();
  perform set_config('app.key_rotation', 'on', true);

  -- 再暗号化の1行ごとの監査記録は抑止し（private.audit_row_change 参照）、最後に要約を1件残す

  update private.patients p set
    name_enc      = private.encrypt_text(private.decrypt_text(p.name_enc, p.key_version), v_new),
    name_kana_enc = private.encrypt_text(private.decrypt_text(p.name_kana_enc, p.key_version), v_new),
    address_enc   = private.encrypt_text(private.decrypt_text(p.address_enc, p.key_version), v_new),
    phone_enc     = private.encrypt_text(private.decrypt_text(p.phone_enc, p.key_version), v_new),
    key_version   = v_new
  where p.key_version <> v_new;
  get diagnostics v_patients = row_count;

  update private.record_versions v set
    body_enc    = private.encrypt_text(private.decrypt_text(v.body_enc, v.key_version), v_new),
    key_version = v_new
  where v.key_version <> v_new;
  get diagnostics v_versions = row_count;

  perform set_config('app.key_rotation', 'off', true);

  perform private.log_event(
    p_action := 'data_keys.rotated',
    p_target_table := 'data_keys',
    p_target_id := v_new::text,
    p_detail := jsonb_build_object('new_version', v_new, 'patients', v_patients, 'record_versions', v_versions),
    p_access_path := 'system'
  );
  return jsonb_build_object('new_version', v_new, 'patients', v_patients, 'record_versions', v_versions);
end;
$$;
revoke all on function private.rotate_data_key from public;

-- 初回の鍵を生成（値は乱数。リポジトリには含まれない）
select private.create_data_key() where not exists (select 1 from private.data_keys);
