import type { Config } from "../env";
import { AppError } from "../security/errors";

/**
 * 外部AIの送信先を国内リージョンに固定する。
 *   - 許可リストに無いリージョン・グローバルエンドポイントは、AI 要求ごとに送信前に拒否する（送らない）
 *   - 送信直前にも URL のホスト名を再検査し、リダイレクトは追従しない
 *   - 同じ許可リスト（とローカル用の local-mock）を DB の CHECK 制約でも持つ（private.ai_requests.region）
 *
 * 国内リージョンでの処理がモデル・機能ごとに保証される範囲は事業者の資料で確認する
 * （docs/data-residency.md の確認事項）。
 */
export const DOMESTIC_REGIONS = {
  vertex: ["asia-northeast1", "asia-northeast2"], // 東京・大阪
  mock: ["local-mock"],
} as const satisfies Record<Config["ai"]["provider"], readonly string[]>;

export interface AiEndpoint {
  provider: Config["ai"]["provider"];
  region: string;
  model: string;
  url: string;
}

export function resolveAiEndpoint(config: Config): AiEndpoint {
  const { provider, region, model } = config.ai;
  const allowed: readonly string[] = DOMESTIC_REGIONS[provider];
  if (!allowed.includes(region)) throw new AppError("ai_unavailable", `region_not_allowed:${region}`);

  if (provider === "mock") {
    if (config.environment !== "local") throw new AppError("ai_unavailable", "mock_outside_local");
    return { provider, region, model, url: "mock://local" };
  }

  if (!config.ai.gcpProjectId) throw new AppError("ai_unavailable", "gcp_project_missing");
  const url =
    `https://${region}-aiplatform.googleapis.com/v1/projects/${config.ai.gcpProjectId}` +
    `/locations/${region}/publishers/google/models/${model}:generateContent`;
  assertDomesticUrl(url, provider, region);
  return { provider, region, model, url };
}

/** 送信直前の再検査（コード変更や設定ミスで国外に向かないことを保証する最後の関門） */
export function assertDomesticUrl(url: string, provider: Config["ai"]["provider"], region: string): void {
  const allowed: readonly string[] = DOMESTIC_REGIONS[provider];
  if (!allowed.includes(region)) throw new AppError("ai_unavailable", "region_not_allowed");
  if (provider === "mock") return;
  const u = new URL(url);
  const expectedHost = `${region}-aiplatform.googleapis.com`;
  if (u.protocol !== "https:" || u.hostname !== expectedHost || u.port !== "") {
    throw new AppError("ai_unavailable", "endpoint_not_domestic");
  }
  if (!u.pathname.includes(`/locations/${region}/`)) throw new AppError("ai_unavailable", "location_mismatch");
}
