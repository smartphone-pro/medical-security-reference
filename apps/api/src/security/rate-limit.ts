import { AppError } from "./errors";

/**
 * Cloudflare Workers の Rate Limiting バインディングで利用者単位に制限する。
 * バインディングが無い環境（単体テストなど）では何もしない。
 * 併せて Cloudflare WAF のレート制限ルール（IP 単位）を設定する（docs/cloudflare.md）。
 */
export async function enforceRateLimit(limiter: RateLimit | undefined, key: string): Promise<void> {
  if (!limiter) return;
  const { success } = await limiter.limit({ key });
  if (!success) throw new AppError("rate_limited", "binding_limit");
}
