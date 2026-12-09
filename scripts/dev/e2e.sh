#!/usr/bin/env bash
# ローカルで E2E を最初から実行する: DB 再作成 → 架空データ投入 → 画面ビルド → Worker 起動 → Playwright
# 緊急時アクセスは 24 時間に 3 回までのため、繰り返し実行するときは毎回 DB を作り直す。
set -euo pipefail
cd "$(dirname "$0")/../.."

# 以前の Worker が残っていると、古いコード・設定のままテストしてしまうため止める
if curl -sf -m 2 http://127.0.0.1:8787/api/health >/dev/null 2>&1; then
  echo "127.0.0.1:8787 で別の Worker が動いています。停止してから実行してください。" >&2
  exit 1
fi

pnpm exec supabase db reset
node scripts/dev/seed-demo.mjs
pnpm --filter @msr/web build

log="$(mktemp)"
(cd apps/api && pnpm exec wrangler dev --ip 127.0.0.1 --port 8787 >"$log" 2>&1) &
worker=$!
trap 'kill $worker 2>/dev/null || true' EXIT
for _ in $(seq 1 60); do
  curl -sf http://127.0.0.1:8787/api/health >/dev/null && break
  sleep 1
done

pnpm exec playwright test
