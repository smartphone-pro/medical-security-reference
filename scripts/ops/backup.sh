#!/usr/bin/env bash
# 暗号化バックアップを1世代作成し、古い世代を削除する。
#
#   BACKUP_PASSPHRASE_FILE=~/.msr/backup.pass scripts/ops/backup.sh
#
# 作成物（backups/<UTC時刻>/）:
#   db.dump.enc          … pg_dump（カスタム形式）を AES-256-GCM で暗号化したもの。平文はディスクに書かない
#   audit-events.jsonl.enc … 監査ログ（ハッシュチェーン）の書き出し。DB とは独立に検証できる
#   manifest.json        … 作成時刻・件数・監査ログの最新（末尾）の行のハッシュ・各ファイルの SHA-256（個人情報は含まない）
#
# 作成中は backups/.partial-<時刻>/ に書き、検証まで終わってから世代ディレクトリに改名する。
# 失敗した世代は残さず、保持世代数の計算にも入れない（失敗が続いても正常な世代が押し出されない）。
#
# 環境変数: BACKUP_DIR（既定 backups）、BACKUP_KEEP（保持世代数。既定 7、最小 3）、DB_MODE（lib.sh 参照）
#   AUDIT_ANCHOR_LEDGER … 監査ログのアンカー台帳（バックアップとは別の場所に置くファイル）。指定すると、
#                         過去に記録したアンカーとの一致を確認し、成功時に今回のチェックポイントを追記する
# 列暗号化の鍵は DB の外（Vault のルートキー）に依存するため、鍵の退避は key-escrow.sh で別に行う。
source "$(dirname "$0")/lib.sh"

require_secret_file "${BACKUP_PASSPHRASE_FILE:-}" BACKUP_PASSPHRASE_FILE
export CRYPT_PASSPHRASE_FILE="$BACKUP_PASSPHRASE_FILE"
BACKUP_DIR="${BACKUP_DIR:-$ROOT/backups}"
KEEP="${BACKUP_KEEP:-7}"
[ "$KEEP" -ge 3 ] || die "BACKUP_KEEP は 3 以上にしてください（3世代以上の保持）"

ts="$(date -u +%Y%m%dT%H%M%SZ)"
final="$BACKUP_DIR/$ts"
dir="$BACKUP_DIR/.partial-$ts"
umask 077
mkdir -p "$BACKUP_DIR"
# 強制終了などで残った作成途中のディレクトリ（1日以上前）を片付ける
find "$BACKUP_DIR" -maxdepth 1 -type d -name '.partial-*' -mmin +1440 -exec rm -rf -- {} + 2>/dev/null || true
mkdir "$dir"
trap '[ -n "${dir:-}" ] && rm -rf -- "$dir"' EXIT
started=$(date +%s)

info "チェックポイントを記録（監査ログの最新の行のハッシュを DB に残す）"
checkpoint="$(psql_at -c "select json_build_object('seq', seq, 'row_hash', encode(row_hash, 'hex'))
                         from audit.create_checkpoint('backup:${ts}')")"

info "件数を記録"
counts="$(psql_at -c "$(counts_sql)")"
schema_version="$(psql_at -c "select max(version) from supabase_migrations.schema_migrations")"

info "DB をダンプして暗号化"
db_exec pg_dump --format=custom --compress=6 | crypt encrypt "$dir/db.dump.enc"

info "監査ログを書き出して暗号化"
psql_at -c "select json_build_object('seq', seq, 'canonical', canonical,
                                     'prev_hash', encode(prev_hash, 'hex'), 'row_hash', encode(row_hash, 'hex'))
            from audit.events order by seq" | crypt encrypt "$dir/audit-events.jsonl.enc"

info "暗号化ファイルの検証（復号できるか）"
crypt verify "$dir/db.dump.enc"
crypt verify "$dir/audit-events.jsonl.enc"

cat > "$dir/manifest.json" <<JSON
{
  "format": 1,
  "created_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "db_mode": "$DB_MODE",
  "schema_version": "$schema_version",
  "duration_seconds": $(( $(date +%s) - started )),
  "audit_checkpoint": $checkpoint,
  "counts": $counts,
  "files": {
    "db.dump.enc": { "sha256": "$(sha256_of "$dir/db.dump.enc")", "bytes": $(wc -c < "$dir/db.dump.enc" | tr -d ' ') },
    "audit-events.jsonl.enc": { "sha256": "$(sha256_of "$dir/audit-events.jsonl.enc")", "bytes": $(wc -c < "$dir/audit-events.jsonl.enc" | tr -d ' ') }
  }
}
JSON

info "監査ログの書き出しを DB と独立に検証"
ledger_args=()
if [ -n "${AUDIT_ANCHOR_LEDGER:-}" ]; then ledger_args=(--ledger "$AUDIT_ANCHOR_LEDGER"); fi
CRYPT_PASSPHRASE_FILE="$BACKUP_PASSPHRASE_FILE" node "$ROOT/scripts/ops/verify-audit-export.mjs" "$dir" ${ledger_args[@]+"${ledger_args[@]}"}

mv -- "$dir" "$final"
dir=""
if [ -n "${AUDIT_ANCHOR_LEDGER:-}" ]; then
  cp_seq="$(node -e 'const m=require(process.argv[1]); console.log(`${m.audit_checkpoint.seq}:${m.audit_checkpoint.row_hash}`)' "$final/manifest.json")"
  echo "$ts $cp_seq $(sha256_of "$final/manifest.json")" >> "$AUDIT_ANCHOR_LEDGER"
  info "アンカー台帳に追記: $AUDIT_ANCHOR_LEDGER（この台帳はバックアップと別の場所で保管する）"
fi

info "古い世代を削除（保持 ${KEEP} 世代。manifest.json がある完成した世代だけを数える）"
gens=()
while IFS= read -r g; do
  [ -f "$g/manifest.json" ] && gens+=("$g")
done < <(ls -1d "$BACKUP_DIR"/[0-9]*T[0-9]*Z 2>/dev/null | sort)
for (( i = 0; i < ${#gens[@]} - KEEP; i++ )); do
  rm -rf -- "${gens[$i]}"; info "削除: $(basename "${gens[$i]}")"
done

echo "$final"
echo "manifest.json の SHA-256（台帳に記録してください）: $(sha256_of "$final/manifest.json")" >&2
