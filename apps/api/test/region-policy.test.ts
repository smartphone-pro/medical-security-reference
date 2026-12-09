import { describe, expect, it } from "vitest";
import { loadConfig } from "../src/env";
import { assertDomesticUrl, resolveAiEndpoint } from "../src/ai/region-policy";
import { testEnv } from "./helpers";

const vertex = (region: string, environment = "production") =>
  loadConfig(testEnv({
    ENVIRONMENT: environment,
    SUPABASE_URL: "https://example.supabase.co",
    ALLOWED_ORIGINS: "https://app.example.jp",
    AI_PROVIDER: "vertex",
    AI_REGION: region,
    AI_MODEL: "gemini-model",
    GCP_PROJECT_ID: "sample-project-01",
  }));

describe("AI 送信先の国内リージョン固定", () => {
  it("東京リージョンのエンドポイントを組み立てる", () => {
    const ep = resolveAiEndpoint(vertex("asia-northeast1"));
    expect(new URL(ep.url).hostname).toBe("asia-northeast1-aiplatform.googleapis.com");
    expect(ep.url).toContain("/locations/asia-northeast1/");
  });

  it.each(["us-central1", "europe-west4", "global", "asia-east1", "asia-northeast3"])(
    "国外・グローバル（%s）は拒否する", (region) => {
      expect(() => resolveAiEndpoint(vertex(region))).toThrowError(/ai_unavailable/);
    });

  it("送信直前の検査: ホスト名がリージョンと一致しなければ拒否", () => {
    expect(() => assertDomesticUrl(
      "https://us-central1-aiplatform.googleapis.com/v1/projects/p/locations/asia-northeast1/x", "vertex", "asia-northeast1",
    )).toThrowError(/ai_unavailable/);
    expect(() => assertDomesticUrl(
      "https://asia-northeast1-aiplatform.googleapis.com.evil.example/v1/projects/p/locations/asia-northeast1/x", "vertex", "asia-northeast1",
    )).toThrowError(/ai_unavailable/);
    expect(() => assertDomesticUrl(
      "http://asia-northeast1-aiplatform.googleapis.com/v1/projects/p/locations/asia-northeast1/x", "vertex", "asia-northeast1",
    )).toThrowError(/ai_unavailable/);
  });

  it("模擬プロバイダはローカル以外では使えない", () => {
    const cfg = loadConfig(testEnv({ ENVIRONMENT: "production", SUPABASE_URL: "https://example.supabase.co",
                                     ALLOWED_ORIGINS: "https://app.example.jp" }));
    expect(() => resolveAiEndpoint(cfg)).toThrowError(/ai_unavailable/);
  });

  it("本番設定で http の接続先は起動時に拒否する", () => {
    expect(() => loadConfig(testEnv({ ENVIRONMENT: "production" }))).toThrow(/non-https/);
  });
});
