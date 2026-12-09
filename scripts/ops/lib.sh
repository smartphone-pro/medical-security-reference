# scripts/ops の共通処理（source して使う）
# 接続先:
#   DB_MODE=local  (既定) … ローカルの Supabase（docker の DB コンテナ）
#   DB_MODE=remote        … PGHOST / PGPORT / PGUSER / PGPASSWORD / PGDATABASE の環境変数で指定した DB。
#                            接続情報はコマンドライン引数に載せず、環境変数のまま docker に渡す（TLS 必須）。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PROJECT_ID="$(sed -n 's/^ *"project_id": *"\([^"]*\)".*/\1/p' "$ROOT/supabase/config.jsonc" | head -1)"
DB_CONTAINER="supabase_db_${PROJECT_ID}"
DB_MODE="${DB_MODE:-local}"
# リモート接続時のクライアント。サーバと同じメジャーバージョン以上の pg_dump を使う
PG_CLIENT_IMAGE="${PG_CLIENT_IMAGE:-public.ecr.aws/supabase/postgres:17.12.0.006}"

die() { echo "エラー: $*" >&2; exit 1; }
info() { echo "[$(date -u +%H:%M:%S)] $*" >&2; }

# 本人のみ読み取り可のファイルであることを確認する
require_secret_file() {
  local f="$1" name="$2"
  [ -n "$f" ] || die "$name が未設定です"
  [ -f "$f" ] || die "$name のファイルがありません: $f"
  local mode
  mode="$(stat -f '%Lp' "$f" 2>/dev/null || stat -c '%a' "$f")"
  [ "${mode: -2}" = "00" ] || die "$f は本人以外も読める権限です（chmod 600 にしてください）"
}

db_exec() { # db_exec <command...>  … DB クライアントのコマンドを実行（標準入出力はそのまま）
  case "$DB_MODE" in
    local) docker exec -i -e PGUSER=postgres -e PGDATABASE=postgres "$DB_CONTAINER" "$@" ;;
    remote)
      : "${PGHOST:?PGHOST が未設定です}" "${PGUSER:?}" "${PGPASSWORD:?}" "${PGDATABASE:=postgres}"
      docker run --rm -i -e PGHOST -e PGPORT -e PGUSER -e PGPASSWORD -e PGDATABASE -e PGSSLMODE=verify-full \
        -e PGSSLROOTCERT=system --entrypoint "$1" "$PG_CLIENT_IMAGE" "${@:2}" ;;
    *) die "DB_MODE は local か remote を指定してください" ;;
  esac
}

psql_at() { db_exec psql -X -v ON_ERROR_STOP=1 -At "$@"; }

sha256_of() { shasum -a 256 "$1" | cut -d' ' -f1; }

crypt() { node "$ROOT/scripts/ops/crypt.mjs" "$@"; }

# バックアップ対象として件数を記録するテーブル
COUNT_TABLES=(private.facilities private.staff private.role_assignments private.patients private.records
              private.record_versions private.consents private.break_glass_sessions private.data_keys
              audit.events audit.checkpoints)

counts_sql() {
  local sql="select json_build_object(" sep=""
  for t in "${COUNT_TABLES[@]}"; do
    sql+="${sep}'${t}', (select count(*) from ${t})"; sep=", "
  done
  echo "${sql})"
}
