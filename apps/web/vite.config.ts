import react from "@vitejs/plugin-react";
import { defineConfig } from "vitest/config";

export default defineConfig({
  plugins: [react()],
  build: {
    sourcemap: false, // 本番にソースマップを出さない
    // CSP（インラインスクリプト禁止）に合わせ、インライン化を行わない
    assetsInlineLimit: 0,
    modulePreload: { polyfill: false },
  },
  server: {
    // 開発時は Worker（wrangler dev, 8787）に API を中継する
    proxy: { "/api": "http://127.0.0.1:8787" },
  },
  test: { environment: "jsdom", include: ["src/**/*.test.{ts,tsx}"] },
});
