import { defineConfig, devices } from "@playwright/test";

// 前提: supabase start → node scripts/dev/seed-demo.mjs → pnpm --filter @msr/web build → wrangler dev（apps/api）
export default defineConfig({
  testDir: "e2e",
  fullyParallel: false,
  workers: 1,
  retries: 0,
  // TOTP は同じ時間枠（30秒）のコードを再利用しないため、同一利用者の再ログインで待ちが発生する
  timeout: 120_000,
  reporter: [["list"]],
  use: {
    baseURL: process.env.E2E_BASE_URL ?? "http://127.0.0.1:8787",
    trace: "off",
    screenshot: "off",
    locale: "ja-JP",
  },
  projects: [{ name: "chromium", use: { ...devices["Desktop Chrome"] } }],
});
