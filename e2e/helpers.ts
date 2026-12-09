import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { expect, type Page } from "@playwright/test";
// @ts-expect-error -- 開発用スクリプト（型定義なし）
import { totp } from "../scripts/dev/totp.mjs";

interface DemoUser { email: string; password: string; name: string; totp_secret: string }
const creds: Record<string, DemoUser> = JSON.parse(
  readFileSync(resolve(import.meta.dirname, "../.demo-credentials.local.json"), "utf8"),
);

/** 同じ時間枠の確認コードを続けて使わないよう、利用者ごとに最後に使った枠を覚えておく */
const lastWindow = new Map<string, number>();

async function freshCode(key: string): Promise<string> {
  let win = Math.floor(Date.now() / 30000);
  if (lastWindow.get(key) === win) {
    await new Promise((r) => setTimeout(r, (win + 1) * 30000 - Date.now() + 500));
    win = Math.floor(Date.now() / 30000);
  }
  lastWindow.set(key, win);
  return totp(creds[key].totp_secret) as string;
}

export function user(key: string): DemoUser {
  const u = creds[key];
  if (!u) throw new Error(`unknown demo user: ${key}`);
  return u;
}

export async function login(page: Page, key: string) {
  const u = user(key);
  await page.goto("/");
  await page.getByLabel("メールアドレス").fill(u.email);
  await page.getByLabel("パスワード").fill(u.password);
  await page.getByRole("button", { name: "ログイン" }).click();
  await expect(page.getByRole("heading", { name: "二要素認証" })).toBeVisible();
  await page.getByLabel("確認コード").fill(await freshCode(key));
  await page.getByRole("button", { name: "確認" }).click();
  await expect(page.getByText("ダミーデータ", { exact: true })).toBeVisible();
}

export async function logout(page: Page) {
  await page.getByRole("button", { name: "ログアウト" }).click();
  await expect(page.getByRole("heading", { name: "ログイン" })).toBeVisible();
}
