import { expect, test } from "@playwright/test";
import { login, logout, user } from "./helpers";
import { sql } from "./db";

test.describe("認証", () => {
  test("ログイン失敗時は理由を区別しない汎用メッセージ", async ({ page }) => {
    await page.goto("/");
    await page.getByLabel("メールアドレス").fill("nobody@demo.invalid");
    await page.getByLabel("パスワード").fill("wrong-password-123");
    await page.getByRole("button", { name: "ログイン" }).click();
    await expect(page.getByRole("alert")).toHaveText(/ログインできませんでした/);
  });

  test("HTML 応答に CSP・フレーム拒否などのヘッダが付く", async ({ request }) => {
    const res = await request.get("/");
    expect(res.status()).toBe(200);
    const h = res.headers();
    expect(h["content-security-policy"]).toContain("script-src 'self'");
    expect(h["content-security-policy"]).toContain("frame-ancestors 'none'");
    expect(h["x-content-type-options"]).toBe("nosniff");
    expect(h["referrer-policy"]).toBe("no-referrer");
  });

  test("トークンなしの API 呼び出しは 401", async ({ request }) => {
    const res = await request.post("/api/rpc/list_patients", {
      data: { p_facility_id: "00000000-0000-0000-0000-000000000000" },
      headers: { Origin: "http://127.0.0.1:8787" },
    });
    expect(res.status()).toBe(401);
  });
});

test.describe("医師（事業所A）", () => {
  test("自事業所の患者のみ表示され、記録の作成・AI要約（下書き）・確定ができる", async ({ page }) => {
    await login(page, "doctor");
    await expect(page.getByRole("button", { name: "監査" })).toHaveCount(0);
    const rows = page.locator("tbody tr");
    await expect(rows.filter({ hasText: "A-0001" })).toHaveCount(1);
    await expect(rows.filter({ hasText: "B-0001" })).toHaveCount(0);

    await rows.filter({ hasText: "A-0001" }).getByRole("button", { name: "開く" }).click();
    await expect(page.getByRole("heading", { name: /見本 一郎/ })).toBeVisible();

    const body = `E2E テスト用の経過記録（架空）${Date.now()}`;
    await page.getByLabel(/新しい経過記録/).fill(body);
    await page.getByRole("button", { name: "保存（未確定）" }).click();
    await expect(page.getByRole("status")).toHaveText("記録を保存しました（未確定）。");
    const record = page.locator("article.record", { hasText: body });
    await expect(record).toContainText("未確定");

    // AI 要約: マスキング後にモック（ローカル専用）へ送信。結果は下書きとしてのみ保存される
    await record.getByRole("button", { name: "AI で要約（下書き）" }).click();
    await expect(page.getByRole("status")).toHaveText(/AI 要約の下書きを作成しました/);
    const aiDraft = page.locator("article.record", { hasText: "AI 下書き・要確認" }).first();
    await expect(aiDraft).toBeVisible();
    await expect(aiDraft.locator("pre")).not.toContainText("見本");

    await record.getByRole("button", { name: /内容を確認して確定/ }).click();
    await expect(page.getByRole("status")).toHaveText("確定しました。");
    await expect(page.locator("article.record", { hasText: body })).toContainText("確定");
  });
});

test.describe("看護師（事業所A）", () => {
  test("患者・記録は見られるが、監査・権限管理のメニューは出ない", async ({ page }) => {
    await login(page, "nurse");
    await expect(page.getByRole("button", { name: "患者・記録" })).toBeVisible();
    await expect(page.getByRole("button", { name: "監査" })).toHaveCount(0);
    await expect(page.getByRole("button", { name: "権限の棚卸し" })).toHaveCount(0);
    await expect(page.locator("tbody tr", { hasText: "A-0001" })).toHaveCount(1);
  });
});

test.describe("医師（事業所B）", () => {
  test("他事業所の患者は一覧に出ず、API を直接呼んでも取得できない", async ({ page }) => {
    await login(page, "doctor_b");
    await expect(page.locator("tbody tr", { hasText: "B-0001" })).toHaveCount(1);
    await expect(page.locator("tbody tr", { hasText: "A-0001" })).toHaveCount(0);
    const patientA = sql("select id from private.patients where mrn = 'A-0001'");
    const status = await page.evaluate(async (id) => {
      const key = Object.keys(sessionStorage).find((k) => k.endsWith("-auth-token"));
      const token = key ? JSON.parse(sessionStorage.getItem(key) ?? "{}").access_token : "";
      const res = await fetch("/api/rpc/get_patient", {
        method: "POST",
        headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
        body: JSON.stringify({ p_patient_id: id }),
      });
      return res.status;
    }, patientA);
    expect(status).toBe(403);
  });
});

test.describe("緊急時アクセスと事後レビュー", () => {
  test("理由を記録して他事業所の患者を読み取り専用で参照し、所属事業所の監査担当がレビューする", async ({ page }) => {
    const patientB = sql("select id from private.patients where mrn = 'B-0001'");
    await login(page, "doctor");
    await page.getByRole("button", { name: "緊急時アクセス" }).click();
    await page.getByLabel("患者の内部ID").fill(patientB);
    await page.getByLabel("理由").fill("救急搬送された患者の既往歴を確認するため（E2E・架空）");
    await page.getByRole("button", { name: "理由を記録して開始" }).click();
    await expect(page.getByText(/緊急時アクセスで表示しています/)).toBeVisible();
    await expect(page.getByRole("button", { name: "保存（未確定）" })).toHaveCount(0);
    await expect(page.getByRole("button", { name: "AI で要約（下書き）" })).toHaveCount(0);
    await page.getByRole("button", { name: "緊急時アクセスを終了" }).click();
    await logout(page);

    await login(page, "auditor_b");
    await page.getByRole("button", { name: "監査" }).click();
    await page.getByRole("button", { name: "ハッシュチェーンを検証" }).click();
    await expect(page.getByText(/改ざんは検出されませんでした/)).toBeVisible();
    const pending = page.locator("li, tr, article", { hasText: user("doctor").name }).filter({ has: page.getByRole("button", { name: "妥当" }) });
    await expect(pending.first()).toBeVisible();
    const before = await pending.count();
    await pending.first().getByRole("button", { name: "妥当" }).click();
    await expect(pending).toHaveCount(before - 1);
  });
});

test.describe("監査担当（事業所A）", () => {
  test("患者情報のメニューはなく、監査ログの検証と権限の棚卸しのみ", async ({ page }) => {
    await login(page, "auditor");
    await expect(page.getByRole("button", { name: "患者・記録" })).toHaveCount(0);
    await expect(page.getByRole("button", { name: "監査" })).toBeVisible();
    await page.getByRole("button", { name: "ハッシュチェーンを検証" }).click();
    await expect(page.getByText(/改ざんは検出されませんでした/)).toBeVisible();
    await page.getByRole("button", { name: "権限の棚卸し" }).click();
    await expect(page.getByRole("heading", { name: "権限の棚卸し" })).toBeVisible();
    await expect(page.getByRole("button", { name: "取消" })).toHaveCount(0);
  });
});
