#!/usr/bin/env bash
# 列暗号化のデータ鍵（全バージョン）を、バックアップとは別のパスフレーズで暗号化して退避する。
#
#   ESCROW_PASSPHRASE_FILE=~/.msr/escrow.pass BACKUP_PASSPHRASE_FILE=~/.msr/backup.pass scripts/ops/key-escrow.sh
#
# なぜ必要か: データ鍵は Vault に保存され、Vault の暗号化はプロジェクト固有のルートキーに依存する。
# 別のプロジェクト・別の環境へ DB ダンプを戻すと、Vault の中身は復号できない。
# そのため鍵をバックアップとは別経路（別パスフレーズ・別の保管者・別の保管場所）で退避しておく。
# 鍵の生成・ローテーション（private.rotate_data_key）のたびに実行する。
#
# 出力: backups/key-escrow/<UTC時刻>.keys.enc と同名の .json（鍵の版と作成日時のみ。鍵の値は含まない）
source "$(dirname "$0")/lib.sh"

require_secret_file "${ESCROW_PASSPHRASE_FILE:-}" ESCROW_PASSPHRASE_FILE
if [ -n "${BACKUP_PASSPHRASE_FILE:-}" ] && cmp -s "$ESCROW_PASSPHRASE_FILE" "$BACKUP_PASSPHRASE_FILE"; then
  die "鍵退避のパスフレーズはバックアップ用と別にしてください"
fi
export CRYPT_PASSPHRASE_FILE="$ESCROW_PASSPHRASE_FILE"

out_dir="${BACKUP_DIR:-$ROOT/backups}/key-escrow"
umask 077
mkdir -p "$out_dir"
ts="$(date -u +%Y%m%dT%H%M%SZ)"

info "データ鍵を退避（値は標準出力を経由して直接暗号化し、平文をファイルに残さない）"
psql_at -c "select json_build_object('version', k.version, 'status', k.status, 'created_at', k.created_at,
                                     'key', ds.decrypted_secret)
            from private.data_keys k join vault.decrypted_secrets ds on ds.id = k.vault_secret_id
            order by k.version" | crypt encrypt "$out_dir/$ts.keys.enc"
crypt verify "$out_dir/$ts.keys.enc"

psql_at -c "select json_build_object('created_at', now(), 'sha256', '$(sha256_of "$out_dir/$ts.keys.enc")',
                                     'versions', json_agg(json_build_object('version', version, 'status', status) order by version))
            from private.data_keys" > "$out_dir/$ts.json"
info "退避しました: $out_dir/$ts.keys.enc（保管者・保管場所をバックアップとは分けてください）"
