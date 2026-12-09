#!/usr/bin/env bash
# 復元訓練（ローカル専用）。バックアップから別名の DB に復元し、整合性を確認して結果を記録する。
#
#   BACKUP_PASSPHRASE_FILE=~/.msr/backup.pass ESCROW_PASSPHRASE_FILE=~/.msr/escrow.pass \
#     scripts/ops/restore-drill.sh [backups/<世代>]      … 省略時は最新の世代
#
# 確認すること:
#   1. ファイルの SHA-256 が manifest と一致する（取り違え・破損の検出）
#   2. 暗号文の認証タグが正しい（改ざんの検出）。検証が通るまで中身を DB に流さない
#      監査ログの書き出しも DB を使わずに検証する（AUDIT_ANCHOR_LEDGER があれば台帳のアンカーとも照合）
#   3. 復元が完了する（所要時間を RTO の実測値として記録）
#   4. 復元先で audit.verify_chain() が成功し、manifest のチェックポイントのハッシュが一致する
#   5. 各テーブルの件数が manifest 以上（追記のみのため、ダンプ中の追加分だけ増えることがある）
#   6. 退避した鍵（key-escrow）だけで、復元したデータの暗号化列を復号できる（Vault に依存しない復元経路の確認）
# 結果は <世代>/restore-drill-<UTC時刻>.md に残す。訓練用 DB は最後に削除する。
source "$(dirname "$0")/lib.sh"
[ "$DB_MODE" = local ] || die "復元訓練はローカル環境でのみ実行します（本番の手順は docs/backup-restore.md）"

require_secret_file "${BACKUP_PASSPHRASE_FILE:-}" BACKUP_PASSPHRASE_FILE
BACKUP_DIR="${BACKUP_DIR:-$ROOT/backups}"
dir="${1:-$(ls -1d "$BACKUP_DIR"/[0-9]*T[0-9]*Z | sort | tail -1)}"
manifest="$dir/manifest.json"
[ -f "$manifest" ] || die "manifest.json がありません: $dir"

# manifest.json から値を取り出す（例: mjson files.db.dump.enc.sha256 は使えないため、ファイル名は個別に扱う）
mjson() {
  node -e '
    const m = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const v = process.argv.slice(2).reduce((o, k) => (o == null ? o : o[k]), m);
    process.stdout.write(typeof v === "object" ? JSON.stringify(v) : String(v));
  ' "$manifest" "$@"
}

drill_db="restore_drill_$(date -u +%Y%m%d%H%M%S)"
admin_psql() { docker exec -i "$DB_CONTAINER" psql -X -q -U supabase_admin -v ON_ERROR_STOP=1 -At "$@"; }
drill_psql() { admin_psql -d "$drill_db" "$@"; }
cleanup() { admin_psql -d postgres -c "drop database if exists ${drill_db} with (force)" >/dev/null 2>&1 || true; }
trap cleanup EXIT

failed=0
results=()
pass() { results+=("| OK | $1 | $2 |"); info "OK: $1 — $2"; }
ng() { results+=("| NG | $1 | $2 |"); info "NG: $1 — $2"; failed=1; }

info "1. SHA-256 の照合"
for f in db.dump.enc audit-events.jsonl.enc; do
  if [ "$(sha256_of "$dir/$f")" = "$(mjson files "$f" sha256)" ]; then pass "SHA-256 一致" "$f"; else ng "SHA-256 不一致" "$f"; fi
done
[ "$failed" = 0 ] || die "ファイルが manifest と一致しないため中止します"

info "2. 認証タグの検証（通るまで DB に流さない）"
export CRYPT_PASSPHRASE_FILE="$BACKUP_PASSPHRASE_FILE"
crypt verify "$dir/db.dump.enc" || die "認証タグが一致しません"
pass "暗号文の完全性" "db.dump.enc の認証タグ"
ledger_args=()
if [ -n "${AUDIT_ANCHOR_LEDGER:-}" ]; then ledger_args=(--ledger "$AUDIT_ANCHOR_LEDGER"); fi
CRYPT_PASSPHRASE_FILE="$BACKUP_PASSPHRASE_FILE" node "$ROOT/scripts/ops/verify-audit-export.mjs" "$dir" ${ledger_args[@]+"${ledger_args[@]}"} \
  && pass "監査ログの書き出し" "DB を使わないハッシュチェーン検証" || ng "監査ログの書き出し" "verify-audit-export.mjs が失敗"

info "3. 復元（${drill_db}）"
t0=$(date +%s)
admin_psql -d postgres -c "create database ${drill_db}"
crypt decrypt "$dir/db.dump.enc" | docker exec -i "$DB_CONTAINER" pg_restore -U supabase_admin -d "$drill_db" --exit-on-error
rto=$(( $(date +%s) - t0 ))
pass "復元完了" "所要 ${rto} 秒（暗号化ダンプ $(mjson files db.dump.enc bytes) バイト）"

info "4. 監査ログ（復元先）"
chain="$(drill_psql -c "select ok::text || ' ' || checked::text || ' ' || coalesce(problem, '-') from audit.verify_chain()")"
read -r chain_ok chain_n chain_problem <<< "$chain"
if [ "$chain_ok" = true ]; then pass "audit.verify_chain()" "改ざんなし（${chain_n} 件）"; else ng "audit.verify_chain()" "${chain_problem}"; fi
cp_seq="$(mjson audit_checkpoint seq)"
got="$(drill_psql -c "select encode(row_hash, 'hex') from audit.events where seq = ${cp_seq}")"
if [ "$got" = "$(mjson audit_checkpoint row_hash)" ]; then pass "チェックポイント" "seq ${cp_seq} のハッシュ一致"; else ng "チェックポイント" "seq ${cp_seq} 不一致"; fi

info "5. 件数"
restored="$(drill_psql -c "$(counts_sql)")"
short="$(node -e '
  const [want, got] = process.argv.slice(1).map((s) => JSON.parse(s));
  console.log(Object.keys(want).filter((k) => !(Number(got[k]) >= Number(want[k]))).map((k) => k + ": " + got[k] + " < " + want[k]).join("; "));
' "$(mjson counts)" "$restored")"
if [ -z "$short" ]; then pass "件数" "${#COUNT_TABLES[@]} テーブルすべて manifest 以上"; else ng "件数不足" "$short"; fi

info "6. 退避した鍵だけで復号できるか"
escrow="$(ls -1 "$BACKUP_DIR"/key-escrow/*.keys.enc 2>/dev/null | sort | tail -1 || true)"
if [ -z "$escrow" ] || [ -z "${ESCROW_PASSPHRASE_FILE:-}" ]; then
  ng "退避鍵による復号" "key-escrow が見つからないか ESCROW_PASSPHRASE_FILE が未設定"
else
  require_secret_file "$ESCROW_PASSPHRASE_FILE" ESCROW_PASSPHRASE_FILE
  CRYPT_PASSPHRASE_FILE="$ESCROW_PASSPHRASE_FILE" crypt verify "$escrow" || die "退避鍵ファイルの認証タグが一致しません"
  ratio="$(CRYPT_PASSPHRASE_FILE="$ESCROW_PASSPHRASE_FILE" crypt decrypt "$escrow" \
           | node "$ROOT/scripts/ops/escrow-sql.mjs" | drill_psql | tail -1)"
  if [ -n "$ratio" ] && [ "${ratio%%/*}" = "${ratio##*/}" ] && [ "${ratio##*/}" != 0 ]; then
    pass "退避鍵による復号" "患者 ${ratio##*/} 件の暗号化列を Vault なしで復号（$(basename "$escrow")）"
  else
    ng "退避鍵による復号" "復号できた件数 ${ratio:-0}"
  fi
fi

report="$dir/restore-drill-$(date -u +%Y%m%dT%H%M%SZ).md"
{
  echo "# 復元訓練の記録"
  echo
  echo "- 実施日時（UTC）: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "- 対象バックアップ: $(basename "$dir")（作成 $(mjson created_at)、スキーマ $(mjson schema_version)）"
  echo "- 復元所要時間（RTO の実測値）: ${rto} 秒"
  echo "- 判定: $([ "$failed" = 0 ] && echo 合格 || echo 不合格)"
  echo
  echo "| 結果 | 確認項目 | 内容 |"
  echo "|---|---|---|"
  printf '%s\n' "${results[@]}"
} > "$report"
info "記録: $report"
[ "$failed" = 0 ]
