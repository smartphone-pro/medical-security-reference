#!/usr/bin/env bash
# pgTAP テストを実行する。
#   CI では `supabase test db` を使う。ローカルで Docker のマウント範囲外（例: 外付けボリューム）に
#   リポジトリがある場合でも動くよう、テストファイルを tar で pg_prove コンテナへ渡す。
set -euo pipefail
cd "$(dirname "$0")/.."

PROJECT_ID="$(sed -n 's/^ *"project_id": "\(.*\)",$/\1/p' supabase/config.jsonc)"
NETWORK="supabase_network_${PROJECT_ID}"
DB_HOST="supabase_db_${PROJECT_ID}"
IMAGE="${PG_PROVE_IMAGE:-public.ecr.aws/supabase/pg_prove:3.36}"

COPYFILE_DISABLE=1 tar -C supabase/tests --exclude "._*" -cf - . | docker run --rm -i --network "$NETWORK" \
  -e PGPASSWORD="${LOCAL_DB_PASSWORD:-postgres}" \
  --entrypoint sh "$IMAGE" -c \
  "mkdir -p /tests && tar -xf - -C /tests && pg_prove -h '$DB_HOST' -U postgres -d postgres --ext .sql -r /tests $*"
